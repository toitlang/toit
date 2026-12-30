# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by an MIT-style license that can be
# found in the lib/LICENSE file.

# Most sandbox tests are a trusted driver that starts an untrusted container
# (and a trusted sibling) from its own image. See sandbox.toit.
# The tests of the structural verifier and the interpreter hardening fork
# toit.run and toit.compile, so they take both as arguments.
set(TOOL_TESTS
  "tests/sandbox/runtime-hardening-test.toit"
  "tests/sandbox/verify-reject-test.toit"
  "tests/sandbox/verify-launch-test.toit"
  "tests/sandbox/install-verdict-test.toit"
  "tests/sandbox/boot-refused-test.toit"
  "tests/sandbox/boot-oom-test.toit"
  "tests/sandbox/verdict-epoch-test.toit"
  "tests/sandbox/invalid-utf-8-literal-test.toit"
  "tests/sandbox/stale-tag-test.toit"
  "tests/sandbox/heap-floor-test.toit"
  "tests/sandbox/oom-report-rate-test.toit"
  "tests/sandbox/system-oom-request-test.toit"
  "tests/sandbox/sandbox-start-floor-test.toit"
  "tests/sandbox/reply-to-full-sandbox-test.toit"
  "tests/sandbox/reply-lost-test.toit"
  "tests/sandbox/system-oom-relief-test.toit"
  "tests/sandbox/floor-collection-test.toit"
  "tests/sandbox/kept-message-call-test.toit"
  "tests/sandbox/loop-forms-opt-test.toit"
  "tests/sandbox/untrusted-compile-test.toit"
  "tests/sandbox/stdlib-iot-test.toit"
  "tests/sandbox/console-rate-limit-test.toit"
  "tests/sandbox/trace-console-test.toit"
  "tests/sandbox/sandbox-identity-claim-test.toit"
  "tests/sandbox/sandbox-storage-identity-test.toit"
  "tests/sandbox/prim-reference-diff-test.toit"
  "tests/sandbox/list-add-byte-array-backing-test.toit"
)
# Tool tests that need more than the 120 s of the others, with their cap.
# verify-reject-test: 1500 single-byte mutations of a program, each verified
# (one CPU, no waiting): 21-26 s alone, 80-83 s next to 48 busy loops on 32
# cores (load ~70), up to 107 s in the gate (load 40-90 plus ctest -j32),
# where it timed out twice at 120 s.
set(SLOW_TOOL_TESTS
  "tests/sandbox/verify-reject-test.toit|300"
)
# Other tests that need more than the 40 s of the others, with their cap.
# try-finally-resource-test: an attempt at every depth and word offset
# around the stack overflow and at every depth with the heap at its quota.
# On the 32-bit host build with 32 kB pages and the default collector it
# took 33.8 s in the gate on 4b3d3b7fb and timed out at 40 s in the gate
# on 1b2cb5a36 (10.7-16.7 s with the proved collectors there, 4.0 s with
# 4 kB pages).
set(SLOW_TESTS
  "tests/sandbox/try-finally-resource-test.toit|120"
)
# The devices' 4 kB pages (TOIT_HOST_SMALL_PAGES, the 32-bit host build):
# a task's stack is at most one page, about 140 frames of a simple
# recursion (about 1,300 with 32 kB pages on 32 bits, 650 on 64 bits), as on
# a device. The tests that recurse deeper scale their depths to
# SANDBOX_DEPTH_PERCENT: the drivers read TOIT_TEST_DEPTH_PERCENT (below),
# the untrusted programs run here take it as --depth-percent=N.
if (TOIT_HOST_SMALL_PAGES)
  set(SANDBOX_DEPTH_PERCENT 20)
else()
  set(SANDBOX_DEPTH_PERCENT 100)
endif()
set(DEPTH_SCALED_RUN_TESTS finally-records try-tokens)

file(GLOB SANDBOX_TESTS RELATIVE ${TOIT_SDK_SOURCE_DIR} "*-test.toit")

foreach(file ${SANDBOX_TESTS})
  if("${file}" IN_LIST TOIT_SKIP_TESTS)
    continue()
  endif()
  if("${file}" IN_LIST TOOL_TESTS)
    add_test(
      NAME ${file}
      COMMAND $<TARGET_FILE:toit.run> ${file} $<TARGET_FILE:toit.run> $<TARGET_FILE:toit.compile>
      WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
      )
    set(timeout 120)
    foreach(entry ${SLOW_TOOL_TESTS})
      string(REPLACE "|" ";" fields "${entry}")
      list(GET fields 0 slow_file)
      if("${slow_file}" STREQUAL "${file}")
        list(GET fields 1 timeout)
      endif()
    endforeach()
    set_tests_properties(${file} PROPERTIES TIMEOUT ${timeout} ENVIRONMENT "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0")
  else()
    add_test(
      NAME ${file}
      COMMAND $<TARGET_FILE:toit.run> ${file}
      WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
      )
    set(timeout 40)
    foreach(entry ${SLOW_TESTS})
      string(REPLACE "|" ";" fields "${entry}")
      list(GET fields 0 slow_file)
      if("${slow_file}" STREQUAL "${file}")
        list(GET fields 1 timeout)
      endif()
    endforeach()
    set_tests_properties(${file} PROPERTIES TIMEOUT ${timeout} ENVIRONMENT "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0")
  endif()
endforeach()

# The random differential test of the Rust ports against the C++ primitives
# (verified/core/tests/prim_diff.sh), short: 2 seeds of 20,000 calls (the
# campaigns use 3 x 200,000 and more). Two-NaN payloads are ignored (they
# differ on 32-bit hosts, docs/sandbox-policy.md). Without gdb its check
# that the two runs take different implementations cannot run: then it
# exits 77 and ctest reports the test as skipped, not passed.
add_test(
  NAME verified/core/tests/prim_diff.sh
  COMMAND bash ${TOIT_SDK_SOURCE_DIR}/verified/core/tests/prim_diff.sh 2 20000 2
  WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
  )
set_tests_properties(verified/core/tests/prim_diff.sh PROPERTIES TIMEOUT 300 SKIP_RETURN_CODE 77
    ENVIRONMENT "BUILD=${CMAKE_BINARY_DIR};NAN2=ignore")

# The proved in-place collector (CMake TOIT_SANDBOX_RUST_GC): its tests are
# in rust-gc/, registered only when it is linked.
if (TOIT_SANDBOX_RUST_GC_ENABLED)
  set(file "tests/sandbox/rust-gc/table-oom-test.toit")
  add_test(
    NAME ${file}
    COMMAND $<TARGET_FILE:toit.run> ${file}
    WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
    )
  set_tests_properties(${file} PROPERTIES TIMEOUT 40 ENVIRONMENT
      "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0;TOIT_SANDBOX_GC=rust-inplace;TOIT_SANDBOX_GC_TABLE_FAIL=1")
  # A sandbox at the sandbox heap floor's growth mark whose stack must grow
  # right after a collection (reply-to-full-sandbox-test's second part: its
  # mailbox fills the simulated system heap): with the proved collector, the
  # stack fits only thanks to the spare page (SandboxRustCollector::
  # keep_spare_page; with TOIT_SANDBOX_GC_SPARE=never it ends with "out of
  # memory in 'stack grow'" on 4 kB pages, tools/host-small-pages.sh).
  set(file "tests/sandbox/reply-to-full-sandbox-test.toit")
  add_test(
    NAME "${file}-rust-gc"
    COMMAND $<TARGET_FILE:toit.run> ${file} $<TARGET_FILE:toit.run> $<TARGET_FILE:toit.compile>
    WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
    )
  set_tests_properties("${file}-rust-gc" PROPERTIES TIMEOUT 120 ENVIRONMENT
      "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0;TOIT_SANDBOX_GC=rust-inplace")
  # The growth budget near the growth mark (rust_gc_collect_first): the test
  # runs its program with the budget off and on (TOIT_SANDBOX_GC_SOFT_KB).
  set(file "tests/sandbox/rust-gc/growth-budget-test.toit")
  add_test(
    NAME ${file}
    COMMAND $<TARGET_FILE:toit.run> ${file} $<TARGET_FILE:toit.run>
    WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
    )
  set_tests_properties(${file} PROPERTIES TIMEOUT 120 ENVIRONMENT
      "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0;TOIT_SANDBOX_GC=rust-inplace")
  # The policy for trusted heaps with the proved collector in every process
  # (rust_gc_tables_optional, rust_gc_trusted_collect_first): the test runs
  # its program with TOIT_SANDBOX_GC=rust-inplace-all and the knobs.
  set(file "tests/sandbox/rust-gc/trusted-heaps-test.toit")
  add_test(
    NAME ${file}
    COMMAND $<TARGET_FILE:toit.run> ${file} $<TARGET_FILE:toit.run>
    WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
    )
  set_tests_properties(${file} PROPERTIES TIMEOUT 300 ENVIRONMENT
      "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0")
  # The proved minor collection (CMake TOIT_SANDBOX_RUST_GC_GEN, hosts):
  # old-to-young references through every store path and minor and full
  # collections alternating (the minor collection has no root buffer since
  # the redesign of 2026-12-26, so there is no buffer-full fallback to test), all in verify mode, with generations on at any
  # heap size and a one-page young space.
  if (TOIT_SANDBOX_RUST_GC_GEN_ENABLED)
    set(file "tests/sandbox/rust-gc/minor-test.toit")
    set(minor_env "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0;TOIT_SANDBOX_GC=rust-inplace-minor-all;TOIT_SANDBOX_GC_VERIFY=1;TOIT_SANDBOX_GC_GEN_MIN_KB=0;TOIT_SANDBOX_GC_YOUNG_KB=32")
    foreach(mode paths stress tail-skip)
      add_test(
        NAME "${file}-${mode}"
        COMMAND $<TARGET_FILE:toit.run> ${file} ${mode}
        WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
        )
      set(env "${minor_env}")
      if ("${mode}" STREQUAL "tail-skip")
        set(env "${env};TOIT_SANDBOX_GC_GEN_TAIL_SKIP=1")
      endif()
      set_tests_properties("${file}-${mode}" PROPERTIES TIMEOUT 300 ENVIRONMENT "${env}")
    endforeach()
    set(combined_modes)
    if (TOIT_SANDBOX_RUST_GC_SWEEP_ENABLED)
      list(APPEND combined_modes rust-minor-sweep-all)
    endif()
    foreach(combined ${combined_modes})
      foreach(mode paths stress tail-skip)
        set(name "${file}-${mode}-${combined}")
        add_test(
          NAME "${name}"
          COMMAND $<TARGET_FILE:toit.run> ${file} ${mode}
          WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
          )
        string(REPLACE "rust-inplace-minor-all" "${combined}" env "${minor_env}")
        set(env "${env};TOIT_SANDBOX_GC_SWEEP_MIN_KB=0;TOIT_SANDBOX_GC_SWEEP_FORCE=cycle;TOIT_SANDBOX_GC_GEN_FULL_EVERY=5")
        if ("${mode}" STREQUAL "tail-skip")
          set(env "${env};TOIT_SANDBOX_GC_GEN_TAIL_SKIP=1")
        endif()
        set_tests_properties("${name}" PROPERTIES TIMEOUT 300 ENVIRONMENT "${env}")
      endforeach()
    endforeach()
    set(shrink_modes "rust-inplace-minor-all" ${combined_modes})
    foreach(combined ${shrink_modes})
      set(name "${file}-shrink-${combined}")
      add_test(
        NAME "${name}"
        COMMAND $<TARGET_FILE:toit.run> -Xshrink_stacks_a_lot ${file} shrink
        WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
        )
      if ("${combined}" STREQUAL "rust-inplace-minor-all")
        set(env "${minor_env}")
      else()
        string(REPLACE "rust-inplace-minor-all" "${combined}" env "${minor_env}")
        set(env "${env};TOIT_SANDBOX_GC_SWEEP_MIN_KB=0;TOIT_SANDBOX_GC_SWEEP_FORCE=cycle;TOIT_SANDBOX_GC_GEN_FULL_EVERY=5")
      endif()
      if (NOT SANDBOX_DEPTH_PERCENT EQUAL 100)
        set(env "${env};TOIT_TEST_DEPTH_PERCENT=${SANDBOX_DEPTH_PERCENT}")
      endif()
      set_tests_properties("${name}" PROPERTIES TIMEOUT 300 ENVIRONMENT "${env}")
    endforeach()
  endif()
endif()
# The sweeping full collection (hosts, CMake TOIT_SANDBOX_RUST_GC_SWEEP;
# verified/gc/SWEEP.md): the test runs its program's scenarios with
# TOIT_SANDBOX_GC=rust-sweep[-all] in the verify mode.
if (TOIT_SANDBOX_RUST_GC_SWEEP_ENABLED)
  set(file "tests/sandbox/rust-gc/sweep-test.toit")
  add_test(
    NAME ${file}
    COMMAND $<TARGET_FILE:toit.run> ${file} $<TARGET_FILE:toit.run>
    WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
    )
  set_tests_properties(${file} PROPERTIES TIMEOUT 600 ENVIRONMENT
      "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0")
  set(file "tests/sandbox/rust-gc/sweep-refusal-test.toit")
  add_test(
    NAME ${file}
    COMMAND $<TARGET_FILE:toit.run> ${file} $<TARGET_FILE:toit.run>
    WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
    )
  set_tests_properties(${file} PROPERTIES TIMEOUT 600 ENVIRONMENT
      "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0")
endif()

# The sandbox network services (experimental, docs/sandbox-policy.md,
# "Network access"). The tests are their own project (they use the http
# package and start the provider container from their own image).
file(GLOB SANDBOX_NET_TESTS RELATIVE ${TOIT_SDK_SOURCE_DIR} "net/*-test.toit")
foreach(file ${SANDBOX_NET_TESTS})
  if("${file}" IN_LIST TOIT_SKIP_TESTS)
    continue()
  endif()
  add_test(
    NAME ${file}
    COMMAND $<TARGET_FILE:toit.run> ${file}
    WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
    )
  set_tests_properties(${file} PROPERTIES TIMEOUT 90 ENVIRONMENT
      "TOIT_BYTECODE_FORMAT=2;TOIT_V2_UNCHECKED=0")
endforeach()

# The sandbox tests start their untrusted containers from their own image,
# so the whole test is compiled in format 2 (TOIT_BYTECODE_FORMAT=2): the
# untrusted containers (and the trusted drivers) run on the verified core.
# The image must pass the untrusted rules, so it is compiled without the
# trusted-only opcodes (TOIT_V2_UNCHECKED=0) although the driver is trusted;
# the tool tests' child compilers inherit that. A program that is only run
# untrusted uses the user-facing switch instead (toit.run --untrusted, also
# for writing the snapshot: run-untrusted.cmake).
# Untrusted containers must be in format 2 (verified/core/DESIGN.md).

# Programs run directly as untrusted containers with 'toit.run --untrusted'.
set(UNTRUSTED_RUN_TESTS
  # Name, program, expected exit code, expected output (regex),
  # optionally output that must not appear (regex).
  "print|print-main.toit|0|hello from the sandbox"
  # Long messages are truncated at a character boundary.
  "print-long|print-long-main.toit|0|é[.][.][.].*done printing"
  "denied|denied-main.toit|0|hostname: PERMISSION_DENIED.*file: PRIMITIVE_LOOKUP_FAILED"
  # Large byte arrays work (external backing store, charged to the heap); the
  # explicit external and off-heap constructors are denied.
  "large-byte-array|large-byte-array-main.toit|0|100: size=100 zero=true last=42 filled=7.*10000: size=10000 zero=true last=42 filled=7.*1000000: size=1000000 zero=true last=42 filled=7.*buffer: hello.*external: PERMISSION_DENIED.*off-heap: PERMISSION_DENIED"
  # The system prints a sandbox's stack trace as a device does, in base64
  # (trace-console-test decodes this one and finds PERMISSION_DENIED).
  "uncaught|uncaught-main.toit|1|jag decode [A-Za-z0-9+/]+"
  # Pending unwindings (format 3: the token slots of the finally code, no
  # heap objects) across calls, stack growth, GC and task switches.
  "finally-records|finally-records-main.toit|0|0: 2000 boom.*2: 2000 boom.*r=1 \\[inner\\].*loop=100000.*finally records done"
  # The try/finally cases of format 3 (tests/try-tokens-test.toit), untrusted.
  "try-tokens|../../try-tokens-test.toit|0|try tokens done"
  # The verifier rejects deep sleep in untrusted programs at launch; the
  # program never runs.
  "deep-sleep|deep-sleep-main.toit|1|HALT 2.*VERIFICATION_FAILED|before deep sleep"
  # A weak map's unreachable value is replaced by null by an old-space
  # collection (the collector writes into a reachable object).
  "weak-map|weak-map-main.toit|0|key=null kept=present 7"
  # The same for a weak map whose backing is a large array (arraylets).
  "weak-map-large|weak-map-large-main.toit|0|large=true first=null last=null kept=present 7"
  # ByteOrder.put-uint with 9 bytes writes the same bytes in either order,
  # through the Rust port (a fresh byte array) and the C++ (a literal).
  # The primitives that write into an existing object refuse a program-heap
  # (read-only) destination and leave it unchanged (hardening tests of the
  # read-only part of the primitive contract, docs/sandbox-guarantee.md).
  "program-heap-write|program-heap-write-main.toit|0|byte_array_at_put raw: PERMISSION_DENIED unchanged.*byte_zap raw: PERMISSION_DENIED unchanged.*blit raw: PERMISSION_DENIED unchanged.*put_uint_big_endian copy: null unchanged copied.*add_finalizer raw: WRONG_OBJECT_TYPE unchanged.*string unchanged.*failures: 0|CHANGED|NOT COPIED"
  # The byte-array primitives read a neutered byte array and a resource
  # proxy as the C++ did (their ports never fall back to it).
  "opaque-byte-array|opaque-byte-array-main.toit|0|neutered: raw=true length=0 at=OUT_OF_BOUNDS put=OUT_OF_BOUNDS index-of=-1 equals-empty=true.*neutered: runes=0 json-number=INVALID_ARGUMENT json-string=false.*proxy: raw=false length=WRONG_OBJECT_TYPE at=WRONG_OBJECT_TYPE put=WRONG_OBJECT_TYPE index-of=WRONG_BYTES_TYPE equals-empty=WRONG_OBJECT_TYPE.*proxy: runes=WRONG_BYTES_TYPE json-number=WRONG_BYTES_TYPE json-string=WRONG_BYTES_TYPE.*done"
  "byte-order-width|byte-order-width-main.toit|0|big: \\[0, 255, 255, 255, 255, 255, 255, 255, 255\\] \\[0, 255, 255, 255, 255, 255, 255, 255, 255\\].*little: \\[255, 255, 255, 255, 255, 255, 255, 255, 0\\] \\[255, 255, 255, 255, 255, 255, 255, 255, 0\\].*eight: \\[1, 2, 3, 4, 5, 6, 7, 8\\]"
)

foreach(entry ${UNTRUSTED_RUN_TESTS})
  string(REPLACE "|" ";" fields "${entry}")
  list(GET fields 0 name)
  list(GET fields 1 program)
  list(GET fields 2 exit_code)
  list(GET fields 3 output)
  set(unexpected "")
  list(LENGTH fields field_count)
  if(field_count GREATER 4)
    list(GET fields 4 unexpected)
  endif()
  set(program_args "")
  if("${name}" IN_LIST DEPTH_SCALED_RUN_TESTS AND NOT SANDBOX_DEPTH_PERCENT EQUAL 100)
    set(program_args --depth-percent=${SANDBOX_DEPTH_PERCENT})
  endif()
  # Each program from source and from a snapshot, at the default level
  # (-O1) and at -O0 (the -O0 variants: same exit code and output).
  foreach(variant source snapshot source-O0 snapshot-O0)
    string(REPLACE "-O0" "" mode "${variant}")
    set(opt "")
    if(variant MATCHES "-O0$")
      set(opt "-O0")
    endif()
    set(test_name "tests/sandbox/cli/${name}-${variant}")
    add_test(
      NAME ${test_name}
      COMMAND ${CMAKE_COMMAND}
          -DTOIT_RUN=$<TARGET_FILE:toit.run>
          -DPROGRAM=${CMAKE_CURRENT_SOURCE_DIR}/cli/${program}
          -DMODE=${mode}
          -DOPT=${opt}
          -DCOMPILE_FLAGS=--untrusted
          -DEXPECTED_EXIT=${exit_code}
          "-DEXPECTED_OUTPUT=${output}"
          "-DUNEXPECTED_OUTPUT=${unexpected}"
          -DTMP=${CMAKE_CURRENT_BINARY_DIR}/cli-${name}-${variant}
          -DPROGRAM_ARGS=${program_args}
          -P ${CMAKE_CURRENT_SOURCE_DIR}/run-untrusted.cmake
      )
    set_tests_properties(${test_name} PROPERTIES TIMEOUT 40)
  endforeach()
endforeach()

# The weak maps again with the proved in-place collector for the untrusted
# container (TOIT_SANDBOX_GC=rust-inplace): it zaps in every collection,
# also through a large array's arraylets (verified/gc/src/itrace.rs).
if (TOIT_SANDBOX_RUST_GC_ENABLED)
  foreach(entry
      "weak-map|weak-map-main.toit|key=null kept=present 7"
      "weak-map-large|weak-map-large-main.toit|large=true first=null last=null kept=present 7")
    string(REPLACE "|" ";" fields "${entry}")
    list(GET fields 0 name)
    list(GET fields 1 program)
    list(GET fields 2 output)
    set(test_name "tests/sandbox/cli/${name}-rust-gc")
    add_test(
      NAME ${test_name}
      COMMAND ${CMAKE_COMMAND}
          -DTOIT_RUN=$<TARGET_FILE:toit.run>
          -DPROGRAM=${CMAKE_CURRENT_SOURCE_DIR}/cli/${program}
          -DMODE=source
          -DCOMPILE_FLAGS=--untrusted
          -DEXPECTED_EXIT=0
          "-DEXPECTED_OUTPUT=${output}"
          "-DUNEXPECTED_OUTPUT="
          -DTMP=${CMAKE_CURRENT_BINARY_DIR}/cli-${name}-rust-gc
          -P ${CMAKE_CURRENT_SOURCE_DIR}/run-untrusted.cmake
      )
    set_tests_properties(${test_name} PROPERTIES TIMEOUT 40 ENVIRONMENT
        "TOIT_SANDBOX_GC=rust-inplace")
  endforeach()
endif()

# A program whose own library lets a string slice cut a character makes a
# string that is not valid UTF-8; string_at reads only inside it (wave 10).
add_test(
  NAME tests/sandbox/cli/cut-slice-snapshot
  COMMAND ${CMAKE_COMMAND}
      -DTOIT_RUN=$<TARGET_FILE:toit.run>
      -DPROGRAM=${CMAKE_CURRENT_SOURCE_DIR}/cli/cut-slice-main.toit
      "-DEXPECTED_OUTPUT=size=7 at=null.*size=14 at=null"
      -DTMP=${CMAKE_CURRENT_BINARY_DIR}/cli-cut-slice
      -P ${CMAKE_CURRENT_SOURCE_DIR}/run-cut-slice.cmake
  )
set_tests_properties(tests/sandbox/cli/cut-slice-snapshot PROPERTIES TIMEOUT 60)

# Strings that are not valid UTF-8, made the same way, given to the
# primitives and the message encoder (the run-time half of
# invalid-utf-8-literal-test.toit).
add_test(
  NAME tests/sandbox/cli/invalid-strings-snapshot
  COMMAND ${CMAKE_COMMAND}
      -DTOIT_RUN=$<TARGET_FILE:toit.run>
      -DPROGRAM=${CMAKE_CURRENT_SOURCE_DIR}/cli/invalid-strings-main.toit
      "-DEXPECTED_OUTPUT=utf-16 units: 7 last: fffd.*encoded: [0-9]+.*encode-object: PERMISSION_DENIED.*send to system: WRONG_OBJECT_TYPE.*send nested: WRONG_OBJECT_TYPE.*done"
      -DTMP=${CMAKE_CURRENT_BINARY_DIR}/cli-invalid-strings
      -P ${CMAKE_CURRENT_SOURCE_DIR}/run-cut-slice.cmake
  )
set_tests_properties(tests/sandbox/cli/invalid-strings-snapshot PROPERTIES TIMEOUT 60)

# Strings made the same way that decode to a code point above U+10FFFF:
# string_to_utf_16 writes the C++ primitive's units (the high one not
# masked; the Rust port masked it until it was changed to match).
add_test(
  NAME tests/sandbox/cli/utf-16-above-unicode-snapshot
  COMMAND ${CMAKE_COMMAND}
      -DTOIT_RUN=$<TARGET_FILE:toit.run>
      -DPROGRAM=${CMAKE_CURRENT_SOURCE_DIR}/cli/utf-16-above-unicode-main.toit
      "-DEXPECTED_OUTPUT=110000 add: f4 90 80 80 -> 00 dc 00 dc.*110000 concat: f4 90 80 80 -> 00 dc 00 dc.*13ffff add: f4 bf bf bf -> bf dc ff df.*10ffff: ff db ff df.*done"
      -DTMP=${CMAKE_CURRENT_BINARY_DIR}/cli-utf-16-above-unicode
      -P ${CMAKE_CURRENT_SOURCE_DIR}/run-cut-slice.cmake
  )
set_tests_properties(tests/sandbox/cli/utf-16-above-unicode-snapshot PROPERTIES TIMEOUT 60)

# A list backed by a deep chain of large arrays, made by the program's own
# (patched) core library: list_add used to crash the VM in the C++
# Interpreter::fast_at (native stack overflow); the Rust port bounds the
# nesting (verified/core/src/prims/array.rs, large_slot), and so does
# fast_at now (tests/large-array-depth-test.toit).
# The program starts itself as the untrusted container without the policy's
# 2 s run-time limit (wall clock), which loaded machines exceeded (exit 241).
add_test(
  NAME tests/sandbox/cli/large-array-chain-snapshot
  COMMAND ${CMAKE_COMMAND}
      -DTOIT_RUN=$<TARGET_FILE:toit.run>
      -DPROGRAM=${CMAKE_CURRENT_SOURCE_DIR}/cli/large-array-chain-main.toit
      -DLIB_DIR=${TOIT_SDK_SOURCE_DIR}/lib
      "-DPATCH_FROM=  size_ /int ::= 0\n  vector_ /Array_ ::= ?"
      "-DPATCH_TO=  size_ /int := 0\n  vector_ /Array_ := ?"
      -DARGS=1000000
      "-DEXPECTED_OUTPUT=chain of 1000000 built.*add: STACK_OVERFLOW.*short chain: size=1 first=7.*survived"
      -DTMP=${CMAKE_CURRENT_BINARY_DIR}/cli-large-array-chain
      -P ${CMAKE_CURRENT_SOURCE_DIR}/run-patched-lib.cmake
  )
# The chain is a million live objects. A build with the proved collector
# may run it in verify mode (TOIT_SANDBOX_GC_VERIFY=1 from the caller's
# environment, as in check.sh --only sandbox32 and the integration runs, with
# TOIT_SANDBOX_GC=rust-minor-sweep-all): every minor collection is then
# checked against the whole old space before and after it
# (src/sandbox_gc.cc, verify_minor_cards and verify_pages). Two things keep
# that from growing with the square of the chain: the young space grows
# with the old space (an eighth of it, up to 32 pages; rust_gen_young_pages),
# so the minor collections are about allocation / (old / 8); and the checks
# walk only the old pages whose words changed since the last check
# (RustVerifyCache; the others are compared with a copy). 32-bit host build,
# loaded machine, 1000000: 15 s in verify mode (4021 minor collections), 4 s
# without; with a fixed 64 KB young space and no cache it took about 1500 s
# (31733 minor collections). The cap keeps room for loaded machines; other
# builds keep 120 s.
if (TOIT_SANDBOX_RUST_GC_ENABLED)
  set_tests_properties(tests/sandbox/cli/large-array-chain-snapshot PROPERTIES TIMEOUT 1800)
else()
  set_tests_properties(tests/sandbox/cli/large-array-chain-snapshot PROPERTIES TIMEOUT 120)
endif()

# FORMAT-1-ONLY (docs/format2-migration.md): delete with format 1.
# A format-1 snapshot is refused as an untrusted container in every build:
# untrusted programs never run on the C++ interpreter. The flag and the
# variable that used to allow it (-Xuntrusted_format1,
# TOIT_UNTRUSTED_FORMAT1=1) no longer exist and change nothing.
foreach(variant refused old-variable old-flag)
  set(env "TOIT_BYTECODE_FORMAT=1")
  set(run_flags "")
  if(variant STREQUAL "old-variable")
    set(env "TOIT_BYTECODE_FORMAT=1;TOIT_UNTRUSTED_FORMAT1=1")
  elseif(variant STREQUAL "old-flag")
    set(run_flags "-Xuntrusted_format1")
  endif()
  set(test_name "tests/sandbox/cli/format1-${variant}-snapshot")
  add_test(
    NAME ${test_name}
    COMMAND ${CMAKE_COMMAND}
        -DTOIT_RUN=$<TARGET_FILE:toit.run>
        -DPROGRAM=${CMAKE_CURRENT_SOURCE_DIR}/cli/print-main.toit
        -DMODE=snapshot
        -DRUN_FLAGS=${run_flags}
        -DEXPECTED_EXIT=1
        "-DEXPECTED_OUTPUT=FORMAT_2_REQUIRED"
        "-DUNEXPECTED_OUTPUT=hello from the sandbox"
        -DTMP=${CMAKE_CURRENT_BINARY_DIR}/cli-format1-${variant}
        -P ${CMAKE_CURRENT_SOURCE_DIR}/run-untrusted.cmake
    )
  set_tests_properties(${test_name} PROPERTIES TIMEOUT 40 ENVIRONMENT "${env}")
endforeach()

# The verification epoch (verified/verification-epoch.cmake): the build's
# epoch is the one of the sources, and the gate that records it fails when
# an input of the install-time checks changes (its self-test).
add_test(
  NAME tests/sandbox/verification-epoch-gate
  COMMAND ${CMAKE_COMMAND}
      -DWORK=${CMAKE_CURRENT_BINARY_DIR}/verification-epoch-self-test
      -DEXPECTED_EPOCH=${TOIT_VERIFICATION_EPOCH}
      -P ${TOIT_SDK_SOURCE_DIR}/verified/tools/verification-epoch-self-test.cmake
  )
set_tests_properties(tests/sandbox/verification-epoch-gate PROPERTIES TIMEOUT 60)

# Zero-Python EC618 ARM ELF32 / Thumb-2 to SMT2 correspondence checker self-test.
add_test(
  NAME tests/sandbox/ec618-elf-check-self-test
  COMMAND $<TARGET_FILE:toit.run> ${TOIT_SDK_SOURCE_DIR}/verified/tools/ec618_elf_check.toit --self-test ${TOIT_SDK_SOURCE_DIR}/verified/cxx/annotated/heap
  WORKING_DIRECTORY ${TOIT_SDK_SOURCE_DIR}
  )
set_tests_properties(tests/sandbox/ec618-elf-check-self-test PROPERTIES TIMEOUT 40)

# The drivers whose programs recurse deeper than a 4 kB page's stack holds
# (SANDBOX_DEPTH_PERCENT above).
if (NOT SANDBOX_DEPTH_PERCENT EQUAL 100)
  foreach(file
      "tests/sandbox/scheduler-starvation-test.toit"
      "tests/sandbox/rust-gc/sweep-test.toit")
    if (TEST ${file})
      set_property(TEST ${file} APPEND PROPERTY ENVIRONMENT "TOIT_TEST_DEPTH_PERCENT=${SANDBOX_DEPTH_PERCENT}")
    endif()
  endforeach()
endif()
