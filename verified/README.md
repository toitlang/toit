<!--
Copyright (C) 2026 Toit contributors.

This library is free software; you can redistribute it and/or
modify it under the terms of the GNU Lesser General Public
License as published by the Free Software Foundation; version
2.1 only.

This library is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
Lesser General Public License for more details.

The license can be found in the file `LICENSE` in the top level
directory of this repository.
-->

# Verified crates

| Path | Content |
|---|---|
| `core/` | Verus-verified interpreter core linked into the VM (see `core/NOTES.md`, `core/TRUSTED.md`). |
| `spec/` | Executable specification of the bytecode machine, verified opcode implementations, format 2 and its verifier (see `spec/DESIGN.md`). |
| `vmverify/` | The format-2 verifier as the VM runs it at untrusted launch (trusted conversion from VM memory, plain Rust, audited), and the one Rust static library the VM links (see `vmverify/README.md`). |
| `check.sh` | The merge gate (below). |
| `TRUSTED.toml` | Allowlist of every place where code is trusted instead of proven. |
| `THEOREMS.txt` | Generated list of what the crates claim, for review. |
| `RLIMIT.toml` | The proofs' resource margin: the threshold share of its rlimit no verified function may exceed in any Verus invocation of the gate, and the reviewed exceptions. |
| `VERUS-PIN` | The Verus release the proofs are checked with (version, archive SHA-256, toolchain, vstd); `tools/verus_pinned.sh` locates it (below). |
| `CADICAL-PIN` | The SAT solver CaDiCaL of two EC618 CBMC families (version, source archive SHA-256); `tools/cadical_pinned.sh` locates or builds it (below). |
| `tools/` | Toit tools (a Toit project; `make download-packages` installs its packages): the escape-hatch scanner `trust_audit.toit` used by `check.sh` (regression test: `tools/tests/trust_audit_test.sh`), the test drivers and their shared `harness.toit`. Run them with `toit run verified/tools/NAME.toit -- ARGS`. `gen_prim_arity.toit` generates the verifier's primitive table `spec/src/v2/prim_arity.rs` from `src/primitive.h`: after every change of a module or primitive there, run `toit run verified/tools/gen_prim_arity.toit` (from a fresh worktree: `tools/worktree-setup.sh` first, which installs the packages; or `toit pkg install --project-root verified/tools`) and commit the table; `check.sh` section `prim-arity` fails while it is stale. |

## The gate: `verified/check.sh`

Run before every merge that touches `verified/` (a few minutes; with `--tests` tens of minutes, see below):

```sh
verified/check.sh            # Verus + escape-hatch audit
verified/check.sh --tests    # also layout check, spec tests, sandbox ctests
```

It fails (non-zero exit) unless:

0. **The pinned tools** are there at their recorded versions (section
   `pinned-tools`, the first; when it fails no other section runs: "The
   pinned tools check" below).
1. **Verus** reports `0 errors` in every invocation of sections `verus`
   (spec, core, core with `split-loop`; 64-bit words), `verus32` (the same
   for 32-bit words), `verus-cargo` (`cargo verus verify` on `core/`: the
   core with Cargo's default features, as the ctest `verified_core_verify`
   runs it) and `verus-gc` (the collector, both widths). All of them prove
   against one vstd: the crates.io version the lock files pin, with its
   `alloc` feature, verified by the same Verus and Z3 (the release
   `VERUS-PIN` pins, below; `tools/verus_target.sh`;
   docs/sandbox-guarantee.md section 2.1 lists the invocations). Verified-item counts and times are printed. Then
   section `rlimit-margin` (`tools/rlimit_margin.sh`) reads the
   per-function resource use of all of them (Verus' JSON output) and fails
   when a function used more than the threshold share of its rlimit
   (`RLIMIT.toml`: 50 %, and a reviewed allow-list) in any invocation; it
   prints the ten closest. Not in the gate (most of an hour), run before
   the integration branch advances over core or collector proof changes
   and weekly: `verified/check.sh --only proof-stress` (`tools/
   proof_stress.sh`), the theorems and the 20 closest functions under
   three Z3 seeds and three crate names, failing when one fails in any.
2. **Every escape hatch is allowlisted** in `TRUSTED.toml` with a one-line
   justification and the exact count per item; unlisted occurrences, count
   changes, `TODO` justifications and stale entries all fail. The scanner
   tokenizes Rust (comments and strings never count), tracks `verus!`
   regions and attaches attributes to the item that follows. As an
   independent check, every location `verus --no-cheating` rejects must be
   one the scanner flagged. The audit is `tools/trust_audit.toit`; it needs
   a `toit` executable (the build's SDK, else one on the `PATH`).
   Section `heap-writers` (`tools/heap_writers_check.sh`): the functions
   that may write the heap view's memory are exactly those
   `core/heap-writers.txt` lists, and `Heap`'s memory is private to
   `view.rs` (`gc/REFINE.md` 8.9). Section `trusted-quotes`
   (`tools/trusted_quotes_check.sh`): every contract `core/TRUSTED.md`
   quotes is the code's, whitespace-normalised, and the functions of
   `core/trusted-quotes.txt` are quoted; a difference passes only while
   `core/TRUSTED-PENDING.txt` lists it with the proposal that clears it
   (`--extract TYPE::NAME --with-doc` prints the text to quote).
3. With `--tests`: the self-tests of `heap-writers` and `trusted-quotes`
   (each violation planted in a copy), the audit's regression test
   (`tools/tests/trust_audit_test.sh`), the layout check (`verified_core_layout`),
   `spec/tests/run_tests.sh` and `ctest -R '^tests/sandbox/'` in
   `build/host` (or `--build DIR`); skipped when there is no build.

The checks are named sections: `verified/check.sh --list [--tests]
[--slow]` prints them, `verified/check.sh --only NAME[,NAME...] [--logs
DIR]` runs just those (exit status 3: nothing failed but a section was
skipped). The audit reads the `verus --no-cheating` logs of section
`verus`, so it needs `--logs` of a run that did `verus`. Each section ends
with a line in the summary: passed, FAIL or skipped, and its time.

### The whole gate in parallel: `verified/gate.sh`

`verified/gate.sh [--logs DIR] [--slow] [--allow-skip]` runs the full
merge flow of a checkout, builds included (`make sdk`, `make
download-packages`, `ninja -C build/host`, `build_test_assets`, the ASan
build in `build/asan`, `make TARGET=host32 sdk`), every section of
`check.sh --tests` as `check.sh --only NAME`, and `ctest` of the host build,
as a dependency graph run in parallel (the graph is drawn at the top of
the script). Each part logs to `DIR/NAME.log` (default
`build/gate/<date-time>`); the summary lists each part as passed, FAILED,
skipped or not run (a part it needs did not pass) with its time, and the
exit status is 0 only when every part passed. A section that check.sh
lists but the graph lacks stops the gate before it starts. Ctest failures
other than those in `GATE_CTEST_KNOWN_FAILURES` (default: the multicast
test `tests/udp-reuse-port-test.toit`) fail it; "Not Run" always does.
An interrupt stops every part (each runs in its own session; all its
processes get TERM, then KILL after 30 s).

To gate a commit without touching the current checkout:

```sh
tools/gate-commit.sh COMMIT LOG-DIR    # [--worktree DIR], gate.sh flags after LOG-DIR
```

It creates (or reuses, if clean) the worktree `<main checkout>-gate`,
checks out COMMIT there, links the SDK sources (`tools/worktree-setup.sh
--links-only`) and runs that commit's `verified/gate.sh --logs LOG-DIR`.
Reuse keeps its builds (incremental after the first run; each build
directory is configured again first, so the binaries carry the commit's
version); the ccache cache, cargo's registry, the toit package cache and
the matrix tools and memory queue are shared with other checkouts.
Afterwards the matrix's work directory keeps only its logs, changes the
gate made to tracked files (`THEOREMS.txt`: the commit's copy is stale)
are saved as `LOG-DIR/worktree-changes.diff` and undone, and the disk use
left behind is printed (about 4 GB of builds; the matrix needs about 8 GB
at peak, see `cxx/annotated/README.md`).

Measured 2026-11-24 on the shared 32-core machine (load 20-85): the
serial flow (builds, `check.sh --tests`, `ctest`) took 118 min, of which
the residual C++ matrix 73; `gate.sh` took 47 min in a fresh worktree and
31 min in a reused one, the matrix being the critical path (everything
else is done within 8 min). The matrix's time depends mostly on the
machine-wide model-checker memory budget other checkouts' runs share.

Reported, never failing: allowlisted items that `core/TRUSTED.md` (or
`spec/DESIGN.md` for the spec crate) does not mention, closed and opaque
spec fns, proof fns with an empty body and a non-trivial `ensures`,
`#[verifier::rlimit]` overrides. `THEOREMS.txt` is rewritten on every run;
commit it, and review its diff, whenever it changes.

## The Verus pin: `VERUS-PIN`

The proofs are checked with one Verus release, pinned in `VERUS-PIN`: its
version (`0.2026.11.02.8bf68ee`), the release archive's name, SHA-256 and
URL (the asset of the GitHub release `release/VERSION` of
verus-lang/verus), the archive's top directory, the Rust toolchain the
release needs (its `version.json`: `1.99.1`), the Z3 it ships (4.16.0) and
the crates.io vstd the crates' `Cargo.lock` files pin. Every use of Verus
in the repository runs that release: `check.sh` (all sections; its `ieee`
section uses the release's Z3), `gc/check.sh`, `tools/verus_target.sh`,
`tools/rlimit_margin.sh`, `tools/proof_stress.sh`, the `verus-trial` job
of `cxx/annotated/run.sh` and the ctest `verified_core_verify`
(`cargo verus verify`). A `verus` of another version on the `PATH` (a
system update of the `verus-bin` package, for example) is never used.

`tools/verus_pinned.sh` prints the release's directory (`--run CMD ...`
runs CMD with it first on the `PATH` and `VERUS_Z3_PATH` its Z3). It takes,
in this order:

1. `$TOIT_VERUS_DIR`, if set; its `verus --version` must be the pinned
   version, else the script fails (it never falls back silently);
2. the directory of the `verus` on the `PATH` (links resolved), if it
   reports the pinned version;
3. the cache `${TOIT_VERUS_CACHE:-${XDG_CACHE_HOME:-~/.cache}/toit-sandbox/verus}/VERSION`,
   shared by all worktrees (about 133 MB per version). When it is missing
   it is filled once, under a lock, from the first available archive:
   `$TOIT_VERUS_ARCHIVE`; the AUR package's download in
   `~/.cache/yay/verus-bin/`; a download of the pinned URL (not with
   `TOIT_VERUS_OFFLINE=1`). The archive's SHA-256 is checked against the
   pin before it is unpacked (an archive named by `TOIT_VERUS_ARCHIVE` or
   downloaded with another hash is refused); it is unpacked beside the
   cache entry and renamed into place.

It also checks that the pinned Rust toolchain is installed. When it fails,
its message names the pin, the `verus` on the `PATH` and how to provide
the archive. `verus_target.sh` builds each per-target installation
(`build/verus-TARGET`) from that directory (its stamp holds the version
and the directory) and fails when a crate's `Cargo.lock` pins another vstd
than `VERUS-PIN`. Section `verus-pin-self-test` (`verus_pinned.sh
--self-test`) checks the order and the refusals with fake releases and
archives in temporary caches. Old cache entries are not removed
automatically: delete `~/.cache/toit-sandbox/verus/OLD-VERSION` by hand.

To move to a newer Verus release:

1. Take the release's x86-64 Linux asset
   (`https://github.com/verus-lang/verus/releases/download/release/VERSION/verus-VERSION-x86-linux.zip`),
   compute its SHA-256 and compare it with an independent record (the
   AUR package `verus-bin`'s `sha256sums` for that version). Read its
   `verus-x86-linux/version.json` for the toolchain and run its `z3
   --version`.
2. Update `VERUS-PIN` (version, archive, sha256, url, toolchain, z3, vstd)
   and, in every crate (`core`, `spec`, `gc`, `gc/nopanic`, `vmverify`,
   `vmverify/staticlib`, `certdiff`), the versions of `vstd` and its companions
   (`verus_builtin`, `verus_builtin_macros`, `verus_state_machines_macros`,
   `verus_syn`, `verus_prettyplease`) in `Cargo.lock` to the crates.io
   release published with it (`cargo update -p vstd --precise
   0.0.0-YYYY-MM-DD-HHMM`; the vstd of a release is named after its date,
   one or two days before the release's own). Install the toolchain and
   its i686 target (`rustup toolchain install T; rustup +T target add
   i686-unknown-linux-gnu`).
3. Run the whole gate (`verified/gate.sh`) and `check.sh --only
   proof-stress`. Expect to break: vstd's API (renamed or moved lemmas,
   broadcast groups, `prelude` items the `verus!` macro expands to: the
   2026-12-13 release does not compile the 2026-11-01 vstd), proofs that
   need more or other hints and functions closer to their rlimit
   (`RLIMIT.toml`), the attribute list of `tools/trust_audit.toit`
   ("checked against Verus 0.2026.11.02") and the `--no-cheating` output
   the audit cross-checks (its fixtures in `tools/tests/trust_audit/`),
   the JSON output `check.sh`, `rlimit_margin.sh` and `proof_stress.sh`
   read. `THEOREMS.txt` must not change except where a proof was changed
   on purpose.
4. The verification epoch does not depend on the Verus version (toolchains
   are not among its inputs; `verification-epoch.cmake`), but
   docs/sandbox-guarantee.md section 2.1 names the version: that is an
   in-force text, changed by its review process in the same change.

## The CaDiCaL pin: `CADICAL-PIN`

Two EC618 CBMC families of the residual C++ matrix
(`gc-ec618-page-realloc_commit`, `gc-ec618-thread-tags`) and their mutants
run CBMC with the SAT solver CaDiCaL (`--external-sat-solver cadical`;
`cxx/annotated/README.md`, "The EC618 families' solver"). The solver is
pinned in `CADICAL-PIN`: its version (`2.1.2`), and the source archive of
the upstream release tag `rel-2.1.2` of arminbiere/cadical (GitHub's
archive of the tag: the release has no other assets), its name, SHA-256
and URL. The archive the AUR package `lean` downloads for its own build
(`~/.cache/yay/lean/cadical-2.1.2.tar.gz`, PKGBUILD `sha256sums`) has the
same bytes (checked 2026-12-20). The jobs require it: they fail, naming
the locator, when it cannot be located, and never run with CBMC's
built-in solver.

`tools/cadical_pinned.sh` prints the directory of the pinned `cadical`
(`--run CMD ...` runs CMD with it first on the `PATH`). It takes, in this
order:

1. `$TOIT_CADICAL_DIR`, if set; its `cadical --version` must be the pinned
   version, else the script fails (it never falls back silently);
2. the directory of the `cadical` on the `PATH` (links resolved), if it
   reports the pinned version;
3. the cache `${TOIT_CADICAL_CACHE:-${XDG_CACHE_HOME:-~/.cache}/toit-sandbox/cadical}/VERSION`,
   shared by all worktrees (1.4 MB: the executable, its license and
   `BUILD-INFO`, which records the archive, the compiler and the flags).
   When it is missing it is built once, under a lock, from the first
   available source archive: `$TOIT_CADICAL_ARCHIVE`; lean's download in
   `~/.cache/yay/lean/` (only when its SHA-256 is the pin's); a download
   of the pinned URL (not with `TOIT_CADICAL_OFFLINE=1`). The archive's
   SHA-256 is checked against the pin before it is unpacked. The build is
   the solver's own `./configure && make` with the system's C++ compiler
   (`CXX`, `CXXFLAGS` and the like unset; `TOIT_CADICAL_JOBS`, make's job
   count, 4), in a directory beside the cache entry; the result is renamed
   into place only when its `cadical --version` is the pinned one (about
   45 s of wall time, 2.5 min of CPU time, with GCC 16.2).

The build is not bit-for-bit reproducible (CaDiCaL records the build date
and compiler in its binary), and it need not be: which build of the solver
runs does not change a verdict (whether CBMC's formula is satisfiable does
not depend on the solver's build), only the run time. The pin keeps the
run times the jobs' CPU-time limits were set for, and keeps the jobs'
command lines, and with them the mutants' ledger hashes, fixed. Section
`cadical-pin-self-test` (`cadical_pinned.sh --self-test`) checks the order
and the refusals with fake solvers and source archives in temporary
caches. To move to another CaDiCaL release: update `CADICAL-PIN` (version,
archive, sha256, url, directory; compare the hash with an independent
record, such as a distribution's package of that version), run the two
families and their mutants (`cxx/annotated/run.sh gc-ec618-`,
`run.sh --slow-mutants gc-ec618-`) and compare their CPU times with the
limits. Old cache entries are not removed automatically.

## The pinned tools check: section `pinned-tools`

`check.sh`'s first section, `pinned-tools` (`tools/pinned_tools_check.sh`),
checks that the tools whose versions the repository records are there at
those versions, one line each: Verus (`verus_pinned.sh`) and CaDiCaL
(`cadical_pinned.sh`, which builds it into the cache when it is missing),
ESBMC and CBMC of the tools directory (`cxx/env.sh`) against
`ESBMC_VERSION` and `CBMC_VERSION` of `cxx/install-tools.sh`, VeriFast
(`cxx/annotated/env.sh`) against the `VERIFAST_VERSION` that file sets by
default. When it fails, `check.sh` runs no other section and `gate.sh`
starts no other part (every part needs it): a gate in a changed
environment (a system update, a missing tools directory) fails in seconds,
naming the tool, instead of after hours on the part that uses it. Section
`pinned-tools-self-test` runs it on fake tools.

Tools the gate takes from the system without a recorded version (the host
compilers, Clang and `clang-query`, CMake, the default Rust toolchain,
`jq`, binutils, the device GCCs found by search) are not checked here.

## Escape-hatch kinds (`kind` in `TRUSTED.toml`)

The list was checked against Verus 0.2026.11.02: by probing which
`#[verifier::...]` names the installed `verus` accepts, by reading vstd
and verus_builtin_macros, and from `verus --help`.

| Kind | Meaning |
|---|---|
| `external_body`, `external`, `external_fn_specification`, `external_type_specification`, `external_trait_specification`, `external_trait_extension`, `external_derive` | Body or item not verified; contract assumed. |
| `assume_specification` | Assumed contract for a foreign function. |
| `axiom` | `axiom fn`: bodiless proof fn (implicitly `external_body`). |
| `uninterp` | `uninterp spec fn`: no assumption by itself, but listed for review. |
| `bodiless_spec` | Spec fn without body or `uninterp` (Verus treats it as `external_body`). |
| `assume`, `admit` | `assume(e)`, `admit()`, `assume_(e)`. |
| `assume_new` | `Ghost::assume_new` / `Tracked::assume_new[_fallback]`. |
| `inline_air` | `inline_air_stmt` (needs `-V allow-inline-air`). |
| `assume_termination`, `exec_allows_no_decreases_clause` | Termination assumed. |
| `truncate` | Cast wraps without proof obligation. |
| `when_used_as_spec`, `ghost_wrapper`, `tracked_*_primitive`, any unknown `verifier::` attribute | Listed so that new attributes fail closed. |
| `verus_internal`, `verus_attr`, `inner_attr` | `#[verus::internal(...)]`, other `#[verus::...]`, module or crate level `#![verifier::...]`. |
| `cfg` | `cfg`/`cfg_attr`/`cfg!` on `verus*` or `toit_vcore_hosted` (Verus sees different code than rustc builds). `use` items are exempt. |
| `unsafe` | Any `unsafe` block, fn or impl. |
| `plain_rust_file`, `plain_rust_item` | Code outside `verus!` (not verified): a whole file, or one item in a file that has `verus!` blocks. |
| `cargo_metadata` | `[package.metadata.verus]` option other than `verify = true`. |

Report-only: `opaque`, `opaque_outside_module`, `rlimit`, `closed`.
Benign (not listed): mode, trigger and prover-selection attributes such as
`spinoff_prover`, `nonlinear`, `integer_ring`, `bit_vector`,
`loop_isolation`, `type_invariant`.

## Changing the trusted base

After adding or removing a trusted item, run
`verified/check.sh --update-allowlist`: it rewrites `TRUSTED.toml`, keeps
existing justifications, and adds new entries with `TODO`, which fail until
replaced by a real justification. Update `core/TRUSTED.md` too.

## Worktrees

`tools/worktree-setup.sh` prepares a fresh git worktree for building (links
the ESP-IDF sources from the main checkout, enables ccache sharing, builds
the SDK and test assets). After it, `source build/worktree-env.sh` before
running `make` by hand.
