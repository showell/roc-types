## Names the canonicalizer resolves, for the `l` and `r` records: a
## parameter, a var and its reassignment, a local function that calls
## itself, a module value read from a function, and an interpolation.
app [main!] {}

greeting = "hello"

main! = |_args| {
	var $total = 1
	$total = $total + 2
	countdown = |n| if n == 0 { 0 } else { countdown(n - 1) }
	echo!("${greeting} ${$total.to_str()} ${countdown(3).to_str()}")
	Ok({})
}
