# Copyright (C) 2026 Toit contributors.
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

file(GLOB FIRMWARE_IMAGES_TESTS RELATIVE "${TOIT_SDK_SOURCE_DIR}" "*-test.toit")

foreach(file ${FIRMWARE_IMAGES_TESTS})
  add_test(
    NAME ${file}
    COMMAND $<TARGET_FILE:toit.run> "${TOIT_SDK_SOURCE_DIR}/${file}"
        "${CMAKE_CURRENT_SOURCE_DIR}/input" $<TARGET_FILE:toit.compile> $<TARGET_FILE:toit.run>
  )
  set_tests_properties(${file} PROPERTIES TIMEOUT 40)
endforeach()
