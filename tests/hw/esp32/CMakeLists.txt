# Copyright (C) 2024 Toitware ApS.
#
# This library is free software; you can redistribute it and/or
# modify it under the terms of the GNU Lesser General Public
# License as published by the Free Software Foundation; version
# 2.1 only.
#
# This library is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
# Lesser General Public License for more details.
#
# The license can be found in the file `LICENSE` in the top level
# directory of this repository.

file(GLOB SINGLE_TESTS RELATIVE ${CMAKE_CURRENT_SOURCE_DIR} "*-test.toit")
file(GLOB MULTI_TESTS RELATIVE ${CMAKE_CURRENT_SOURCE_DIR} "*-board1.toit")

# The tests for the ULP need a different firmware, and are only run for the
# 'esp32-ulp' variant.
set(ULP_SINGLE_TESTS ${SINGLE_TESTS})
set(ULP_MULTI_TESTS ${MULTI_TESTS})
list(FILTER ULP_SINGLE_TESTS INCLUDE REGEX "^ulp-")
list(FILTER ULP_MULTI_TESTS INCLUDE REGEX "^ulp-")
list(FILTER SINGLE_TESTS EXCLUDE REGEX "^ulp-")
list(FILTER MULTI_TESTS EXCLUDE REGEX "^ulp-")

set(TESTER ${CMAKE_CURRENT_SOURCE_DIR}/../esp-tester/tester.toit)

add_custom_target(
  check_esp32
  COMMAND ${CMAKE_CTEST_COMMAND} -j2 -C esp32 --output-on-failure
      -R "^rig-preflight-esp32$"
  COMMAND ${CMAKE_CTEST_COMMAND} -j2 -C esp32 --output-on-failure
      -FA "^rig-preflight-"
      -R "^rig-health-board1\\.toit-esp32$"
  COMMAND ${CMAKE_CTEST_COMMAND} -j2 -T test -C esp32 --output-on-failure
      -FA "^(rig-preflight-|setup-boards-)"
      -E "^(rig-preflight-|rig-health-|setup-board)"
  VERBATIM
  USES_TERMINAL
  )

add_custom_target(
  check_esp32s3
  COMMAND ${CMAKE_CTEST_COMMAND} -j2 -C esp32s3 --output-on-failure
      -R "^rig-preflight-esp32s3$"
  COMMAND ${CMAKE_CTEST_COMMAND} -j2 -C esp32s3 --output-on-failure
      -FA "^rig-preflight-"
      -R "^rig-health-board1\\.toit-esp32s3$"
  COMMAND ${CMAKE_CTEST_COMMAND} -j2 -T test -C esp32s3 --output-on-failure
      -FA "^(rig-preflight-|setup-boards-)"
      -E "^(rig-preflight-|rig-health-|setup-board)"
  VERBATIM
  USES_TERMINAL
)

# The 'esp32-ulp' variant uses the same boards as the 'esp32' variant, but
# flashes a different firmware. It must thus not run together with the other
# ESP32 tests, and isn't part of the 'hw' configuration.
add_custom_target(
  check_esp32_ulp
  COMMAND ${CMAKE_CTEST_COMMAND} -j2 -T test -C esp32-ulp --output-on-failure
  VERBATIM
  USES_TERMINAL
)

include(fail.cmake OPTIONAL)

set(VARIANTS
  esp32
  esp32s3
  esp32-ulp
  )

# Sets the variables that depend on the variant:
# - 'chip': the chip of the boards. Also used for the resource lock.
# - 'CHIP': the prefix of the environment variables for the boards.
# - 'ENVELOPE': the environment variable for the envelope.
# - 'configurations': the CTest configurations that run the tests.
# - 'single_tests' and 'multi_tests': the tests.
macro(configure_variant esp_variant)
  if ("${esp_variant}" STREQUAL "esp32-ulp")
    set(chip esp32)
    set(configurations esp32-ulp)
    set(single_tests ${ULP_SINGLE_TESTS})
    set(multi_tests ${ULP_MULTI_TESTS})
  else()
    set(chip ${esp_variant})
    set(configurations ${esp_variant} hw)
    set(single_tests ${SINGLE_TESTS})
    set(multi_tests ${MULTI_TESTS})
  endif()
  string(TOUPPER ${chip} CHIP)
  string(TOUPPER ${esp_variant}_ENVELOPE ENVELOPE)
  string(REPLACE "-" "_" ENVELOPE ${ENVELOPE})
endmacro()

foreach(esp_variant ${VARIANTS})
  configure_variant(${esp_variant})

  set(preflight_name "rig-preflight-${esp_variant}")
  add_test(
    NAME ${preflight_name}
    COMMAND "${TOIT_EXE_HW}" "${TESTER}"
        --toit-exe "${TOIT_EXE_HW}"
        preflight
        --chip "${chip}"
        --port-board1 "$ENV{${CHIP}_BOARD1_PORT}"
        --port-board2 "$ENV{${CHIP}_BOARD2_PORT}"
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    CONFIGURATIONS ${configurations}
    )
  set_tests_properties(${preflight_name} PROPERTIES
      TIMEOUT 10
      FIXTURES_SETUP "rig-preflight-${esp_variant}"
      RESOURCE_LOCK ${chip})

  # The control channel rides on the serial connection: all boards on the
  # rig are connected through USB-UART bridges, so the console UART works
  # in both directions. Switch to "network" only for boards whose console
  # isn't reachable for input (e.g. native USB-Serial-JTAG); this must
  # match 'use-serial-control' in mini-jag.toit.
  set(control_flag "--control" "serial")
  foreach(board board1 board2)
    string(TOUPPER ${board} BOARD)
    set(port "$ENV{${CHIP}_${BOARD}_PORT}")
    set(test_name "setup-${board}-${esp_variant}")
    add_test(
      NAME ${test_name}
      COMMAND "${TOIT_EXE_HW}" "${TESTER}" setup
          --verbose
          --toit-exe "${TOIT_EXE_HW}"
          --port "${port}"
          --envelope "$ENV{${ENVELOPE}}"
          ${control_flag}
          # Typically the SSID and password are the same for all variants, but
          # this makes it more consistent.
          --wifi-ssid "$ENV{${CHIP}_WIFI_SSID}"
          --wifi-password "$ENV{${CHIP}_WIFI_PASSWORD}"
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
      CONFIGURATIONS ${configurations}
      )

    # Flashing the ~1MB firmware envelope over serial is slow, and `ctest -j2`
    # runs two board setups at once, so the two flashes contend for the Pi's
    # USB-serial bandwidth. Under that contention a full setup (flash + boot +
    # wifi) can take well over 80s even though it is making steady progress, so
    # give it a generous margin.
    set_tests_properties("${test_name}" PROPERTIES TIMEOUT 150)
    set_tests_properties("${test_name}" PROPERTIES FIXTURES_SETUP "setup-boards-${esp_variant}")
    set_tests_properties("${test_name}" PROPERTIES FIXTURES_REQUIRED "rig-preflight-${esp_variant}")
  endforeach()
endforeach()

function(parse_args_from_file file_path result_var)
  # Ensure the provided file exists.
  if(NOT EXISTS "${file_path}")
    message(FATAL_ERROR "File not found: ${file_path}")
  endif()

  # Read the file content.
  file(READ "${file_path}" file_content)

  # Initialize the result list.
  set(result_list)

  # Use a regular expression to find a line that starts with "// ARG: ".
  string(REGEX MATCHALL "// ARG: [^\n]+" matched_lines "${file_content}")

  foreach(line IN LISTS matched_lines)
    # Extract the part after "// ARG: ".
    string(REGEX REPLACE "^// ARG: " "" args_string "${line}")

    # Split the string by spaces and append to the result list.
    string(REGEX MATCHALL "[^ \t]+" args_list "${args_string}")
    list(APPEND result_list ${args_list})
  endforeach()

  # If no matching line was found, set result_list to an empty string.
  if(NOT result_list)
    set(result_list "**NO_ARG**")
  endif()

  # Set the result variable.
  set(${result_var} ${result_list} PARENT_SCOPE)
endfunction()

function(parse_wireless_from_file file_path result_var)
  # Ensure the provided file exists.
  if(NOT EXISTS "${file_path}")
    message(FATAL_ERROR "File not found: ${file_path}")
  endif()

  # Read the file content.
  file(READ "${file_path}" file_content)

  # Use a regular expression to find a line that starts with "// WIRELESS".
  string(REGEX MATCHALL "\n// WIRELESS" matched_lines "${file_content}")

  # If we have a match, return it.
  if(matched_lines)
    set(${result_var} "WIRELESS" PARENT_SCOPE)
  endif()
endfunction()

foreach(esp_variant ${VARIANTS})
  configure_variant(${esp_variant})

  # The control channel rides on the serial connection: all boards on the
  # rig are connected through USB-UART bridges, so the console UART works
  # in both directions. Switch to "network" only for boards whose console
  # isn't reachable for input (e.g. native USB-Serial-JTAG); this must
  # match 'use-serial-control' in mini-jag.toit.
  set(control_flag "--control" "serial")
  foreach(file ${single_tests})
    set(flaky FALSE)
    set(toit_file ${CMAKE_CURRENT_SOURCE_DIR}/${file})
    parse_args_from_file(${toit_file} args)
    unset(wireless)
    parse_wireless_from_file(${toit_file} wireless)
    if (NOT "${wireless}" STREQUAL "")
      # We consider all wireless tests to be flaky.
      set(flaky TRUE)
    endif()

    foreach(arg ${args})
      set(test_name ${file}-${esp_variant})
      if (NOT ${arg} STREQUAL "**NO_ARG**")
        set(test_name "${test_name}-${arg}")
      endif()

      if ("${test_name}" IN_LIST TOIT_SKIP_TESTS)
        continue()
      endif()

      set(failing FALSE)
      if ("${test_name}" IN_LIST TOIT_FAILING_TESTS)
        set(test_name "${test_name}-failing")
        set(failing TRUE)
      endif()

      unset(flaky_flag)
      if (flaky)
        # Call flaky.sh of this directory.
        set(flaky_flag "--flaky")
      endif()

      add_test(
        NAME ${test_name}
        COMMAND ${TOIT_EXE_HW} "${TESTER}" run ${toit_file}
            ${flaky_flag}
            ${control_flag}
            --arg "${arg}"
            --verbose
            --toit-exe "${TOIT_EXE_HW}"
            --port-board1 "$ENV{${CHIP}_BOARD1_PORT}"
            --port-board2 "$ENV{${CHIP}_BOARD2_PORT}"
        WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
        CONFIGURATIONS ${configurations}
        )

      set (timeout 120)
      if (${flaky})
        # A normal flaky attempt may take 130s. Leave room for all three
        # attempts plus setup and cleanup.
        set(timeout 420)
      endif()
      set_tests_properties(${test_name} PROPERTIES TIMEOUT ${timeout})
      set_tests_properties(${test_name} PROPERTIES FIXTURES_REQUIRED "setup-boards-${esp_variant}")
      if (wireless)
        set_tests_properties("${test_name}" PROPERTIES RESOURCE_LOCK "${chip};${wireless}")
      else()
        set_tests_properties("${test_name}" PROPERTIES RESOURCE_LOCK ${chip})
      endif()

      if (${failing})
        set_tests_properties(${test_name} PROPERTIES WILL_FAIL TRUE)
      endif()
    endforeach()
  endforeach()

  foreach(file ${multi_tests})
    set(flaky FALSE)
    set(toit_file ${CMAKE_CURRENT_SOURCE_DIR}/${file})
    parse_args_from_file(${toit_file} args)
    unset(wireless)
    parse_wireless_from_file(${toit_file} wireless)
    if (NOT "${wireless}" STREQUAL "")
      # We consider all wireless tests to be flaky.
      set(flaky TRUE)
    endif()

    foreach(arg ${args})
      set(test_name ${file}-${esp_variant})
      if (NOT ${arg} STREQUAL "**NO_ARG**")
        set(test_name "${test_name}-${arg}")
      endif()

      if ("${test_name}" IN_LIST TOIT_SKIP_TESTS)
        continue()
      endif()

      set(failing FALSE)
      if ("${test_name}" IN_LIST TOIT_FAILING_TESTS)
        set(test_name "${test_name}-failing")
        set(failing TRUE)
      endif()

      string(REPLACE "board1" "board2" toit_file_board2 ${toit_file})

      unset(flaky_flag)
      if (flaky)
        set(flaky_flag "--flaky")
      endif()

      add_test(
        NAME "${test_name}"
        COMMAND ${TOIT_EXE_HW} "${TESTER}" run ${toit_file} ${toit_file_board2}
            ${flaky_flag}
            ${control_flag}
            --verbose
            --arg "${arg}"
            --toit-exe "${TOIT_EXE_HW}"
            --port-board1 "$ENV{${CHIP}_BOARD1_PORT}"
            --port-board2 "$ENV{${CHIP}_BOARD2_PORT}"
        WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
        CONFIGURATIONS ${configurations}
        )

      set (timeout 120)
      if (${flaky})
        # A normal flaky attempt may take 130s. Leave room for all three
        # attempts plus setup and cleanup.
        set(timeout 420)
      endif()
      set_tests_properties("${test_name}" PROPERTIES TIMEOUT ${timeout})
      set_tests_properties("${test_name}" PROPERTIES FIXTURES_REQUIRED "setup-boards-${esp_variant}")
      if (wireless)
        set_tests_properties("${test_name}" PROPERTIES RESOURCE_LOCK "${chip};${wireless}")
      else()
        set_tests_properties("${test_name}" PROPERTIES RESOURCE_LOCK ${chip})
      endif()

      if (${failing})
        set_tests_properties("${test_name}" PROPERTIES WILL_FAIL TRUE)
      endif()
    endforeach()
  endforeach()
endforeach()
