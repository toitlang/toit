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

# EXPERIMENTAL measurement builds only (Kconfig
# TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE; verified/gc/DEVICE-GEN.md stage
# 6): moves C++ functions of the VM library (the proved collector's glue)
# to IRAM by renaming their sections in the archive (.text.<name> to
# .iram1.toit_gc_glue.<name>, .literal.<name> with it), as the core's IRAM
# functions are moved (verified/vmverify/staticlib/localize-libm.cmake).
# No source attribute: the default build never runs this.
#
# cmake -DOBJCOPY=... -DOBJDUMP=... -DARCHIVE=libtoit_vm.a
#       -DFUNCTIONS=<comma-separated regular expressions for mangled names>
#       -P gc_glue_iram.cmake

execute_process(
  COMMAND "${OBJDUMP}" -h "${ARCHIVE}"
  OUTPUT_VARIABLE objdump_output
  ERROR_QUIET
  RESULT_VARIABLE objdump_result)
if (NOT objdump_result EQUAL 0)
  message(FATAL_ERROR "${OBJDUMP} -h ${ARCHIVE} failed")
endif()
string(REPLACE "\n" ";" objdump_lines "${objdump_output}")
string(REPLACE "," ";" functions "${FUNCTIONS}")
set(args)
set(renamed)
foreach (function IN LISTS functions)
  set(found FALSE)
  foreach (line IN LISTS objdump_lines)
    if (line MATCHES " (\\.(text|literal)\\.(${function})) ")
      set(section "${CMAKE_MATCH_1}")
      set(kind "${CMAKE_MATCH_2}")
      set(name "${CMAKE_MATCH_3}")
      list(FIND renamed "${section}" seen)
      if (seen GREATER -1)
        continue()
      endif()
      list(APPEND renamed "${section}")
      if (kind STREQUAL "text")
        list(APPEND args "--rename-section=${section}=.iram1.toit_gc_glue.${name}")
        set(found TRUE)
      else()
        list(APPEND args "--rename-section=${section}=.iram1.toit_gc_glue.${name}.literal")
      endif()
    endif()
  endforeach()
  if (NOT found)
    message(WARNING "GC glue IRAM: no section for ${function} in ${ARCHIVE}")
  endif()
endforeach()
if (args)
  execute_process(
    COMMAND "${OBJCOPY}" ${args} "${ARCHIVE}"
    RESULT_VARIABLE objcopy_result)
  if (NOT objcopy_result EQUAL 0)
    message(FATAL_ERROR "${OBJCOPY} failed on ${ARCHIVE}")
  endif()
endif()
