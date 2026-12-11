//! **EVERY EXPRESSION'S AND PATTERN'S TYPE, AS ROC'S OWN CHECKER INFERS IT**:
//! `roc-types <app.roc>` checks the app and every module it reaches (its
//! platform's and packages' too, and their packages' in turn) through the
//! compiler's own front end, the `BuildEnv` that `roc check` and the
//! language server build with, then walks each checked module with the
//! LSP's visitor (cir_visitor.zig) and writes one fact a line for a program
//! to read. The checker is roc-lang/roc's, at the commit roc-version pins,
//! so the types are what that compiler infers.
//!
//! Beside the types, the canonicalizer's own resolution of names: for each
//! local read (`e_lookup_local`) the pattern that binds it, and for each
//! var reassignment (`s_reassign`) the var's pattern, so a tool can hold
//! its own scoping to Roc's (FORMAT.md, "Bindings").
//!
//! It goes through `BuildEnv` rather than driving the `Coordinator` itself
//! because `Coordinator.discoverAppFromPath` falls short of `roc check` in
//! two ways. It registers only the packages the app's own header names, so
//! a package's own packages (book_builder's `md`) get no shorthand and their
//! imports fail as Module Not Found. And it never marks the app as the
//! build's root package, so the compiler withholds the Echo platform's
//! `echo!` from an app that names no platform (`Nothing is named echo!`).
//! `BuildEnv` resolves the whole package graph and marks the root, as
//! `roc check` does.
//!
//! **THE OUTPUT IS A CONTRACT**, and FORMAT.md is its home: the header line,
//! the module and record lines, the exits, and the argument it takes. A
//! change a reader must know of is a new `format` below and a new FORMAT.md.
//!
//! The argument is resolved to its real, absolute path here: the compiler
//! refuses a relative entry ("Import Path Case Mismatch").

const std = @import("std");
const base = @import("base");
const can = @import("can");
const types = @import("types");
const roc_target = @import("roc_target");
const build_options = @import("build_options");
const BuildEnv = @import("compile").BuildEnv;
const CirVisitor = @import("cir_visitor.zig").CirVisitor;
const VisitAction = @import("cir_visitor.zig").VisitAction;

/// The format's number, in its first line (FORMAT.md).
const format = 2;

const CIR = can.CIR;
const ModuleEnv = can.ModuleEnv;

const Seen = struct {
    is_expr: bool,
    idx: u32,
    tag: []const u8,
    region: base.Region,
};

/// A name the canonicalizer resolved to a pattern of this module: a local
/// read (`l`) or a var reassignment (`r`), with the binding pattern.
const Bound = struct {
    is_read: bool,
    region: base.Region,
    binding_tag: []const u8,
    binding_region: base.Region,
};

const Collect = struct {
    gpa: std.mem.Allocator,
    store: *const can.NodeStore,
    out: std.ArrayList(Seen) = .empty,
    bound: std.ArrayList(Bound) = .empty,
    // The visitor's callbacks return no error, so a failed append is kept
    // here and raised after the walk.
    oom: bool = false,

    fn add(c: *Collect, s: Seen) void {
        c.out.append(c.gpa, s) catch {
            c.oom = true;
        };
    }
    fn addBound(c: *Collect, b: Bound) void {
        c.bound.append(c.gpa, b) catch {
            c.oom = true;
        };
    }
    fn expr(c: *Collect, idx: CIR.Expr.Idx, e: CIR.Expr) VisitAction {
        const region = c.store.getExprRegion(idx);
        c.add(.{ .is_expr = true, .idx = @backingInt(idx), .tag = @tagName(e), .region = region });
        switch (e) {
            .e_lookup_local => |l| c.addBound(.{ .is_read = true, .region = region, .binding_tag = @tagName(c.store.getPattern(l.pattern_idx)), .binding_region = c.store.getPatternRegion(l.pattern_idx) }),
            else => {},
        }
        return .continue_traversal;
    }
    fn stmt(c: *Collect, idx: CIR.Statement.Idx, s: CIR.Statement) VisitAction {
        switch (s) {
            .s_reassign => |r| c.addBound(.{ .is_read = false, .region = c.store.getStatementRegion(idx), .binding_tag = @tagName(c.store.getPattern(r.pattern_idx)), .binding_region = c.store.getPatternRegion(r.pattern_idx) }),
            else => {},
        }
        return .continue_traversal;
    }
    fn pat(c: *Collect, idx: CIR.Pattern.Idx, p: CIR.Pattern) VisitAction {
        c.add(.{ .is_expr = false, .idx = @backingInt(idx), .tag = @tagName(p), .region = c.store.getPatternRegion(idx) });
        return .continue_traversal;
    }
};

fn lineCol(starts: []const u32, offset: u32) [2]u32 {
    var line: u32 = 0;
    for (starts, 0..) |s, i| {
        if (s > offset) break;
        line = @intCast(i);
    }
    return .{ line + 1, offset - starts[line] + 1 };
}

fn escaped(out: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| switch (c) {
        '\\' => try out.writeAll("\\\\"),
        '\t' => try out.writeAll("\\t"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        else => try out.writeByte(c),
    };
}

/// `path` with its `.` and `..` parts resolved by its text, null for one
/// that is not absolute. The compiler names a module as its import reached
/// it (`app/../platform/Chat.roc`), and a reader keys a module by its path.
fn normal(arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |part| {
        try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    if (out.items.len == 0) try out.append(arena, '/');
    return out.items;
}

fn dumpModule(gpa: std.mem.Allocator, out: *std.Io.Writer, path: []const u8, env: *ModuleEnv) !void {
    var c: Collect = .{ .gpa = gpa, .store = &env.store };
    defer c.out.deinit(gpa);
    defer c.bound.deinit(gpa);
    var v = CirVisitor(Collect).init(&c, .{ .visit_expr_pre = Collect.expr, .visit_stmt_pre = Collect.stmt, .visit_pattern_pre = Collect.pat });
    for (env.store.sliceDefs(env.all_defs)) |def_idx| {
        const def = env.store.getDef(def_idx);
        v.walkPattern(&env.store, def.pattern);
        v.walkExpr(&env.store, def.expr);
    }
    v.walkModule(&env.store, env.all_statements);
    if (c.oom) return error.OutOfMemory;

    var tw = try env.initTypeWriter();
    defer tw.deinit();
    const starts = env.getLineStartsAll();
    try out.print("== {s}\n", .{path});
    for (c.out.items) |s| {
        const a = lineCol(starts, s.region.start.offset);
        const b = lineCol(starts, s.region.end.offset);
        // A node's index is its type variable's: the checker gives each
        // canonical node the variable of the same number.
        const tv: types.Var = @fromBackingInt(@intCast(s.idx));
        try tw.write(tv, .one_line);
        try out.print("t\t{s}\t{s}\t{d}\t{d}\t{d}\t{d}\t", .{ if (s.is_expr) "expr" else "pat", s.tag, a[0], a[1], b[0], b[1] });
        try escaped(out, tw.get());
        try out.writeByte('\n');
    }
    // The bindings after the types, in the same visit order.
    for (c.bound.items) |b| {
        const a = lineCol(starts, b.region.start.offset);
        const z = lineCol(starts, b.region.end.offset);
        const p = lineCol(starts, b.binding_region.start.offset);
        const q = lineCol(starts, b.binding_region.end.offset);
        if (b.is_read) {
            try out.print("l\t{d}\t{d}\t{d}\t{d}\t{s}\t{d}\t{d}\t{d}\t{d}\n", .{ a[0], a[1], z[0], z[1], b.binding_tag, p[0], p[1], q[0], q[1] });
        } else {
            try out.print("r\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\n", .{ a[0], a[1], z[0], z[1], p[0], p[1], q[0], q[1] });
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // Roc's own allocator, the one `roc check` runs on in a release build,
    // not `init.gpa`: in ReleaseSafe that is the safe allocator, whose
    // checks, mappings and fills took about 40% of a run's samples (perf,
    // 2026-11-17), so a run took near three times `roc check --jobs=1`.
    const gpa = base.defaultGpa();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("roc-types: one argument, an app's .roc (an app, not a type module: read a type module through an app that imports it)\n", .{});
        std.process.exit(2);
    }
    const entry = std.Io.Dir.cwd().realPathFileAlloc(io, args[1], arena) catch |e| {
        std.debug.print("roc-types: {s}: {t}\n", .{ args[1], e });
        std.process.exit(1);
    };

    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout.interface;
    var err_buf: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &err_buf);
    const err = &stderr.interface;

    try out.print("roc-types {d} {s}\n", .{ format, build_options.roc_pin });
    // Out at once: a crash in the checker loses what is buffered, and a
    // reader must still see whose format follows.
    try out.flush();

    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    // No cache manager, so every module is checked here and keeps its
    // types; and no executable artifacts, as the language server builds:
    // the types are read, nothing is run. The specialization strategy
    // chooses how runtime roots are lowered after checking, and nothing is
    // lowered here, so it is `boxy`, as `roc`'s own bundler passes for a
    // build with no runtime consumer.
    var env = try BuildEnv.init(gpa, .single_threaded, 1, roc_target.RocTarget.detectNative(), cwd, io, .boxy);
    defer env.deinit();
    env.setFinalizeExecutableArtifacts(false);

    // `roc check`'s two phases: the package graph, then the modules. The
    // root is held to being an app between them.
    var stopped: ?anyerror = null;
    if (env.discoverDependencies(entry)) {
        const root = env.packages.get(env.discovered_pkg_name.?).?;
        if (root.kind != .app and root.kind != .default_app) {
            std.debug.print("roc-types: {s} is not an app (NotAnAppHeader): read a type module through an app that imports it\n", .{entry});
            std.process.exit(1);
        }
        env.compileDiscovered() catch |e| {
            stopped = e;
        };
    } else |e| {
        stopped = e;
    }

    var errors: usize = 0;
    const drained = try env.drainReports();
    defer env.freeDrainedReports(drained);
    for (drained) |d| {
        for (d.reports) |*report| {
            if (report.severity.isError()) errors += 1;
            try err.print("roc-types: {s} {t}: {s}\n", .{ d.abs_path, report.severity, report.title });
            try report.render(err, .markdown);
            try err.writeByte('\n');
        }
    }
    // A build that stopped is never read for types, whether or not a report
    // said why; one that said nothing is named by its error.
    if (stopped) |e| {
        try err.print("roc-types: the build stopped ({t}), {d} error report(s): no module written\n", .{ e, errors });
        try err.flush();
        std.process.exit(1);
    }

    const coord = env.coordinator.?;
    var failed: usize = 0;
    var pkgs = coord.packages.iterator();
    while (pkgs.next()) |kv| {
        for (kv.value_ptr.*.modules.items) |*m| {
            if (m.completion != .succeeded or m.moduleEnv() == null) {
                try err.print("roc-types: {s}: not checked (phase {t}, {t}{s})\n", .{ m.path, m.phase, m.completion, if (m.moduleEnv() == null) ", no environment" else "" });
                failed += 1;
            } else if (try normal(arena, m.path) == null) {
                try err.print("roc-types: {s}: a module path that is not absolute\n", .{m.path});
                failed += 1;
            }
        }
    }
    if (errors != 0 or failed != 0) {
        try err.print("roc-types: {d} error report(s), {d} module(s) without types: no module written\n", .{ errors, failed });
        try err.flush();
        std.process.exit(1);
    }
    // The warnings before the first module, never among its records.
    try err.flush();

    pkgs = coord.packages.iterator();
    while (pkgs.next()) |kv| {
        for (kv.value_ptr.*.modules.items) |*m| {
            try dumpModule(gpa, out, (try normal(arena, m.path)).?, m.moduleEnv().?);
        }
    }
    try out.flush();
}
