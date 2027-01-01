# Comparing ways of compiling

A program must behave the same no matter how it is compiled. `compare.toit`
compiles programs in different modes, runs them, and checks that they print the
same and exit the same way.

Run it from the root of the repository after `make`. This compares `-O0` to
`-O2` for the tests in `tests`, which takes a few minutes, and for 200 random
programs:

```
build/host/sdk/bin/toit run tests/compare/compare.toit -- tests tests
build/host/sdk/bin/toit run tests/compare/compare.toit -- random 0 199
```

Use `--modes` to choose what to compare, and `--sdk` to use another SDK. The
`files` command compares single programs.

This compares native code to bytecodes, and needs the same compiler as
`toit compile --native`:

```
build/host/sdk/bin/toit run tests/compare/compare.toit -- --modes O2,native tests tests
build/host/sdk/bin/toit run tests/compare/compare.toit -- --modes O2,native random 0 49
```

## Random programs

The random programs have nested blocks, loops, `try`-`finally`, and non-local
branches, which are hard for the type propagation and the optimizations. They
also compute with numbers that are close to where integers overflow, and call
methods on objects.

Each program is generated from a seed, so a problem can be reproduced. If seed 42
is a problem, save its program, and make it smaller while it still is one:

```
build/host/sdk/bin/toit run tests/compare/compare.toit -- random --print 42 42 > random.toit
build/host/sdk/bin/toit run tests/compare/compare.toit -- files random.toit
```

A change to `programs.toit` can change the programs for all seeds.

## Results

| Result | Meaning |
|---|---|
| `same` | The program behaves the same in all modes. |
| `unstable` | It behaves differently each time, for example because it prints timings. |
| `timeout` | It runs until it is stopped in all modes. |
| `invalid` | It doesn't compile in any of the modes. |
| `problem` | It depends on the mode, or crashes. |

All programs that aren't `same` are listed, because they weren't really compared.
Only a `problem` is an error, but random programs must always be the `same`.

Two runs are the same if they print the same, exit the same way, and end with the
same exception. A program that is different runs once more in each mode, to see if
it is `unstable`. Tests that depend on how they are compiled are listed in
`SKIPPED-TESTS`.
