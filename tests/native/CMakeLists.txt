# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the tests/LICENSE file.

# Compiles some of the tests to native code and runs them. Native code relies
# on tail calls for everything, so we need a compiler that guarantees them.
find_program(TOIT_NATIVE_CXX clang++)
# These configurations are for testing other things.
if (DEFINED ENV{TOIT_CHECK_PROPAGATED_TYPES} OR DEFINED ENV{TOIT_OPTIMIZATION_OVERRIDE} OR
    DEFINED ENV{TOIT_ASSERT_OVERRIDE})
  return()
endif()
# Don't let our CI pass because it silently skipped everything.
if (NOT TOIT_NATIVE_SUPPORTED OR NOT TARGET toit_native_main)
  if ("$ENV{GITHUB_REPOSITORY}" STREQUAL "toitlang/toit" AND NOT WIN32 AND NOT ${TOIT_IS_CROSS} AND
      "${CMAKE_BUILD_TYPE}" STREQUAL "Release" AND CMAKE_SIZEOF_VOID_P EQUAL 8)
    message(FATAL_ERROR "Native code should be supported in this build")
  endif()
  return()
endif()
if (NOT TOIT_NATIVE_CXX)
  if ("$ENV{GITHUB_REPOSITORY}" STREQUAL "toitlang/toit")
    message(FATAL_ERROR "Testing native code needs clang++")
  endif()
  return()
endif()

set(NATIVE_TESTS
  dispatch-fallback-test
  float-temporary-test
  hash-do-mutation-test
  rpc-reply-oom-tasks-test
  typed-arithmetic-test
  typed-check-test
  typed-operator-test
  catch-test
  defer-test
  esp32-ulp-test
  exception-test
  exception-trace-size-test
  lambda-captured-count-test
  lambda-test
  list-test
  map-test
  missing-method-test
  monitor-test
  non-local-branch-regression-test
  non-local-branch-types-test
  smi-min-divide-test
  stack-shrink-block-test
  string-test
  task-test
  thread-test
  try-finally-test
)

# These are also compiled without debug information.
set(NATIVE_STRIPPED_TESTS
  exception-test
  task-test
)

set(NATIVE_DIR "${CMAKE_BINARY_DIR}/native_test")

function(add_native_test name source)
  set(executable "${NATIVE_DIR}/${name}")
  # The tests only use the SDK, so they don't need the packages of the other tests.
  add_custom_command(
    OUTPUT "${executable}"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${NATIVE_DIR}"
    COMMAND "${CMAKE_COMMAND}" -E env "TOIT_CXX=${TOIT_NATIVE_CXX}"
        $<TARGET_FILE:toit.compile> --project-root "${CMAKE_CURRENT_SOURCE_DIR}" ${ARGN} -o "${executable}" "${source}"
    DEPENDS toit.compile "${TOIT_NATIVE_SDK_TIMESTAMP}" "${source}"
  )
  add_custom_target("native-${name}" DEPENDS "${executable}")
  add_dependencies("native-${name}" build_native_sdk)
  add_dependencies(build_test_assets "native-${name}")
  add_test(
    NAME "tests/native/${name}"
    COMMAND "${executable}" foo bar gee
    WORKING_DIRECTORY "${TOIT_SDK_SOURCE_DIR}"
    CONFIGURATIONS slow
  )
endfunction()

foreach(test ${NATIVE_TESTS})
  add_native_test("${test}" "${CMAKE_CURRENT_SOURCE_DIR}/../${test}.toit" --native)
endforeach()

# System programs with applications compiled into them, as native executables.
foreach(test combined-test lifecycle-test)
  add_test(
    NAME "tests/native/${test}"
    COMMAND "${CMAKE_COMMAND}" -E env "TOIT_CXX=${TOIT_NATIVE_CXX}"
        "TOIT_PACKAGE_CACHE_PATHS=${TOIT_SDK_SOURCE_DIR}/system/extensions/host/.packages-bootstrap"
        $<TARGET_FILE:toit.run> "${TOIT_SDK_SOURCE_DIR}/tests/combined/${test}.toit"
        "${TOIT_SDK_SOURCE_DIR}/tests/combined/input" $<TARGET_FILE:toit.compile> $<TARGET_FILE:toit.run>
        "${TOIT_SDK_SOURCE_DIR}/system/extensions/host/toit.run-combined.toit" "${TOIT_SDK_SOURCE_DIR}" --native
    CONFIGURATIONS slow
  )
  set_tests_properties("tests/native/${test}" PROPERTIES TIMEOUT 300)
endforeach()

# Tests that only make sense for native code.
foreach(test empty-loop-test missing-primitive-test unsupported-launch-test)
  add_native_test("${test}" "${CMAKE_CURRENT_SOURCE_DIR}/${test}.toit" --native)
endforeach()

foreach(test ${NATIVE_STRIPPED_TESTS})
  add_native_test("${test}-stripped" "${CMAKE_CURRENT_SOURCE_DIR}/../${test}.toit" --native --strip)
endforeach()

# Blocks are nested in the generated code, but C++ compilers have a limit.
set(BRANCHES_SOURCE "${NATIVE_DIR}/many-branches-test.toit")
set(BRANCHES "find x/int -> int:\n")
foreach(i RANGE 1 1500)
  string(APPEND BRANCHES "  if x == ${i}: return ${i} + 1\n")
endforeach()
string(APPEND BRANCHES "  return -1\n\nmain args:\n")
string(APPEND BRANCHES "  if (find 1500 + args.size) != -1: throw \"wrong result\"\n")
string(APPEND BRANCHES "  if (find 1497 + args.size) != 1501: throw \"wrong result\"\n")
file(CONFIGURE OUTPUT "${BRANCHES_SOURCE}" CONTENT "${BRANCHES}" @ONLY)
add_native_test(many-branches-test "${BRANCHES_SOURCE}" --native)

# The profiler tests get the program from the command line.
add_native_test(profiler-input "${CMAKE_CURRENT_SOURCE_DIR}/../profiler/basic-input.toit" --native)
add_test(
  NAME "tests/native/profiler-test"
  COMMAND "$<TARGET_FILE:toit.run>" "${CMAKE_CURRENT_SOURCE_DIR}/../profiler/basic-test.toit"
      "${NATIVE_DIR}/profiler-input" "unused"
  CONFIGURATIONS slow
)

add_test(
  NAME "tests/native/build-failure-test"
  COMMAND "${CMAKE_COMMAND}"
      "-DTOIT_COMPILE=$<TARGET_FILE:toit.compile>"
      "-DCXX=${TOIT_NATIVE_CXX}"
      "-DSOURCE=${CMAKE_CURRENT_SOURCE_DIR}/source-input.toit"
      "-DWORK_DIR=${NATIVE_DIR}/build-failure"
      -P "${CMAKE_CURRENT_SOURCE_DIR}/build-failure-test.cmake"
  CONFIGURATIONS slow
)

add_test(
  NAME "tests/native/source-test"
  COMMAND "${CMAKE_COMMAND}"
      "-DTOIT_COMPILE=$<TARGET_FILE:toit.compile>"
      "-DCXX=${TOIT_NATIVE_CXX}"
      "-DSOURCE=${CMAKE_CURRENT_SOURCE_DIR}/source-input.toit"
      "-DNATIVE_SDK=${CMAKE_BINARY_DIR}/sdk/lib/toit/native"
      "-DWORK_DIR=${NATIVE_DIR}"
      -P "${CMAKE_CURRENT_SOURCE_DIR}/source-test.cmake"
  CONFIGURATIONS slow
)

# Runs the firmware of the host envelope in all the ways it can be extracted.
if (CMAKE_SIZEOF_VOID_P EQUAL 4)
  set(ENVELOPE_TARGET host32)
else()
  set(ENVELOPE_TARGET host)
endif()
add_test(
  NAME "tests/native/firmware-test"
  COMMAND "${CMAKE_COMMAND}" -E env
      "TOIT=$<TARGET_FILE:toit>"
      "TOIT_CXX=${TOIT_NATIVE_CXX}"
      "ENVELOPE=${CMAKE_BINARY_DIR}/firmware.envelope"
      "NATIVE_DIR=${CMAKE_BINARY_DIR}/sdk/lib/toit/native"
      bash "${TOIT_SDK_SOURCE_DIR}/tests/cross/run-envelope-tests.sh" ${ENVELOPE_TARGET}
  CONFIGURATIONS slow
)
set_tests_properties("tests/native/firmware-test" PROPERTIES TIMEOUT 1200)
