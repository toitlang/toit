# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by an MIT-style license that can be
# found in the lib/LICENSE file.

# Runs PROGRAM with 'toit.run --untrusted', either from source or compiled
# to a snapshot first (MODE), and checks the exit code and the output.
# If UNEXPECTED_OUTPUT is not empty, the output must not match it.
# RUN_FLAGS (optional): -X flags given to toit.run before --untrusted.
# OPT (optional): the optimization level (-O0, -O1, -O2) the program is
# compiled at, in either mode; empty for the default (-O1).
# PROGRAM_ARGS (optional): the program's arguments.

if(MODE STREQUAL "snapshot")
  file(MAKE_DIRECTORY "${TMP}")
  set(SNAPSHOT "${TMP}/program.snapshot")
  # COMPILE_FLAGS: '--untrusted' compiles for an untrusted container (format
  # 2 without the trusted-only opcodes); empty for the format-1 variants.
  execute_process(
    COMMAND "${TOIT_RUN}" ${COMPILE_FLAGS} ${OPT} -w "${SNAPSHOT}" "${PROGRAM}"
    RESULT_VARIABLE result
    )
  if(NOT result EQUAL 0)
    message(FATAL_ERROR "Compiling ${PROGRAM} failed: ${result}")
  endif()
  set(TARGET "${SNAPSHOT}")
  set(RUN_OPT "")
else()
  set(TARGET "${PROGRAM}")
  set(RUN_OPT ${OPT})
endif()

execute_process(
  COMMAND "${TOIT_RUN}" ${RUN_FLAGS} --untrusted ${RUN_OPT} "${TARGET}" ${PROGRAM_ARGS}
  RESULT_VARIABLE result
  OUTPUT_VARIABLE stdout
  ERROR_VARIABLE stderr
  )

set(output "${stdout}${stderr}")
message("${output}")

if(NOT result EQUAL EXPECTED_EXIT)
  message(FATAL_ERROR "Expected exit code ${EXPECTED_EXIT}, got ${result}")
endif()

if(NOT output MATCHES "${EXPECTED_OUTPUT}")
  message(FATAL_ERROR "Output doesn't match '${EXPECTED_OUTPUT}'")
endif()

if(NOT "${UNEXPECTED_OUTPUT}" STREQUAL "" AND output MATCHES "${UNEXPECTED_OUTPUT}")
  message(FATAL_ERROR "Output matches '${UNEXPECTED_OUTPUT}'")
endif()
