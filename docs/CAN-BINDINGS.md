# Design: exporting the binding Roc's canonicalizer gives each local read

**Status: option A chosen and written as format 2 (FORMAT.md,
"Bindings").** Written for kava-compiler, whose check of its transpiler's
output needs Roc's own answer to "which binding does this read reach". The
question was first asked of roc-ast; this records why the answer lives in
roc-types.

## What Roc's canonicalizer (Can) gives

Can turns the parse tree into the canonical tree (CIR), and in doing so it
resolves every name. At the pinned commit (0.1.0_RC1, 15177e9):

- **A local read** is `e_lookup_local { pattern_idx }`
  (src/canonicalize/Expression.zig:170): the pattern that binds it. "Local"
  means bound in this module, so a read of the module's own top-level value
  is one too, with the top-level definition's pattern.
- **A var** is bound by an `s_var` statement whose pattern is a
  `var_assign` (Statement.zig:47, Pattern.zig:38). Its reads are
  `e_lookup_local` to that pattern, and each reassignment is
  `s_reassign { pattern_idx, expr }` (Statement.zig:66), naming the same
  pattern.
- **Not modelled: a var's versions.** Can says which var a read or an
  assignment names, never which assignment a read sees. That is dataflow,
  done after Can, and nothing here exports it.
- **Desugaring makes reads and bindings of its own**, with source regions.
  String interpolation is a block that binds each interpolated part's value
  to a pattern at that part's region, and reads it there (format 1 on
  tests/scopes: `pat assign 12 23 12 38` and `e_lookup_local 12 23 12 38`
  for the part `$total.to_str()`). `?`, `and`/`or` and others desugar too.
  A reader joining by span must tell these from source reads.
- **A platform's values have no source region here.** On the Echo
  platform, `echo!` is an `e_lookup_local` whose pattern's region is
  `1 1 1 1` in the app's own file. No roc-ast binder has that span, so the
  join's filter drops it.
- **A pattern's and an expression's regions** are byte spans in the source,
  the same spans roc-ast prints (lines and byte columns from 1, end
  exclusive). roc-types already prints them; its README says a tree's node
  and a type's record meet by span.

## How each tool reaches Roc's compiler

- **roc-ast** imports only Roc's `base` and `parse` modules (build.zig).
  It never runs Can. It parses one file at a time, file alone, and that is
  its contract: any file that parses has a tree, type errors and all. Its
  binary is 7.7 MB and its build compiles the parser only.
- **Can needs the Builtin module.** `Can.initModule` takes the Builtin
  module's environment (`builtin_types.builtin_module_env`, Can.zig:1121),
  so that `List`, `Str` and `Try` resolve. That environment comes from
  `compiled_builtins`, which Roc's build.zig makes by building and running
  its builtin compiler on Builtin.roc (build.zig:2550), and which only
  `eval`, `compile` and `lsp` import (build.zig:2808). Its blobs are about
  40 MB.
- **roc-types already runs Can**, and the checker after it, on every
  module of an app, through `BuildEnv` as `roc check` does. Its walk over
  each module's CIR (main.zig's `dumpModule`, with Roc's LSP visitor)
  already prints a `t` line for every `e_lookup_local`, with its region and
  type, but not the pattern it names. kava-compiler already runs roc-types
  once a transpile, on `kava/roc/Kava.roc`, which reaches every module it
  transpiles.

## The options

**A. roc-types prints each lookup's binding (chosen).** In
`dumpModule`, beside the `t` records, a record for each `e_lookup_local`
and each `s_reassign`:

    l<TAB>line<TAB>col<TAB>end_line<TAB>end_col<TAB>tag<TAB>line<TAB>col<TAB>end_line<TAB>end_col
    r<TAB>line<TAB>col<TAB>end_line<TAB>end_col<TAB>line<TAB>col<TAB>end_line<TAB>end_col

An `l` record is a local read: the lookup's region, then the binding
pattern's tag (`assign`, `var_assign`, `as`) and region. An `r` record is a
reassignment: the `s_reassign` statement's region, then the var pattern's
region. Every lookup is printed raw, desugared ones too: roc-types states
what Can built, and the reader decides which are source reads (below).
This is format 2 (FORMAT.md: a change a reader must know of is a new
number).

- Cost: about 40 lines in main.zig and a FORMAT.md section; the pin stays
  0.1.0_RC1. Output: Kava.roc's app.types is 7.0 MB, 114 346 lines, of
  which 28 382 are `e_lookup_local`; the `l` lines add about 1.2 MB.
- Build: roc-types links most of the compiler, LLVM included, and is built
  on GitHub Actions (its build.yml, a 60-minute limit), not on this box. A
  new asset needs the branch pushed and the workflow run, which is the
  owner's call. A local build on 2 cores with no swap is likely well past
  10 minutes, so ask first.
- Install: the asset goes to `tools:roc-types-0.1.0_RC1`, which needs the
  tools mount writable (the owner's step).
- What it adds over today: Can's answer *after* checking, so an
  associated lookup the checker settles as local (`e_lookup_associated_local`,
  Expression.zig:202) arrives as `e_lookup_local` too.

**B. roc-ast runs Can on each file.** It would import `can`, and through
`eval` (the only public way to `compiled_builtins`) most of what roc-types
builds: the binary grows from 7.7 MB to about 50 MB and the build to
roc-types' size. A file canonicalized alone has no imports, so every
cross-module reference becomes a Can error the tool must ignore, which
breaks its contract of refusing what it can't read whole. It would also
miss the checker's settling of associated lookups, and duplicate
roc-types. Not recommended.

**C. roc-ast runs Can with an empty Builtin module.** Avoids the builtin
blobs, but no Roc path does it: `List` and `Str` fail to resolve, and
Can's invariants (`base.invariant`) are untested there. Not recommended.

## The join (kava-compiler's side, docs/PLAN.md there)

roc-ast's tree gives each source read (an `e-ident` node) and each binder
(a `p-ident` and its kin) a span. For each source read, the `l` records at
its span are Can's candidates. A desugared lookup's binding is at the
read's own span (interpolation), or at no roc-ast binder's span. So the
rule: of the candidates, keep those whose binding span is a roc-ast
binder's span and differs from the read's span; exactly one distinct
binding span must remain, or the join fails loud, naming the read and the
candidates. A source read with no candidate fails too. Step 2 measures
this on the corpus before anything relies on it.

## Risks

- **Desugaring the rule misreads.** A desugared binding whose region is a
  real binder's (`?`'s Ok pattern, a `for` item) would pass the filter.
  Mitigation: exactly one distinct binding span per read, else fail; the
  corpus run says how many reads hit each case before the check is on.
- **Spans that differ by a byte.** A var read's region may or may not
  include its `$`; a pattern's region may cover an annotation. Measured in
  step 2; a systematic offset is fixed in the reader, never guessed per
  site.
- **Versions stay the walk's.** Can checks which binding and which var a
  read or assignment names; which assignment a var read sees is still the
  walk's model (the review's finding 2).
- **Pinned.** The CIR's shape (tag names, `s_reassign`'s fields) moves
  between Roc nightlies; format 2 holds for 0.1.0_RC1, and a pin move
  re-checks it, as every roc-types pin move does.
