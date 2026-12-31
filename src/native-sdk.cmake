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

# Adds what the compiler needs for building native executables to the SDK: the
# libraries and a file with the flags. The generated code needs no other files.
# This must be included after all the libraries have been defined.

set(TOIT_NATIVE_DIR "${CMAKE_BINARY_DIR}/sdk/lib/toit/native")
set(TOIT_NATIVE_ARCHIVES)
set(TOIT_NATIVE_LINK_FLAGS)

# Goes through the link libraries and finds the static libraries they
# depend on. Everything that isn't a target is a flag for the linker.
function(toit_native_collect item)
  string(REGEX REPLACE "^\\$<LINK_ONLY:(.*)>$" "\\1" item "${item}")
  # Native executables have no bytecodes to interpret and nothing to compile.
  if ("${item}" MATCHES "^(toit_interpreter|toit_compiler)$")
    return()
  endif()
  if (NOT TARGET "${item}")
    if (NOT "${item}" MATCHES "^(-|/)")
      set(item "-l${item}")
    endif()
    list(APPEND TOIT_NATIVE_LINK_FLAGS "${item}")
    set(TOIT_NATIVE_LINK_FLAGS "${TOIT_NATIVE_LINK_FLAGS}" PARENT_SCOPE)
    return()
  endif()
  if ("${item}" IN_LIST TOIT_NATIVE_ARCHIVES)
    return()
  endif()
  get_target_property(type "${item}" TYPE)
  if ("${type}" STREQUAL "STATIC_LIBRARY")
    list(APPEND TOIT_NATIVE_ARCHIVES "${item}")
    list(APPEND TOIT_NATIVE_LINK_FLAGS "@SDK@/lib/$<TARGET_FILE_NAME:${item}>")
    get_target_property(dependencies "${item}" LINK_LIBRARIES)
  else()
    get_target_property(dependencies "${item}" INTERFACE_LINK_LIBRARIES)
  endif()
  if (dependencies)
    foreach(dependency ${dependencies})
      toit_native_collect("${dependency}")
    endforeach()
  endif()
  set(TOIT_NATIVE_ARCHIVES "${TOIT_NATIVE_ARCHIVES}" PARENT_SCOPE)
  set(TOIT_NATIVE_LINK_FLAGS "${TOIT_NATIVE_LINK_FLAGS}" PARENT_SCOPE)
endfunction()

toit_native_collect(toit_native_entry)

# The generated code references what it needs, so the
# linker can leave the rest out. That includes system libraries.
list(REMOVE_ITEM TOIT_NATIVE_LINK_FLAGS "-Wl,-all_load" "-Wl,--whole-archive" "-Wl,--no-whole-archive")
if (APPLE)
  # Clang ignores the flag on macOS, where the C++ library is always dynamic.
  list(REMOVE_ITEM TOIT_NATIVE_LINK_FLAGS "-static-libstdc++")
  list(APPEND TOIT_NATIVE_LINK_FLAGS "-Wl,-dead_strip_dylibs")
else()
  list(PREPEND TOIT_NATIVE_LINK_FLAGS "-Wl,--as-needed")
endif()
if (TOIT_IS_CROSS)
  # All the programs of cross builds are linked statically,
  # so they run with any version of the system libraries.
  list(PREPEND TOIT_NATIVE_LINK_FLAGS "-static")
endif()

# Static libraries depend on each other, which the
# linker only handles if it sees them in the right order.
if (NOT APPLE)
  foreach(archive ${TOIT_NATIVE_ARCHIVES})
    list(APPEND TOIT_NATIVE_LINK_FLAGS "@SDK@/lib/$<TARGET_FILE_NAME:${archive}>")
  endforeach()
endif()

list(REMOVE_DUPLICATES TOIT_NATIVE_ARCHIVES)

# This must be the last library on the link line.
list(APPEND TOIT_NATIVE_ARCHIVES toit_native_stubs)
list(APPEND TOIT_NATIVE_LINK_FLAGS "@SDK@/lib/$<TARGET_FILE_NAME:toit_native_stubs>")
if (APPLE)
  # There are so many functions that the symbols would dominate the size.
  # Native code has its own unwinding on the Toit stack. The compiler
  # flags for this don't remove the tables on arm64, so the linker has to.
  list(APPEND TOIT_NATIVE_LINK_FLAGS "-Wl,-x" "-Wl,-S" "-Wl,-no_compact_unwind")
else()
  list(APPEND TOIT_NATIVE_LINK_FLAGS "-Wl,--gc-sections" "-s")
endif()

set(TOIT_NATIVE_COMPILE_FLAGS
  "-std=gnu++11" "-w" "-Wno-unused-command-line-argument" "-fno-exceptions" "-fno-rtti"
  "-ffunction-sections" "-fdata-sections"
  "-fno-unwind-tables" "-fno-asynchronous-unwind-tables"
)
if ("${CMAKE_CXX_FLAGS}" MATCHES "(^| )-m32( |$)")
  # The compiler of the host builds for 64-bit x86 unless it is told otherwise.
  list(APPEND TOIT_NATIVE_COMPILE_FLAGS "-m32")
endif()

# The system program is native code too. It goes through the same steps as
# the programs in the executables, so it is only compiled once if we can.
# Cross builds can't run their compiler, and their native runtime is only for
# the firmware of their envelopes, which has a system program of its own.
if (NOT TOIT_IS_CROSS)
set(TOIT_NATIVE_SYSTEM_SOURCE "${TOIT_SDK_SOURCE_DIR}/system/extensions/host/toit.run.toit")
set(TOIT_NATIVE_SYSTEM_OBJECT "${TOIT_NATIVE_DIR}/system.o")

# Use the compiler we build with if it is Clang.
if ("${CMAKE_CXX_COMPILER_ID}" MATCHES "Clang")
  set(TOIT_NATIVE_SDK_CXX "${CMAKE_CXX_COMPILER}")
else()
  find_program(TOIT_NATIVE_SDK_CXX clang++)
endif()
if (TOIT_NATIVE_SDK_CXX)
  # The file has an #error for versions that are too old. The flags
  # matter because the compiler may not have the headers for 32-bit x86.
  execute_process(
    COMMAND "${TOIT_NATIVE_SDK_CXX}" ${TOIT_NATIVE_COMPILE_FLAGS} -fsyntax-only -x c++ "${CMAKE_CURRENT_LIST_DIR}/native_abi.h"
    RESULT_VARIABLE TOIT_NATIVE_SDK_CXX_RESULT
    ERROR_QUIET
  )
  if (NOT "${TOIT_NATIVE_SDK_CXX_RESULT}" STREQUAL "0")
    # Without a value, 'set' would bring back what 'find_program' has cached.
    set(TOIT_NATIVE_SDK_CXX "")
  endif()
endif()
if (TOIT_NATIVE_SDK_CXX)
  set(TOIT_NATIVE_SYSTEM_CC "${CMAKE_BINARY_DIR}/native/system.cc")
else()
  message(WARNING "No clang++ that can compile native code. The system program is compiled again for each native executable, which is slow.")
  set(TOIT_NATIVE_SYSTEM_CC "${TOIT_NATIVE_DIR}/system.cc")
endif()

set(TOIT_NATIVE_SYSTEM_DEP "${CMAKE_BINARY_DIR}/native/system.dep")
add_custom_command(
  OUTPUT "${TOIT_NATIVE_SYSTEM_CC}"
  DEPFILE "${TOIT_NATIVE_SYSTEM_DEP}"
  DEPENDS "$<TARGET_FILE:toit.compile>" "${TOIT_NATIVE_SYSTEM_SOURCE}"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "${TOIT_NATIVE_DIR}" "${CMAKE_BINARY_DIR}/native"
  COMMAND "${CMAKE_COMMAND}" -E env
      "TOIT_PACKAGE_CACHE_PATHS=${TOIT_SDK_SOURCE_DIR}/system/extensions/host/.packages-bootstrap"
      $<TARGET_FILE:toit.compile>
          --dependency-file "${TOIT_NATIVE_SYSTEM_DEP}" --dependency-format ninja
          --native-boot -o "${TOIT_NATIVE_SYSTEM_CC}" "${TOIT_NATIVE_SYSTEM_SOURCE}"
  VERBATIM
)
if (TOIT_NATIVE_SDK_CXX)
  set(TOIT_NATIVE_ARCH_FLAGS)
  if (APPLE)
    foreach(arch ${CMAKE_OSX_ARCHITECTURES})
      list(APPEND TOIT_NATIVE_ARCH_FLAGS "-arch" "${arch}")
    endforeach()
  endif()
  add_custom_command(
    OUTPUT "${TOIT_NATIVE_SYSTEM_OBJECT}"
    DEPENDS "${TOIT_NATIVE_SYSTEM_CC}"
    COMMAND "${TOIT_NATIVE_SDK_CXX}" ${TOIT_NATIVE_COMPILE_FLAGS} ${TOIT_NATIVE_ARCH_FLAGS} -O2
        -c "${TOIT_NATIVE_SYSTEM_CC}" -o "${TOIT_NATIVE_SYSTEM_OBJECT}"
    VERBATIM
  )
  list(PREPEND TOIT_NATIVE_LINK_FLAGS "@SDK@/system.o")
  set(TOIT_NATIVE_SYSTEM_OUTPUT "${TOIT_NATIVE_SYSTEM_OBJECT}")
else()
  list(PREPEND TOIT_NATIVE_LINK_FLAGS "@SDK@/system.cc")
  set(TOIT_NATIVE_SYSTEM_OUTPUT "${TOIT_NATIVE_SYSTEM_CC}")
endif()
endif()  # NOT TOIT_IS_CROSS

# The generated code must use the floating-point ABI and the instructions of
# the runtime it is linked with.
if (DEFINED ARM_CPU_FLAGS)
  separate_arguments(TOIT_NATIVE_ARM_CPU_FLAGS UNIX_COMMAND "${ARM_CPU_FLAGS}")
  list(APPEND TOIT_NATIVE_COMPILE_FLAGS ${TOIT_NATIVE_ARM_CPU_FLAGS})
endif()
string(REPLACE ";" " " TOIT_NATIVE_COMPILE_LINE "${TOIT_NATIVE_COMPILE_FLAGS}")
string(REPLACE ";" " " TOIT_NATIVE_LINK_LINE "${TOIT_NATIVE_LINK_FLAGS}")
file(GENERATE
  OUTPUT "${TOIT_NATIVE_DIR}/native.flags"
  CONTENT "${TOIT_NATIVE_COMPILE_LINE}\n${TOIT_NATIVE_LINK_LINE}\n"
)

# The firmware of host envelopes is linked with the bytecode loop instead of
# the stub that native executables have, so it can also run containers that
# aren't native code.
list(APPEND TOIT_NATIVE_ARCHIVES toit_native_bytecodes toit_native_run_image)
set(TOIT_NATIVE_ARCHIVE_FILES)
set(TOIT_NATIVE_COPY_ARCHIVES)
foreach(archive ${TOIT_NATIVE_ARCHIVES})
  list(APPEND TOIT_NATIVE_ARCHIVE_FILES "$<TARGET_FILE:${archive}>")
  if (TOIT_HAS_FAT_LTO_OBJECTS)
    # Leave out what is only for link-time optimization. It's big, and only
    # the compiler that wrote it can read it.
    list(APPEND TOIT_NATIVE_COPY_ARCHIVES
      COMMAND "${CMAKE_OBJCOPY}" --wildcard "--remove-section=.gnu.lto_*" "--remove-section=.gnu.debuglto_*"
          "--remove-section=.llvm.lto" "--strip-symbol=__gnu_lto_v1"
          "$<TARGET_FILE:${archive}>" "${TOIT_NATIVE_DIR}/lib/$<TARGET_FILE_NAME:${archive}>")
  else()
    list(APPEND TOIT_NATIVE_COPY_ARCHIVES
      COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:${archive}>" "${TOIT_NATIVE_DIR}/lib")
  endif()
endforeach()

# What is built with the native SDK can depend on this file. It is newer than
# everything in there.
set(TOIT_NATIVE_SDK_TIMESTAMP "${CMAKE_BINARY_DIR}/native/sdk-timestamp" CACHE INTERNAL "")
add_custom_command(
  OUTPUT "${TOIT_NATIVE_SDK_TIMESTAMP}"
  DEPENDS ${TOIT_NATIVE_ARCHIVES} ${TOIT_NATIVE_ARCHIVE_FILES} ${TOIT_NATIVE_SYSTEM_OUTPUT} "${TOIT_NATIVE_DIR}/native.flags"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "${TOIT_NATIVE_DIR}/lib" "${CMAKE_BINARY_DIR}/native"
  ${TOIT_NATIVE_COPY_ARCHIVES}
  COMMAND "${CMAKE_COMMAND}" -E touch "${TOIT_NATIVE_SDK_TIMESTAMP}"
  VERBATIM
)
# The default build keeps the native SDK up to date, so native code is never
# linked with an old runtime.
add_custom_target(build_native_sdk ALL DEPENDS "${TOIT_NATIVE_SDK_TIMESTAMP}")
add_dependencies(build_native_sdk build_boot_snapshot)
add_dependencies(build_vessels build_native_sdk)

install(DIRECTORY "${TOIT_NATIVE_DIR}/" DESTINATION lib/toit/native)
