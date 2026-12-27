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

Use `--modes` to choose what to compare, and `--sdk` to use another SDK.

## Random programs

The random programs have nested blocks, loops, `try`-`finally`, and non-local
branches, which are hard for the type propagation and the optimizations. Each
one is generated from a seed, so a problem can be reproduced. If seed 42 is
different, this prints its program:

```
build/host/sdk/bin/toit run tests/compare/compare.toit -- random --print 42 42
```

A change to `programs.toit` can change the programs for all seeds.

## Results

| Result | Meaning |
|---|---|
| `same` | The program behaves the same in all modes. |
| `unstable` | It prints something else each time, for example timings. |
| `invalid` | It doesn't compile in any of the modes. |

Anything else is an error. Tests that depend on how they are compiled are listed
in `SKIPPED-TESTS`.
