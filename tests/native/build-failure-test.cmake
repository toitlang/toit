# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the tests/LICENSE file.

# Checks what happens when an executable can't be built.

file(REMOVE_RECURSE "${WORK_DIR}")
file(MAKE_DIRECTORY "${WORK_DIR}/tmp" "${WORK_DIR}/folder")
set(ENV{TMPDIR} "${WORK_DIR}/tmp")

function(compile cxx output)
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -E env "TOIT_CXX=${cxx}"
        "${TOIT_COMPILE}" --project-root "${CMAKE_CURRENT_LIST_DIR}" --native -o "${output}" "${SOURCE}"
    RESULT_VARIABLE result
    OUTPUT_VARIABLE messages
    ERROR_VARIABLE messages
  )
  set(result "${result}" PARENT_SCOPE)
  set(messages "${messages}" PARENT_SCOPE)
endfunction()

function(expect_failure cxx output expected)
  compile("${cxx}" "${output}")
  if ("${result}" STREQUAL "0")
    message(FATAL_ERROR "Compiling with '${cxx}' to '${output}' didn't fail")
  endif()
  string(FIND "${messages}" "${expected}" position)
  if ("${position}" EQUAL -1)
    message(FATAL_ERROR "Expected '${expected}' but got '${messages}'")
  endif()
endfunction()

# Failures leave an existing file alone.
set(OUTPUT "${WORK_DIR}/output")
file(WRITE "${OUTPUT}" "old")
expect_failure("${WORK_DIR}/missing" "${OUTPUT}" "Unable to run '${WORK_DIR}/missing'")
expect_failure("false" "${OUTPUT}" "Unable to build native code")
file(READ "${OUTPUT}" content)
if (NOT "${content}" STREQUAL "old")
  message(FATAL_ERROR "The old output is gone")
endif()

expect_failure("${CXX}" "${WORK_DIR}/no/output" "Unable to write '${WORK_DIR}/no/output'")
expect_failure("${CXX}" "${WORK_DIR}/folder" "Unable to write '${WORK_DIR}/folder'")

compile("${CXX}" "${OUTPUT}")
if (NOT "${result}" STREQUAL "0")
  message(FATAL_ERROR "Compiling failed: ${messages}")
endif()
execute_process(COMMAND "${OUTPUT}" OUTPUT_VARIABLE content COMMAND_ERROR_IS_FATAL ANY)
if (NOT "${content}" STREQUAL "hello from native code\n")
  message(FATAL_ERROR "Unexpected output: ${content}")
endif()

# There are no temporary files left.
file(GLOB files RELATIVE "${WORK_DIR}" "${WORK_DIR}/*" "${WORK_DIR}/tmp/*")
list(SORT files)
if (NOT "${files}" STREQUAL "folder;output;tmp")
  message(FATAL_ERROR "Unexpected files: ${files}")
endif()
