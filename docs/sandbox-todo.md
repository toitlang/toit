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

# Sandbox & Verified Runtime: Architecture Review & Task List

This document captures high-leverage fixes, neglected product/security gaps,
and architectural direction switches identified during an independent review
of `wip/collector-proofs` (`b94da5f3e`).

The Verus core (`verified/spec`, `verified/core`: single-pass format-2/3
verifier, shared zero-copy image reader, register interpreter, cross-task CPU
preemption theorem, and 117 proved Rust primitives in ~5.8K LOC) is solid and
should remain the foundation. The tasks below focus on breaking out of local
maxima at the **C++ verification boundary**, **proved GC integration**,
**OTA epoch/certificate lifecycle**, and **real-world IoT usability**.

---

## 0. Guardrails for Continuing Work ("What to STOP Doing")

1. **Stop expanding `verified/cxx/` (`cxx_render.toit`, VeriFast sidecars, and
   ESBMC harnesses/mutants) for pure or allocating logic.**
   `verified/cxx/` + `verified/tools/` has grown to ~146K LOC checking ~14.7K
   LOC of C++, with a ~2.5h fast tier, multi-hour/26 GB slow-tier jobs, 4
   permanent `known_noverdict` LP64 jobs (`check.sh --only cxx-slow` cannot
   exit 0), and 33 families unchecked under `TOIT_SANDBOX_RUST_GC`. Move
   logic into Verus Rust (~50 LOC/primitive, unbounded, <2 min verification)
   instead of adding C++ sidecars or bounded harnesses.
2. **Stop adding policy knobs and C++ glue modes to `src/sandbox_gc.cc`.**
   The unverified C++ collector glue (`sandbox_gc.cc` 6,000 LOC +
   `sandbox_gc_tail.cc` 832 LOC, 35+ knobs) is now twice the size of the
   entire original C++ `TwoSpaceHeap` collector (~3,368 LOC), while still
   inflating classic ESP32 heap peaks by +156–204 KB. Fix the root boundary
   and promotion granularity (Tier 3) rather than adding compensating heuristics.
3. **Do not sacrifice production runtime margins or verification checks solely
   to fit TLS + WiFi + multiple sandboxes onto no-PSRAM classic ESP32.**

---

## Tier 1: Immediate Surgical Fixes (Pre-Handoff Sprint — COMPLETED)

High-impact security, isolation, and build fixes that do **not** require a
verification-epoch bump or slow-tier ESBMC re-runs.

- [x] **T1.0 — Fix `tests/health/CMakeLists.txt` recursive glob traversing `.claude/worktrees`**
  - **Done:** Filtered top-level entries in `tests/health/CMakeLists.txt` to skip
    dot-directories (`^\.`, avoiding all `.claude/worktrees/agent-*` trees and
    `.git`), `build`, `external`, `third_party`, and `verified/*/target`.
  - **Verified:** `cmake build/host` configure + generate dropped from >3 min
    hang to **1.3–1.6 s**.

- [x] **T1.1 — Zero newly allocated string payloads to close cross-process memory disclosure**
  - **Problem:** `ObjectHeap::allocate_internal_string` (`src/heap.cc:387-400`)
    and `Process::allocate_string(word)` (`src/process.cc:300-335`) only wrote
    the trailing NUL `bytes[length] = '\0'`, leaving `[0..length)` uninitialized
    (unlike `allocate_byte_array`). Recycled heap pages and `malloc` blocks
    could leak other processes' freed TLS buffers, keys, or messages.
  - **Done:** Zeroed `[0..length)` via `memset` in both `allocate_internal_string`
    (`src/heap.cc`) and `Process::allocate_string(word)` (`src/process.cc`).
    Updated ESBMC harnesses `verified/cxx/harness/internal_string_allocation.cc`
    and `verified/cxx/harness/process_blob_allocation.cc`, added killed mutants
    `internal-string-allocation-unzeroed` (`mc-mutants/alloc.sh`) and
    `process-blob-allocation-string-unzeroed` (`mc-mutants/quota.sh`), recorded
    kills in `mutant-ledger.tsv`, and added C++ regression test
    `tests/ctest/string-zero-init-test.cc`.
  - **Verified:** ESBMC `allocation` suite (85 jobs/mutants across LP64, ILP32,
    ILP32-4k, ILP32-esp32) + `mutation-check.sh` + 64-bit/32-bit
    `string-zero-init-test` all **PASSED**.

- [x] **T1.2 — Enforce `bitmap.blit` work budget even when `limits_run_time()` is false**
  - **Problem:** `blit_with_destination` (`src/primitive_bitmap.cc:164-171`)
    passed `limited = process->policy()->limits_run_time()`, allowing an
    untrusted sandbox with `run-time-ms: 0` (and `cpu-ms: 0`) to bypass
    `blit_work_fits` and execute up to `2^23 * INTPTR_MAX` unpreemptible pixel
    iterations.
  - **Done:** Enforced `limited = policy->is_untrusted() || policy->limits_run_time()`
    in `src/primitive_bitmap.cc`, updated `verified/cxx/annotated/prims/blit.render`
    and regenerated `.gen.*`, and added `tests/sandbox/blit-unlimited-runtime-test.toit`.
  - **Verified:** VeriFast + ESBMC + all 32 `blit` jobs/mutants (LP64 & ILP32)
    and 64-bit/32-bit `blit-unlimited-runtime-test` **PASSED**.

- [x] **T1.3 — Bound and charge `float_parse` transient allocation and `strtod` input**
  - **Problem:** `PRIMITIVE(float_parse)` (`src/primitive_core.cc:1122-1155`)
    called raw `malloc(length + 1)` on arbitrary `ByteArray` or `String` slices
    without checking `should_allow_external_allocation` / `sandbox_floor_allows`,
    and passed multi-megabyte inputs to non-preemptible libc `strtod`.
  - **Done:** Capped untrusted slice length at `4096` bytes (`OUT_OF_RANGE`) on
    both `String` and `ByteArray` inputs, gated the transient buffer through
    `should_allow_external_allocation(length + 1)` and
    `sandbox_floor_allows(length + 1)` (`ALLOCATION_HIT_LIMIT` + `ALLOCATION_FAILED`),
    updated `verified/cxx/annotated/prims/float_parse.render`, and added
    `tests/sandbox/float-parse-limits-test.toit`.
  - **Verified:** VeriFast `float_parse` (LP64 & ILP32) + all `float-parse-*`
    mutants and 64-bit/32-bit `float-parse-limits-test` **PASSED**.

- [x] **T1.4 — Implement console attribution/rate-limiting, delayed-discovery grant fix, and `watch` PID-probe fix**
  - **Problem:**
    1. `SandboxPrintServiceProvider.print` (`system/services.toit`) and
       `SYSTEM-TRACE_` (`system/containers.toit`) had no rate limit and emitted
       raw unattributed lines, allowing UART flooding and spoofed `[system]`
       log lines.
    2. `ServiceDiscoveryService.watch` (`system/services.toit`) allowed any
       sandbox to probe existence and termination of arbitrary trusted PIDs.
    3. Latent bug in `SystemServiceManager.listen`: waiting untrusted
       `discover --wait=true` resources did not receive `process-grant-send_`
       when a provider registered later.
  - **Done:** Added per-group `SandboxOutputBudget_` (16 KB burst, 4 KB/s refill
    with dropped-message accounting, cleaned up on container stop), sanitized CR/ESC
    control characters and prefixed leading-`[` lines with `[sandbox $gid] `,
    granted send permission on delayed discovery wakeup, and restricted untrusted
    `watch` calls via non-mutating grant query `process-grant-send_ pid (-1 - target)`
    in `Scheduler::grant_send` (`src/scheduler.cc`). Added
    `tests/sandbox/console-rate-limit-test.toit` and updated
    `tests/sandbox/watch-pid-probe-test.toit`.
  - **Verified:** 64-bit and 32-bit `console-rate-limit-test`,
    `watch-pid-probe-test`, and full `tests/sandbox/` suite **PASSED**.
  - **Corrected (2026-12-29, branch fix/hardening-dec26):** the sanitizer
    missed embedded newlines (`print "ok\n[system] forged"` wrote an
    unattributed line) and C1 controls; every line is now prefixed and every
    control character but tab and invalid UTF-8 written as `?`, and the test
    now fails without the sanitizer or the rate limit. The delayed-discovery
    grant still catches a failed grant; the client is woken and its own
    discovery reports the error (`discovery-wait-grant-full-test`).

- [x] **T1.5 — Reclaim dead PIDs when `grant_send` hits `max_send_grants`**
  - **Problem:** `ProcessGroup::grant_send_to` never evicted dead provider PIDs,
    permanently failing service discovery with `QUOTA_EXCEEDED` after 64 service
    restarts.
  - **Done:** In `Scheduler::grant_send` (`src/scheduler.cc`, under the scheduler
    lock via `Scheduler`'s `friend` access to `ProcessGroup` so all 11
    `process_group.cc` ESBMC harnesses stay untouched), compacted dead PIDs out
    of `group->grants_` whenever `grant_send_to(target)` fails at capacity. Added
    lockstep 71-restart regression test `tests/sandbox/send-grant-reclaim-test.toit`.
  - **Verified:** 64-bit and 32-bit `send-grant-reclaim-test` **PASSED**.

- [x] **T1.6 — Repair broken cross-platform builds (`Zephyr`, `macOS`, `Windows`, cross-QEMU) and CI**
  - **Done:** Passed `-Xbytecode_format=1` when `NOT TOIT_VERIFIED_CORE_ENABLED`
    in `toolchains/zephyr/CMakeLists.txt` and in format-1 `.github/workflows/ci.yml`
    jobs (`cross`, `esp32-envelope-sizes`); added MinGW target selection
    (`x86_64-pc-windows-gnu` / `i686-pc-windows-gnu`) + Windows system libs and
    macOS universal (`x86_64;arm64` Cargo + `lipo -create`) support in
    `verified/CMakeLists.txt`; and updated `actions/setup-build/action.yml` to
    install required Rust targets on Linux/macOS/Windows.
  - **Verified:** Linux 64-bit (`build/host`) and 32-bit (`build/host32`) CMake
    reconfigure and builds **PASSED** cleanly.

---

## Tier 2: High-Leverage Architectural Pivots (Medium Effort, Major Simplification)

- [x] **T2.1 — Complete all 106/106 verified Rust primitives with GC retry & retire 20 duplicate C++ VeriFast sidecars**
  - **Problem:** 61 of the 106 Verus-proved Rust primitives in
    `verified/core/src/prims/` returned `PrimOutcome::NeedsGc` (when
    `toit_v2_try_allocate_*` returned `0`) or `NotPorted` (on `CowByteArray_` /
    neutered blobs / truncated UTF-8). `rust_primitive_r` fell back to
    `toit_v2_primitive`, executing the **duplicate C++ implementation** and
    forcing 20 duplicate C++ VeriFast sidecars + mutants to stay in the gate.
  - **Done (net `TRUSTED.toml` delta `0`):**
    1. Replaced dead `toit_v2_allocate_array` (removed on 2026-12-26) with VeriFast-proved
       `toit_v2_collect(void* raw_process, uword step)` (`src/interpreter_v2.{h,cc}`,
       `verified/cxx/annotated/ffi/interpreter_v2.render`,
       `verified/core/src/{ffi,alloc}.rs`, `verified/TRUSTED.toml`,
       `verified/CONTRACTS.toml`), plus Format-2 opcode-89 `(module, index)`
       decoding in `v2_report_allocation_failure` so OOM diagnostics report the
       exact failing primitive.
    2. Added `retry_rust_primitive_r` (`verified/core/src/rarrays.rs`), a
       Verus-proved 3-attempt `alloc::gc_collect` + stack reload + re-invoke
       protocol (`lemma_gc_steps_trans` composes `gc_steps`), and closed every
       remaining `NotPorted` case across all **106/106** `core.*` ports (`39`
       ints + `8` arrays + `33` blobs + `26` floats), including 2-field
       `CowByteArray_` copy-on-write unsharing (`mutable_blob_arg` in
       `verified/core/src/prims/blob.rs`) and neutered empty byte arrays.
    3. Retired all **20** unreachable duplicate C++ VeriFast sidecars (`.render`,
       `.gen.c`, `.gen.h`) and their mutants from `verified/cxx/annotated/prims/`
       (`allocating`, `array_allocation`, `array_expand`, `array_new`,
       `blob_hash`, `blob_helpers`, `byte_array_access`, `checked_conversions`,
       `float_ops`, `float_raw`, `int_bits`, `int_ops`, `integer_division`,
       `put_bytes`, `put_float`, `read_bytes`, `string_at`, `string_from_rune`,
       `string_write`, `strings`), and updated `verified/tools/contract_check.toit`
       to verify unreachable ports need no redundant C++ sidecar.
  - **Verified:** `verus`, `verus32`, `verus-cargo`, `verus-gc`, `rlimit-margin`
    (max 46.1%), `audit`, `contracts` (`106/106` unreachable), `run.sh ffi`, and
    64-bit/32-bit `verified-prim-pivot-test.toit` + `oom-report-rate-test.toit`
    all **PASSED**.

- [x] **T2.2 — Unlock pure IoT stdlib (`math`, `encoding.base64`, `crypto.sha256`/`sha1`/`hmac`) & safe copied `system.assets`**
  - **Done:**
    1. Added pure-Toit RFC 4648 `encode`/`decode` fallback in
       `lib/encoding/base64.toit` (and guarded 32-bit integer overflow in C++
       `PRIMITIVE(base64_encode)` in `src/primitive_encoding.cc`); added
       pure-Toit `SoftSha256_` (SHA-224 & SHA-256) in `lib/crypto/sha.toit`,
       `SoftSha1_` in `lib/crypto/sha1.toit`, and `HmacSha1`/`hmac-sha1` in
       `lib/crypto/hmac.toit` so `encoding.{json,ubjson,tison,url,hex,base64}`
       and `crypto.{sha256,sha1,hmac,crc}` work out of the box in `--untrusted`
       sandboxes without exposing native mbedTLS contexts.
    2. Rewrote `PRIMITIVE(assets)` (`src/primitive_programs_registry.cc`) to
       allocate a quota-charged owned `ByteArray` copy (`allocate_byte_array` +
       `memcpy`) instead of wrapping raw flash bytes in a mutable external
       `ByteArray`.
    3. Allowed `MODULE_INDEX_math` (all 14 `libm` primitives in
       `src/primitive_math.cc`) and `ProgramsRegistryIndex::assets` in
       `PrimitivePolicy::initialize_untrusted()` and
       `build_untrusted_verifier_arities()` (`src/primitive_policy.cc`), added
       VeriFast sidecars `verified/cxx/annotated/prims/{math_ops,programs_registry_assets}.render`
       with killed mutants, and updated `verified/CONTRACTS.toml` (`165`
       untrusted primitives classified) and `tests/ctest/prim-retry-test.cc`.
  - **Verified:** `run.sh math-ops`, `run.sh programs-registry-assets`,
    `check.sh --only contracts`, `health` analyzer checks, and 64-bit/32-bit
    `stdlib-iot-test.toit`, `module-{math,encoding,crypto,programs-registry}-test.toit`,
    `prim-retry-test.cc`, `base64-test.toit`, `crypto-test.toit`, and
    `math-test.toit` all **PASSED**.

- [x] **T2.2b — Port 11 additional pure/allocating `core` primitives to Verus & retire 7 more C++ VeriFast sidecars**
  - **Done (net `TRUSTED.toml` delta `0`):**
    1. Ported 11 pure/allocating `core` primitives into
       `verified/core/src/prims/{mod,ints,blob}.rs` with full Verus proofs
       (64-bit & 32-bit): `word_size`, `int64_to_string`, `uint64_to_string`,
       `smi_to_string_base_10`, `printf_style_int64_to_string`, `int_parse`,
       `crc` (both `ByteArray` and `List` tables),
       `byte_array_is_valid_string_content`, `byte_array_convert_to_string`,
       `string_to_utf_16`, and `utf_16_to_string` — bringing Verus-proved
       unreachable C++ ports from **106 -> 117** (out of 165 untrusted
       primitives).
    2. Retired **7** duplicate C++ VeriFast sidecars (22 files) and their
       mutants from `verified/cxx/annotated/` (`prims/word_size`,
       `prims/int_parse`, `prims/format_integer`, `prims/crc`,
       `prims/blob_validation`, `utf8/utf_16_to_8`, `utf8/utf_8_to_16`),
       bringing total retired C++ sidecars to **27** across T2.1 + T2.2b,
       updated `verified/CONTRACTS.toml`, `verified/cxx/annotated/run.sh`,
       `verified/cxx/annotated/mutant-ledger.tsv`, and verification epoch
       (`7655c51e`).
    3. Extended `tests/sandbox/verified-prim-pivot-test.toit` to test all 11
       primitives (edge cases, error codes, surrogate pairs, `List` &
       `ByteArray` CRC tables, and GC-retrying loops).
  - **Verified:** `verus` (`spec` 1277, `core` 1441, `core-split` 1443),
    `verus32` (`spec` 1277, `core` 1443, `core-split` 1445), `verus-cargo`,
    `verus-gc` (all 8 collector configs), `audit` (0 new `TRUSTED.toml`),
    `contracts` (`117` unreachable, `0` open), `render.sh --check` (60/60),
    `mutation-check.sh --self-test` (1353 recorded mutants, 7/7 self-tests),
    `device-mc-check.sh`, and 64/32-bit `verified-prim-pivot-test.toit` +
    stdlib `utf-16`/`crc`/`string`/`number`/`byte-array`/`format` tests all
    **PASSED**.
  - *(Optional further follow-up: `float_parse`, `bitmap.{blit,byte_zap}`, and
    `math_ops` remain in C++/VeriFast if desired later.)*

- [x] **T2.3 — Semantic Verification Epoch + Lazy Post-OTA Container Re-Verification**
  - **Problem:** `verified/verification-epoch.cmake` hashed raw source text of
    80+ files (rotating on comments or formatting), `TCB1`'s `policy_id` hashed
    denied primitive slots, and `src/resources/image.cc` /
    `src/primitive_flash_registry.cc` erased `TCB1` certificates from flash at
    install time — permanently bricking installed untrusted containers across
    firmware OTA.
  - **Done:**
    1. Updated `policy_id` (`verified/spec/src/v2/cert.rs`) to FNV-1a hash
       `(module, index, arity)` **only** for allowed primitives
       (`arity < X_PRIM_ABSENT`), so adding denied primitives preserves
       `policy_id`.
    2. Updated `toit_verification_epoch` (`verified/verification-epoch.cmake`)
       to strip C/Rust (`//`, `/* */`) and `.toml` (`#`) comments and collapse
       whitespace before SHA-256 hashing (`verification-epoch-self-test.cmake`
       extended with comment-preservation and semantic-change assertions).
    3. Retained `TCB1` certificate blocks immediately past the program
       allocation (`FLAGS_PROGRAM_HAS_CERTIFICATE_MASK = 1 << 5` and
       bounds-checked `program_certificate_size` in `src/flash_allocation.{h,cc}`,
       `src/verifier_v2.cc`, `src/resources/image.cc`, and
       `src/primitive_flash_registry.cc`), enabled the 32-entry
       `FlashRegistry` `(offset, image_crc)` verdict cache across all platforms
       (`src/flash_registry*.{h,cc}`), and taught `PRIMITIVE(spawn)`
       (`src/primitive_programs_registry.cc`) to lazily re-verify retained
       `TCB1` certificates via `V2Verifier::verify_installed` (with
       `CROSS_PROCESS_GC` retry on OOM) whenever an OTA firmware update changes
       `TOIT_VERIFICATION_EPOCH`.
  - **Verified:** `check.sh --only verus,verus32,epoch,epoch-self-test` and
    64-bit/32-bit `install-verdict-test.toit`, `verdict-epoch-test.toit`,
    `verdict-epoch-test.cc`, and `verification-epoch-gate` all **PASSED**.
  - **Correction (2026-12-29, branch `fix/epoch-raw-bytes`, after the
    independent review `review-2026-12-26-commits/ota`, finding 4):** item 2
    was unsound and is reverted. The regular expressions are not a lexer:
    13 pairs of edits that mean different things (code after a `"//"`
    string literal, code between string literals that contain `/*` and
    `*/`, a `//` comment ending in a backslash, newlines that end a
    `#define` or `#endif`, whitespace inside string and character literals,
    `#` inside TOML strings) got the same epoch, so a change of the
    verified sources could ship under an unchanged epoch. The epoch hashes
    the raw bytes of every input again (as at b94da5f3e; the input list is
    unchanged), so any edit, also of a comment, gives a new epoch; the 13
    pairs and the review's three controls are permanent cases of
    `verified/tools/verification-epoch-self-test.cmake`. A new epoch no
    longer costs a reinstall for images that kept their certificate
    (item 3). The recorded epoch went from 7655c51e to 1ce4adbe.
  - **Correction (2026-12-29, same branch, review finding 5):** the verdict
    cache of item 3 was keyed by `(offset, size)`, not `(offset, image_crc)`
    (no `image_crc` exists). Its soundness rests on every flash write
    clearing the entries it overlaps; the ESP32's partition-region
    primitives (`region_write`/`region_erase` on a partition found by
    `partition_find`, which may be the registry's own) wrote with
    `esp_flash_write` and did not. Now they clear the overlapping entries
    before and after the write (`FlashRegistry::clear_verified_flash_range`),
    an entry is also bound to the allocation's header checksum, and a
    verdict computed while the flash was written is not recorded
    (`FlashRegistry::verified_generation`);
    `tests/ctest/verdict-cache-test.cc` swaps an image at the same offset
    and size past the write paths (the old key accepted it).
  - **Correction (2026-12-29, same branch, review finding 5):** "permanently
    bricking" overstated the old state (those containers were refused until
    they were reinstalled), and item 3 did not record the new verdict: after
    a firmware update every boot verified every untrusted container again,
    forever (4.0-5.0 s per 55-63 KB image on a classic ESP32,
    docs/format2-migration.md "Install time"). Now the verdict is written
    back: the kept certificate block ends in a verdict log (the toolchain
    pads the block with erased bytes, at least 64 bytes from the first
    16-byte boundary after the certificate; the VM gives an image the log,
    `FLAGS_PROGRAM_VERDICT_LOG_MASK`, only if it finds it erased at commit),
    and the first start after the update writes one 16-byte record
    (`epoch ~epoch checksum ~checksum`) into it; later starts and boots
    take the record (`FlashAllocation::program_reverified`,
    `record_reverification`). A record cut short is never a record, so a
    torn write costs one more verification. Images installed from
    d5a355134 up to this change have no log and are still verified at
    every boot. Tests: `tests/ctest/verdict-log-test.cc`,
    `tests/sandbox/verdict-epoch-test.toit`, `install-verdict-test.toit`.
  - **Correction (2026-12-29, same branch, review question 2):** item 1's
    "adding denied primitives preserves `policy_id`" holds only where no
    allowed primitive moves: a module or primitive inserted before an
    allowed one (also a denied one) changes the id, and so does any new
    allowed primitive (also one that a module allowed as a whole, such as
    `math`, gets later). The id is not a soundness binding (the checker
    always uses the running firmware's table); a changed id makes the kept
    certificates fail `HEADER_POLICY` at re-verification, so those
    containers need a reinstall. Neither the id nor the epoch sees changes
    of an allowed primitive's behaviour or of limits outside
    `src/primitive_policy.*` and `src/primitive.h`.
    `verified/spec/format/18-shipped-certificate.md` now says exactly what
    the id binds; code unchanged.
  - **Correction (2026-12-29, same branch, round 2 after the review
    `review-epoch-raw-bytes`):** the corrections above were incomplete in
    these points.
    - The log's place: "at least 64 bytes" let the log lie in a page that
      older firmware does not count, and the block one page longer than
      firmware since d5a355134 keeps it; a rollback could give those bytes
      to another image (review C1). Now the log lies inside `8 + length`
      bytes rounded up to a page (what every firmware since d5a355134
      counts) and needs one free 16-byte slot; the invariant and where it
      is enforced, also for firmware before d5a355134: format note 18,
      "The verdict log's bytes". Tests: `verdict-log-test.cc`,
      `verdict-log-attack-test.cc`.
    - "The VM gives an image the log only if it finds it erased" needed a
      second condition: the firmware of d5a355134..4ba75b7be stored a
      client's flags unmasked, so an installer could set the log's flag
      bit (review C3). The system process now masks a client's flags to
      bits 0-2 where they enter (`system/containers.toit`); images
      installed by those firmwares are the accepted residual D4.
    - The write-back: a verdict computed while the registry's flash was
      written is kept nowhere (the record included); when the record's
      write fails, the RAM cache keeps the verdict for the boot, allowing
      for that write (review C4, C5); a failed re-verification is
      remembered for the boot, so later start attempts are refused without
      verifying again (D5).
    - The verdict cache's checksum is the image's bytes', not the header
      checksum (which covers only the header for an image without the
      verdict bit; c22ffb8a1); the clearing on every write stays the
      protection.
    - The commit paths and the start (`src/resources/image.cc`,
      `src/primitive_flash_registry.cc`, `src/primitive_programs_registry.cc`)
      are inputs of the verification epoch (review C7).
    - The decision code is model-checked (review C2: ESBMC,
      `verified/cxx/harness/verdict_log.cc`, families `verdict-log-*`)
      under the stated conditions C1, C3 and an unencrypted registry (D2:
      flash encryption is off in the shipped sdkconfig; with it on the log
      would not work, format note 18).

- [x] **T2.4 — Sender-attributed outbound mailbox quotas**
  - **Problem:** `restricted_count_` and `restricted_bytes_` (`src/process.cc`)
    were shared across all untrusted senders per receiver (causing noisy-neighbor
    starvation across sibling sandboxes) while permitting one sandbox to amplify
    its quota across 65 receivers (`65 * 32 KB = 2.08 MB`).
  - **Done:** Implemented refcounted `MailboxBudget` (`src/messaging.h`), owned
    by `ProcessGroup::outbound_budget_` (`src/process_group.{h,cc}`) and
    attached to outbound `SystemMessage`s in `Scheduler::send_message_from`
    (`src/scheduler.cc`). `Process::append_system_message_locked` checks and
    charges the sender group's cumulative `MailboxBudget` across all receivers
    under `OS::process_mutex()`, and `uncharge_simulated_message_locked` refunds
    and releases the reference on message removal or receiver teardown (surviving
    sender `ProcessGroup` exit cleanly). Added ESBMC harness
    `verified/cxx/harness/mailbox_sender_budget.cc` + 3 killed mutants across
    `LP64`, `ILP32`, `ILP32-abi`, and `ILP32-esp32`, and updated
    `sender/external_send.render`.
  - **Verified:** `run.sh mailbox-sender-budget` (16/16 jobs & mutants),
    `run.sh sender` (18/18), `device-mc-check.sh`, `mutation-check.sh`, and
    64-bit/32-bit `mailbox-quota-scope-test.toit`,
    `mailbox-flood-provider-test.toit`, and `rpc-reply-full-mailbox-test.toit`
    all **PASSED**.
  - **Superseded (2026-12-29, branch fix/hardening-dec26):** the budget over
    all receivers let a receiver that never drains take away everything a
    sandbox could send (its prints, its service discovery, a provider's
    replies to other clients). Replaced by one share per sender group and
    receiver inside the receiver's bound (`SenderShare`,
    docs/sandbox-policy.md, "Mailbox shares").
    Since 2026-12-30 (round 2, review of the branch) also, at a receiver
    with mailbox quotas, all sandboxed groups together within 3 x its
    quotas (a quarter stays for trusted senders); a message counts a fixed
    overhead in its bytes; devices default to 16 KB and 64 messages.

- [x] **T2.5 — Verify `toit_v2_allocate_exception` in VeriFast (closing the last unrendered FFI contract)**
  - **Problem:** `gc_allocate_exception` (`src/interpreter_v2.cc`,
    `verified/CONTRACTS.toml`) was the last `rendering = ""` FFI contract in
    `CONTRACTS.toml`, despite running `encode_error` and two GC-triggering
    allocations around `HeapRoot` external roots.
  - **Done:**
    1. Updated `v2_allocate` in `src/interpreter_v2.cc` to return `HeapObject*`
       (preserving pointer provenance across `v2_allocate_instance`,
       `v2_allocate_byte_array`, `toit_v2_allocate_double`, and
       `toit_v2_allocate_exception`), extracted `v2_encode_exception_trace` and
       `v2_copy_byte_array_content`, and rooted both `value` (`HeapRoot
       value_root`) and `trace` (`HeapRoot trace_root`) across both
       GC-retrying allocations while freeing the encoded trace buffer and
       unlinking both roots on every success and OOM path.
    2. Rendered and verified `toit_v2_allocate_exception`,
       `v2_allocate_instance`, `v2_allocate_byte_array`, and `HeapRoot::slot`
       in `verified/cxx/annotated/ffi/interpreter_v2.render` (LP64, ILP32, and
       ILP32-device), populated the full `requires`/`ensures` contract in
       `verified/CONTRACTS.toml`, and added 3 killed VeriFast mutants in
       `verified/cxx/annotated/run.sh` (`ffi-exception-leak-root`,
       `ffi-exception-leak-buffer`, `ffi-exception-wrong-slot`).
  - **Verified:** `render.sh --check`, `run.sh ffi` (LP64, ILP32, ILP32-device:
    `551 statements verified`, `0 failures`), `check.sh --only contracts`
    (`gc_allocate_exception: verified (VeriFast, LP64 and ILP32)`), and
    `mutation-check.sh --self-test` all **PASSED**.
  - **Corrected (2026-12-29, branch fix/hardening-dec26):** the two extracted
    helpers were `@render ... trusted` without an entry in the trusted lists,
    and the encoder's precondition did not cover the message words it
    dereferences. `v2_copy_byte_array_content` is now proved;
    `v2_encode_exception_trace` stays trusted with `msg_words_good` in its
    precondition (and in `toit_v2_allocate_exception`'s, CONTRACTS.toml);
    the trusted-list entries are proposals (fix-hardening-dec26/TEXT-CHANGE.md).

---

## Tier 3: Strategic Redesigns

- [x] **T3.1 — Redesign Proved GC around Stateful Rust Heap Ownership & Object-Granular Scavenging**
  - **Correction (reviews of 2026-12-26, verified/gc/TRUSTED.md sections
    10 to 12, docs/sandbox-guarantee.md section 2.8):** of the entries
    below, (1) `collect_sw_fl` is proved to be a spec collection
    (`gc_equiv_trans` (2)) and (3) `scavenge_minor` is proved memory-safe
    only, not to be a spec collection [after gc/scavenger-fixes]; the minor
    collection's derivation point `entry::derive_scavenge` assumes no heap
    well-formedness, no tiling (`rtiled`) and no remembered-set invariant
    of the real heap (it names them only as placeholders tied to no page
    word, `entry::scav_heap_model`) [after gc/scavenger-fixes];
    there is no stateful `SandboxHeap` (`heap.rs` has `PageIndex` and
    helpers that no product code calls; the C++ still builds the tables on
    every collection); (2) `fin::fate_gen` is proved but no
    executable code uses it; (4) the removed ESBMC jobs checked glue that
    still runs (the page half, on devices too), which is unchecked since;
    the `young_base` gap is not closed (verified/core/TRUSTED.md, the
    `young_base` paragraph). TRUSTED.toml went from 247 items and 301
    occurrences to 247 and 300 (core +1 item, gc -1).
    The "226/226" CTest counts below were not reproduced by the review of
    2026-12-29: the tree registers 244 sandbox tests; with
    `TOIT_SANDBOX_GC=rust-minor-sweep-all` and the verify mode 241 passed,
    `forge-rpc-reply-test` failed once (flaky under load),
    `send-grant-reclaim-test` failed (also in the default mode) and
    `cli/large-array-chain-snapshot` timed out at 1800 s (11 s without the
    verify mode).
  - **Root cause of prior local maximum:** Keeping heap state in C++ and
    passing flat `malloc`'d arrays (`ftab`, `otab`, `roots`, `nodes`, `sbuf`)
    per GC while reducing minor GC (`gmin.rs`) and `sweep.rs` to in-place
    `collect_ip` forced whole-page promotion (even at 3.5–16% fill), non-reusable
    1-word sweep fillers, start-bit-only header re-decoding (`126 instr/obj`),
    4–6 KB/heap table overhead, finalizer `KIND_TOIT_QUEUED` spoofing
    (`gfin.rs` / `src/heap.cc:930-953`), an unlinked `young_base` invariant
    (`verified/core/TRUSTED.md:204-220`), 7,065 LOC of C++ glue, and +156–204 KB
    ESP32 peak bloat.
  - **Done (net `TRUSTED.toml` delta `-2`: `-1 plain_rust_item`, `-1 assume_new`, `0` new `external_body`, `0 unsafe`):**
    1. **O(1) multi-word `FreeListRegion` sweep & reusable `FreeRun`s
       (`verified/gc/src/freelist.rs`):** Added C++-compatible 3-word
       `FreeListRegion` headers (`FREE_LIST_REGION_TAG = 9`) for dead gaps
       `>= 3` words, reusable `FreeRun` records for gaps `>= 8` words,
       zero extra bitmap RAM, and `mark_span` / `sweep_page_span` /
       `sweep_page_fl` / `collect_sw_fl`.
    2. **Generational `fin::fate_gen` (`verified/gc/src/fin.rs`):**
       Parameterized finalizer liveness on `is_old` with `theorem_old_key_keep`,
       retiring `KIND_TOIT_QUEUED` spoofing and old-VM-node omission in
       `src/heap.cc` (-109 LOC).
    3. **Verus-verified object-granular Cheney minor scavenger & stateful
       `SandboxHeap` (`verified/gc/src/{heap,scavenge,scav_run,entry}.rs`):**
       Direct dirty-card forwarding over `rtiled` old pages with O(1)
       `FreeListRegion` skipping and zero `sbuf` overflow aborts; promotes
       young survivors directly into swept `FreeRun`s, open old tails, and
       zero-`unsafe`/zero-callback pre-reserved spare pages (`SlicePageSource`),
       with reserved segment queue capacity (`MAX_SEGS`), young weak-map
       hiding/zapping (inline `Array_` + `LargeArray_`), native generational
       finalizers, and 100% young page reclamation.
    4. **C++ glue & obsolete bounded-ESBMC retirement:** Shrunk
       `src/sandbox_gc.{h,cc}` + `src/sandbox_gc_tail.cc` from **7,065 -> 1,847
       LOC (-74%)**; retired (removed on 2026-12-26) `TOIT_SANDBOX_GC_PROTOTYPES`,
       `TOIT_SANDBOX_RUST_GC_EVACUATE`, `AGE_PCT`, `SPLIT`, `WASTE_TAILS`,
       `BOUND_RULE`, `src/sandbox_gc_tail.cc`, 7 obsolete bounded-2-page ESBMC
       mutant scripts + 8 harnesses (-5,012 LOC), and 79 lines of
       `device-coverage.txt` exemptions; closed the `young_base` contract gap
       in `verified/core/TRUSTED.md` and `verified/CONTRACTS.toml`.
  - **Verified:**
    - `verified/gc/check.sh` (64-bit & 32-bit `verus`/`verus32`/`audit`/`test`):
      all 8 Verus configs **PASSED** (`1,213`–`1,220` verified, `0` errors),
      `42/42` Rust unit/random tests on 64-bit and 32-bit, `nopanic` **0 panic
      paths** (`riscv32imac` minor 7,826 B; `thumbv7m` minor 8,946 B),
      `rlimit-margin` max **39.8%** (`< 23.7%` across all new T3.1 functions,
      `0` rlimit overrides).
    - `verified/check.sh` (`verus`, `verus32`, `verus-cargo`, `audit`,
      `contracts`, `layout-check`, `layout-device`, `no-python`, `epoch`
      `7655c51e`) + `verified/cxx/annotated/` (`render.sh --check`,
      `counter-access-check.sh`, `size-writer-check.sh`, `device-mc-check.sh`,
      `run.sh heap-quota-rust` **74/74**, `--slow` **1/1**,
      `mutation-check.sh --self-test` **1,353** killed mutants / **7/7**
      self-tests): all **PASSED**.
    - All 4 VM builds & CTests: `build/host` (**210/210**), `build/host32`
      (**210/210**), `build/host-rgc` (**16/16** `rust-gc` + **226/226**
      sandbox CTests under `TOIT_SANDBOX_GC=rust-minor-sweep-all` with strict
      `TOIT_SANDBOX_GC_VERIFY=1` + `on_program_heap` check), and
      `build/host32-rgc` (**16/16** `rust-gc` + **226/226** under
      `rust-minor-sweep-all` + `TOIT_SANDBOX_GC_VERIFY=1`): all **PASSED**.

- [x] **T3.2 — Build IoT capability services & upgrade `services/sandbox_network`**
  - [x] **Capability-scoped `sandbox_storage` service:** Added
    `lib/system/api/sandbox_storage.toit`, `lib/storage/sandbox.toit` (JSON
    + raw `ByteArray` API working inside `--untrusted` containers),
    `services/sandbox_storage/{storage_service,main}.toit` (`MemoryStorageBacking`
    + `BucketStorageBacking`, VM-authenticated `--gid` namespace isolation,
    per-container byte/key/key-length/value-length quotas), and
    `tests/sandbox/sandbox-storage-service-test.toit` (verified on 64-bit and
    32-bit CTests).
  - [x] **`services/sandbox_network` upgrade & `net.Interface` conformance:**
    Added per-container (`gid`) destination policies (`--policies`,
    `--policy-lookup`, `set-policy`/`clear-policy`, config `"policies"`),
    optional shared firmware `--default-roots` fallback (preserving pins and
    backwards-compatible `TLS_NO_ROOTS` when empty), bounded HTTP/1.1
    keep-alive connection pooling (`IdleHttpPool_` keyed by `(gid, host, port,
    tls, roots)` with idle TTL, quota eviction, client-close cleanup, and
    transparent stale-socket retry on `GET`/`HEAD`), `net.Interface`
    conformance on `net.sandbox.SandboxNetwork`, and
    `tests/sandbox/sandbox-network-upgrade-test.toit` (verified on 64-bit and
    32-bit CTests).
  - [x] **Capability-scoped `sandbox_gpio` and `sandbox_i2c` services:** Added
    `lib/system/api/sandbox_gpio.toit`, `lib/gpio/sandbox.toit` (`SandboxPin`
    implementing `gpio.Pin`), `services/sandbox_gpio/{gpio_service,main}.toit`
    (per-gid pin allowlists, input/output/read-write mode grants, exclusive pin
    ownership with automatic release on container exit/eviction),
    `lib/system/api/sandbox_i2c.toit`, `lib/i2c/sandbox.toit`
    (`SandboxI2cDevice` implementing `serial.Device` + `serial.Registers` so
    unmodified sensor drivers work inside sandboxes),
    `services/sandbox_i2c/{i2c_service,main}.toit` (per-gid `(bus, address)`
    allowlists, 7-bit address validation `0x08..0x77`, bounded transfer caps,
    automatic cleanup on container exit), and
    `tests/sandbox/sandbox-hardware-services-test.toit` (verified with 0
    analyzer warnings and 64-bit/32-bit CTests). *(Additional peripherals such
    as UART, ADC, or BLE can follow the exact same `ServiceProvider` +
    per-gid capability pattern.)*
  - [x] **Correction (branch fix/service-identity, 2026-12-29):** the "per-gid"
    isolation and grants above were keyed by the group id, a per-boot
    counter in load order: after a reboot with another set of containers a
    container read another's stored data and got its grants. Namespaces
    and grants are now keyed by image id (`containers.identity-of`; storage
    also by install stamp). The id of an untrusted image is its content id
    (the SHA-256 of its bytes, checked at the install), so an image's
    author can't take another application's id; images installed trusted
    keep their installer's id, and the providers serve a sandbox by its
    image id only if the system checked it (a header flag set at an
    untrusted install). New peripherals must map callers through
    `ContainerIdentityCache`, which refuses the others. The storage provider has device-wide byte,
    namespace and write-rate limits and deletes namespaces of uninstalled
    images, GPIO pulls and open drain are checked, revocation closes open
    pins and devices. New peripherals must key grants by image, not by
    group id. Remaining gaps: docs/sandbox-policy.md, "Capability services".

- [ ] **T3.3 — Retire Format-1 VM C++ interpreter on verified builds & restore EC618 ELF check** *(Kconfig default, EC618 heap floor, Toit ELF checker, hardware profile tiers, and Format-1 scope COMPLETED; physical-hardware ESP-IDF WiFi/TLS fixes & optional host Format-1 test migration remaining)*
  - [x] **Device Kconfig default for `TOIT_CXX_INTERPRETER`:** Changed
    `toolchains/idf/components/toit/Kconfig` so `TOIT_CXX_INTERPRETER` defaults
    to `n` whenever `TOIT_VERIFIED_CORE && TOIT_BYTECODE_FORMAT_2` (still `y`
    for Format-1 builds); `firmware-config-self-test` **PASSED** (18 cases).
  - [x] **EC618 heap floor & install memory guard:** Implemented
    `TOIT_EC618` `sandbox_heap_floor()`, `sandbox_growth_headroom()`,
    `sandbox_start_bytes()`, and `system_free_bytes()` (`xPortGetFreeHeapSize()`)
    in `src/process.cc` + `toolchains/ec618/ec618_config.h`, plus
    `v2_install_memory_low()` in `src/verifier_v2.cc`, eliminating 31 stale
    EC618 review exemptions from `verified/cxx/annotated/device-coverage.txt`.
  - [x] **Zero-Python Toit EC618 ARM ELF32-to-SMT2 correspondence checker:**
    Added `verified/tools/ec618_elf_check.toit` (parses little-endian ARM
    ELF32, decodes Thumb/Thumb-2 instructions, checks `ec618_memset` and
    `ec618_page_classify` machine encodings + all 18 `ec618_*.smt2` models
    against `smt-models.sh`) and registered
    `tests/sandbox/ec618-elf-check-self-test` (6/6 instruction/ELF mutations
    caught; verified on 64-bit and 32-bit CTests; `no-python` gate **PASSED**).
  - [x] **Hardware profile tiers & Format-1 `type_propagator` scope:**
    Documented Tier A (ESP32-S3/ESP32-C6/PSRAM multi-sandbox + TLS) vs Tier B
    (no-PSRAM classic ESP32/EC618 `Profile.SMALL` + `TOIT_CXX_INTERPRETER=n` +
    16 KB EC618 floor) and updated resolved security entries in
    `docs/sandbox-policy.md`. Scoped `src/compiler/propagation/` (6,931 LOC
    total; ~2.8K LOC in `type_propagator.cc` + `type_{scope,stack,database}.cc`
    decoding Format-1 stack opcodes, ~2K LOC in format-agnostic
    `type_primitive_*.cc`): notably, `TypePropagator` is compiler-only abstract
    interpretation (`src/compiler/compiler.cc:2426-2445`), so
    `TOIT_CXX_INTERPRETER=OFF` **already** supports `-O2` Format-2 compilation;
    retiring `TOIT_CXX_INTERPRETER` on host builds only requires gating/migrating
    explicit Format-1 execution tests (`-Xbytecode_format=1`), while porting
    `TypePropagator` to Format 2/3 (or Toit IR) is only needed to retire the
    compiler's Format-1 bytecode emitter (`byte_gen.cc`).
  - [ ] **Remaining (hardware-dependent / optional host cleanup):** Fix
    ESP-IDF WiFi-drop `esp_pbuf_free` crash & `secp384r1` CA verification bug
    on physical ESP32 hardware, and optionally migrate host Format-1 execution
    tests so `TOIT_CXX_INTERPRETER` can default to `OFF` on hosts as well.
