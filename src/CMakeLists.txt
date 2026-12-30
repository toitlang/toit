# Copyright (C) 2022 Toitware ApS.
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

# The compiler copies the interface for native code into the code it generates.
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/native_abi.h")
file(READ "${CMAKE_CURRENT_SOURCE_DIR}/native_abi.h" TOIT_NATIVE_ABI_SOURCE)
string(MD5 TOIT_NATIVE_ABI_HASH "${TOIT_NATIVE_ABI_SOURCE}")
string(SUBSTRING "${TOIT_NATIVE_ABI_HASH}" 0 8 TOIT_NATIVE_ABI_HASH)
configure_file(native_abi_source.h.in "${PROJECT_BINARY_DIR}/generated/native_abi_source.h" @ONLY)
include_directories("${PROJECT_BINARY_DIR}/generated")

# Must be before the add_subdirectory(compiler) below, as that one
# uses the UTF_8_MANIFEST_LIB variable.
if ("${CMAKE_SYSTEM_NAME}" MATCHES "Windows" OR "${CMAKE_SYSTEM_NAME}" MATCHES "MSYS")
  add_library(utf8_manifest OBJECT
    manifest.rc
    manifest.xml
  )
  enable_language(RC)
  set(UTF_8_MANIFEST_LIB utf8_manifest)
endif()

if (NOT ${TOIT_IS_EMBEDDED})
  add_custom_target(build_tools)
  add_subdirectory(compiler)
endif()

# Use D flags to switch tools to deterministic mode (no timestamps etc.)
# This is part of getting a reproducible build.  This flag is not available
# in the 'ar' used on macOS.
if (NOT ("${CMAKE_SYSTEM_NAME}" MATCHES "Darwin"))
  set(CMAKE_C_ARCHIVE_CREATE "<CMAKE_AR> qcD <TARGET> <LINK_FLAGS> <OBJECTS>")
  set(CMAKE_CXX_ARCHIVE_CREATE "<CMAKE_AR> qcD <TARGET> <LINK_FLAGS> <OBJECTS>")
  set(CMAKE_C_ARCHIVE_APPEND "<CMAKE_AR> qD <TARGET> <LINK_FLAGS> <OBJECTS>")
  set(CMAKE_CXX_ARCHIVE_APPEND "<CMAKE_AR> qD <TARGET> <LINK_FLAGS> <OBJECTS>")
  set(CMAKE_C_ARCHIVE_FINISH "<CMAKE_RANLIB> -D <TARGET>")
  set(CMAKE_CXX_ARCHIVE_FINISH "<CMAKE_RANLIB> -D <TARGET>")
endif()

file(GLOB toit_core_SRC
  "*.h"
  "*.c"
  "*.cc"
  )

# The EC618 writable-.data relocation table depends on the linked slot ELF, so
# it cannot be a source-tree input. Start a clean build with an empty table;
# the top-level EC618 build links provisionally, generates the real
# table here, rebuilds this archive, and then links/checks the fixed point.
if (DEFINED EC618_GCC_PATH)
  set(TOIT_DATA_RELOC_SOURCE "${PROJECT_BINARY_DIR}/generated/toit_data_reloc.c")
  if (NOT EXISTS "${TOIT_DATA_RELOC_SOURCE}")
    file(MAKE_DIRECTORY "${PROJECT_BINARY_DIR}/generated")
    file(WRITE "${TOIT_DATA_RELOC_SOURCE}"
      "#include <stdint.h>\n"
      "const uint32_t toit_data_reloc_count = 0;\n"
      "const uint32_t toit_data_reloc[1] = {0};\n")
  endif()
  list(APPEND toit_core_SRC "${TOIT_DATA_RELOC_SOURCE}")
endif()

# Sources that are only needed to run a program.
file(GLOB run_SRC
  "run.cc"
)

# Exclude files with a main(), and files that are not used in the compiler.
list(FILTER toit_core_SRC EXCLUDE REGEX "/(toit|toit_run|toit_run_image|vessel|native_main|vm|objects_runtime).cc$")
list(REMOVE_ITEM toit_core_SRC ${run_SRC})

# Executables with native code have the native engine. It runs the bytecodes
# of programs that aren't native with the bytecode loop, but executables can
# leave the loop and the primitive tables out, and have a stub instead. They
# are in libraries of their own, so executables can pick.
list(FILTER toit_core_SRC EXCLUDE REGEX "/(interpreter_native|native|interpreter_no_bytecodes).cc$")
if (TOIT_NATIVE_SUPPORTED OR TOIT_NATIVE_EMBEDDED)
  list(FILTER toit_core_SRC EXCLUDE REGEX "/(interpreter_run|primitive_tables).cc$")
endif()

# Creates a file with the stubs for each of the modules in the MODULES macro, and
# sets the given variable to the list of files.
function(create_native_stubs result)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS primitive.h)
  file(READ primitive.h primitive_header)
  string(REGEX MATCHALL "M\\([a-z0-9_]+, *MODULE_[A-Z0-9_]+\\)" primitive_modules "${primitive_header}")
  if (NOT primitive_modules)
    message(FATAL_ERROR "No primitive modules found in primitive.h")
  endif()
  set(files)
  foreach(module ${primitive_modules})
    string(REGEX REPLACE "M\\(([a-z0-9_]+),.*" "\\1" TOIT_STUB_MODULE "${module}")
    string(REGEX REPLACE ".*(MODULE_[A-Z0-9_]+).*" "\\1" TOIT_STUB_ENTRIES "${module}")
    set(stubs "${CMAKE_CURRENT_BINARY_DIR}/native_stubs/${TOIT_STUB_MODULE}_stubs.cc")
    configure_file(native_module_stubs.cc.in "${stubs}" @ONLY)
    list(APPEND files "${stubs}")
  endforeach()
  set_source_files_properties(${files} PROPERTIES INCLUDE_DIRECTORIES "${CMAKE_CURRENT_SOURCE_DIR}")
  set(${result} ${files} PARENT_SCOPE)
endfunction()

# Firmware with native code has the native engine in the VM itself. The whole
# library is linked, so the primitives replace their stubs.
if (TOIT_NATIVE_EMBEDDED)
  create_native_stubs(native_stubs_SRC)
  list(APPEND toit_core_SRC interpreter_native.cc native.cc ${native_stubs_SRC})
endif()

# Files that are used in the VM, but not in the compiler.
file(GLOB toit_vm_runtime_SRC
  "vm.h"
  "vm.cc"
  "objects_runtime.cc"
  )

file(GLOB toit_resources_SRC
  "resources/*.h"
  "resources/*.cc"
  "resources/*.c"
  )

if ("${CMAKE_SYSTEM_NAME}" MATCHES "Darwin")
  list(APPEND toit_resources_SRC "resources/ble_darwin.mm")
endif()

file(GLOB toit_event_sources_SRC
  "event_sources/*.h"
  "event_sources/*.cc"
  )

file(GLOB lwip_on_linux_sources_SRC
  "third_party/lwip_on_linux/*.h"
  "third_party/lwip_on_linux/*.cc"
  )

file(GLOB gc_sources_SRC
  "third_party/dartino/object_memory.h"
  "third_party/dartino/object_memory.cc"
  "third_party/dartino/object_memory_copying.cc"
  "third_party/dartino/object_memory_mark_sweep.cc"
  "third_party/dartino/gc_metadata.h"
  "third_party/dartino/gc_metadata.cc"
  "third_party/dartino/two_space_heap.h"
  "third_party/dartino/two_space_heap.cc"
  )

file(GLOB porting_sources_SRC
  "ports/*.h"
  "ports/*.cc"
  )

set(toit_vm_SRC ${toit_vm_runtime_SRC} ${toit_resources_SRC} ${toit_event_sources_SRC}
                ${lwip_on_linux_sources_SRC} ${gc_sources_SRC})

# Only the host compiler links toit_core. Defining it for embedded builds adds
# compile-database entries without the IDF flags.
if (NOT ${TOIT_IS_EMBEDDED})
  add_library(
    toit_core
    ${toit_core_SRC}
    )
endif()

add_library(
  toit_vm
  ${TOIT_VM_LIBRARY_TYPE}
  ${toit_vm_SRC}
  ${toit_core_SRC}
  )

if (TOIT_NATIVE_SUPPORTED)
  add_library(
    toit_interpreter
    interpreter_run.cc
    primitive_tables.cc
    )
  set(TOIT_INTERPRETER_LIB toit_interpreter)
endif()

# Firmware with native code links one of these: the bytecode loop, so it can
# also run programs that aren't native, or the stub that leaves it out.
if (TOIT_NATIVE_EMBEDDED)
  add_library(
    toit_bytecodes
    interpreter_run.cc
    primitive_tables.cc
    )
  add_library(
    toit_no_bytecodes
    interpreter_no_bytecodes.cc
    )
endif()

add_library(
  toit_porting
  ${porting_sources_SRC}
  )

if (DEFINED ENV{TOIT_CHECK_PROPAGATED_TYPES})
  set(TOIT_INTERPRETER_FLAGS "${TOIT_INTERPRETER_FLAGS};-DTOIT_CHECK_PROPAGATED_TYPES")
endif()

set_source_files_properties(interpreter_core.cc PROPERTIES COMPILE_OPTIONS "-O3;$ENV{LOCAL_INTERPRETER_CXXFLAGS}")
set_source_files_properties(interpreter_run.cc PROPERTIES COMPILE_OPTIONS "-O3;${TOIT_INTERPRETER_FLAGS};$ENV{LOCAL_INTERPRETER_CXXFLAGS}")
# Garbage collection takes most of the time in programs that allocate a lot.
# Embedded builds optimize it for size, because flash is scarce there.
if (NOT ${TOIT_IS_EMBEDDED})
  set_source_files_properties(${gc_sources_SRC} heap.cc objects.cc
      PROPERTIES COMPILE_OPTIONS "$<$<CONFIG:Release>:-O2>")
endif()
set_source_files_properties(utils.cc PROPERTIES COMPILE_FLAGS "-DTOIT_MODEL=\"\\\"${TOIT_MODEL}\\\"\" -DVM_GIT_INFO=\"\\\"${VM_GIT_INFO}\\\"\" -DVM_GIT_VERSION=\"\\\"${TOIT_GIT_VERSION}\\\"\"")

set(GEN_DIR "${PROJECT_BINARY_DIR}/generated")

set(EMBEDDED_TOIT_PROGRAMS toit toit_run run_image)

set(EMBEDDED_PROGRAM_SOURCE_toit "${CMAKE_SOURCE_DIR}/tools/toit.toit")
set(EMBEDDED_PROGRAM_SOURCE_toit_run "${TOIT_SDK_SOURCE_DIR}/system/extensions/host/toit.run.toit")
set(EMBEDDED_PROGRAM_SOURCE_run_image "${TOIT_SDK_SOURCE_DIR}/system/extensions/host/run-image.toit")

foreach (embedded_program ${EMBEDDED_TOIT_PROGRAMS})
  set(EMBEDDED_PROGRAM_SOURCE_${embedded_program} "${EMBEDDED_PROGRAM_SOURCE_${embedded_program}}")
  set(EMBEDDED_PROGRAM_SNAPSHOT_${embedded_program} "${GEN_DIR}/${embedded_program}.snapshot")
  set(EMBEDDED_PROGRAM_IMAGE_${embedded_program} "${GEN_DIR}/${embedded_program}.image")
  set(EMBEDDED_PROGRAM_SNAPSHOT_CC_${embedded_program} "${GEN_DIR}/${embedded_program}_snapshot.cc")
  set(EMBEDDED_PROGRAM_IMAGE_CC_${embedded_program} "${GEN_DIR}/${embedded_program}_image.cc")
endforeach()

add_custom_target(
  build_boot_snapshot
  DEPENDS "${EMBEDDED_PROGRAM_SNAPSHOT_CC_toit}" "${EMBEDDED_PROGRAM_SNAPSHOT_CC_toit_run}"
)

if (NOT ${TOIT_IS_EMBEDDED})
  add_executable(
    toit
    toit.cc
    "${EMBEDDED_PROGRAM_SNAPSHOT_CC_toit}"
    "${EMBEDDED_PROGRAM_SNAPSHOT_CC_toit_run}"
    ${run_SRC}
    )
  set_target_properties(toit PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/sdk/bin")
  # Add the toit.{compile,run} as dependency, so we can start using the executable once it's built.
  add_dependencies(toit toit.compile toit.run)
  add_dependencies(build_tools toit)

  add_executable(
    toit.run
    toit_run.cc
    "${EMBEDDED_PROGRAM_SNAPSHOT_CC_toit_run}"
    "${run_SRC}"
    )
  set_target_properties(toit.run PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/sdk/lib/toit/bin")
  add_dependencies(build_tools toit.run)

  add_executable(
    toit_run_image
    toit_run_image.cc
    "${EMBEDDED_PROGRAM_IMAGE_CC_run_image}"
    )
  set_target_properties(toit_run_image
    PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/run_image"
    )
  add_dependencies(build_tools toit_run_image)
endif()

if (NOT ${TOIT_IS_EMBEDDED})
  target_include_directories(toit_core PRIVATE "${TOIT_SDK_SOURCE_DIR}/third_party/dragonbox/include")
endif()
target_include_directories(toit_vm PRIVATE
  "${TOIT_SDK_SOURCE_DIR}/third_party/dragonbox/include"
  "${IDF_PATH}/components/mbedtls/mbedtls/library"
  "${IDF_PATH}/components/mbedtls/mbedtls/tf-psa-crypto/core"
  "${IDF_PATH}/components/mbedtls/mbedtls/tf-psa-crypto/dispatch"
  "${IDF_PATH}/components/mbedtls/mbedtls/tf-psa-crypto/drivers/builtin/src"
  "${IDF_PATH}/components/mbedtls/mbedtls/tf-psa-crypto/extras"
  "${IDF_PATH}/components/mbedtls/mbedtls/tf-psa-crypto/platform"
  "${IDF_PATH}/components/mbedtls/mbedtls/tf-psa-crypto/utilities"
  )

# On linux, we need to link statically against libgcc as well.
if ("${CMAKE_SYSTEM_NAME}" MATCHES "Linux")
  if (NOT ${TOIT_IS_EMBEDDED})
    target_link_libraries(toit_core PRIVATE gpiod::gpiod)
  endif()
  target_link_libraries(toit_vm PRIVATE gpiod::gpiod)

  set(TOIT_LINK_LIBS_LIBGCC -static-libgcc)

  if (NOT ${TOIT_IS_CROSS})
    find_library(SEGFAULT_LIB SegFault)
    if (SEGFAULT_LIB)
      set(TOIT_LINK_SEGFAULT SegFault)
    endif()
  endif()
endif()

if (DEFINED USE_LWIP)
  set(TOIT_NETWORK_LIBS mbedtls ${LWIP_SANITIZER_LIBS} lwipcore lwipcontribportunix)
else()
  set(TOIT_NETWORK_LIBS mbedtls)
endif()

if ("${CMAKE_SYSTEM_NAME}" MATCHES "MSYS")
  set(TOIT_WINDOWS_LIBS ws2_32 rpcrt4 shlwapi crypt32)
elseif ("${CMAKE_SYSTEM_NAME}" MATCHES "Windows")
  set(TOIT_WINDOWS_LIBS rpcrt4 shlwapi crypt32)
else()
  set(TOIT_WINDOWS_LIBS )
endif()

if (${CMAKE_SYSTEM_NAME} MATCHES "Darwin")
  set(TOIT_BLUETOOTH_LIBS "-framework Foundation" "-framework CoreBluetooth" ObjC)
endif()

if (${CMAKE_SYSTEM_NAME} MATCHES "Darwin" OR (${CMAKE_SYSTEM_NAME} MATCHES "Linux" AND NOT CMAKE_SIZEOF_VOID_P EQUAL 4 AND NOT ${CMAKE_SYSTEM_PROCESSOR} MATCHES "ARM"))
  set(TOIT_Z_LIB z)
endif()

# Because of the `CACHE INTERNAL ""` at the end of the `set` we can
#   use this variable outside of the directory.
set(TOIT_LINK_LIBS
  ${TOIT_ALL_STATIC}
  -static-libstdc++
  ${TOIT_LINK_GC_FLAGS}
  ${TOIT_LINK_GROUP_BEGIN_FLAGS}
  toit_vm
  ${TOIT_INTERPRETER_LIB}
  ${TOIT_NETWORK_LIBS}
  ${TOIT_LINK_GROUP_END_FLAGS}
  toit_compiler          # TODO(florian): should not be here by default.
  pthread
  ${TOIT_Z_LIB}
  ${CMAKE_DL_LIBS}
  ${TOIT_LINK_LIBS_LIBGCC}
  ${TOIT_LINK_SEGFAULT}
  toit_porting
  ${TOIT_BLUETOOTH_LIBS}
  ${EXTERNAL_TOIT_LIBS}
  CACHE INTERNAL ""
  )

target_link_libraries(
  toit_vm
  ${TOIT_WINDOWS_LIBS}
)

target_link_libraries(
  toit_vm
  ${UTF_8_MANIFEST_LIB}
)

if (NOT ${TOIT_IS_EMBEDDED})
  add_custom_target(build_vessels)
  add_dependencies(build_tools build_vessels)

  target_link_libraries(
    toit
    ${TOIT_LINK_LIBS}
    )

  target_link_libraries(
    toit.run
    ${TOIT_LINK_LIBS}
    )

  target_link_libraries(
    toit_run_image
    ${TOIT_LINK_LIBS}
    )
  # Since the run-image is stored in the envelope we would like it to be small, so
  # that OTA updates are smaller.
  set_target_properties(toit_run_image
    PROPERTIES
    LINK_FLAGS_RELEASE "-s"
    )

  set(ENVELOPE "${CMAKE_BINARY_DIR}/firmware.envelope")

  add_custom_command(
    OUTPUT "${ENVELOPE}"
    COMMAND ${HOST_TOIT} tool firmware create host
        -e "${ENVELOPE}"
        --word-size ${CMAKE_SIZEOF_VOID_P}
        --run-image "$<TARGET_FILE:toit_run_image>"
    DEPENDS ${HOST_TOIT} toit_run_image
  )
  add_custom_target(
    build_envelope
    DEPENDS ${ENVELOPE}
  )
  add_dependencies(build_tools build_envelope)

  # Programs that have been compiled to native code are linked with
  # this. They provide the snapshot that the vessels get patched with.
  if (TOIT_NATIVE_SUPPORTED)
    create_native_stubs(native_stubs_SRC)
    add_library(
      toit_native_stubs
      STATIC
      ${native_stubs_SRC}
    )

    # Native executables have the stub instead of the bytecode loop. The
    # firmware of host envelopes is linked with the bytecode loop instead, so
    # it can also run containers that aren't native. Unlike toit_interpreter,
    # it leaves the rest of the engine to the native engine.
    add_library(
      toit_no_bytecodes
      STATIC
      interpreter_no_bytecodes.cc
    )

    add_library(
      toit_native_bytecodes
      STATIC
      interpreter_run.cc
      primitive_tables.cc
    )
    target_compile_definitions(toit_native_bytecodes PRIVATE TOIT_NATIVE_BYTECODES)

    add_library(
      toit_native_main
      STATIC
      interpreter_native.cc
      native.cc
    )
    target_link_libraries(toit_native_main PUBLIC ${TOIT_LINK_LIBS} toit_no_bytecodes)
    target_include_directories(toit_native_main PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
    # This is the native counterpart of the bytecode loop.
    set_source_files_properties(native.cc PROPERTIES COMPILE_OPTIONS "-O3")

    # The main function of native executables. The firmware of host envelopes
    # has the main function of 'run-image' instead, which runs the system
    # image from its startup images.
    add_library(
      toit_native_entry
      STATIC
      native_main.cc
    )
    target_link_libraries(toit_native_entry PUBLIC toit_native_main)

    add_library(
      toit_native_run_image
      STATIC
      toit_run_image.cc
    )
    target_compile_definitions(toit_native_run_image PRIVATE TOIT_RUN_IMAGE_NATIVE)
    target_link_libraries(toit_native_run_image PUBLIC toit_native_main)
  endif()

  set(VESSEL_SIZES 128 256 512 1024 8192)
  foreach(VESSEL_SIZE ${VESSEL_SIZES})
    set(VESSEL_TARGET vessel${VESSEL_SIZE})
    add_executable(
      ${VESSEL_TARGET}
      vessel.cc
      vessel/vessel${VESSEL_SIZE}.cc
      ${EMBEDDED_PROGRAM_SNAPSHOT_CC_toit_run}
      ${run_SRC}
    )
    target_link_libraries(
      ${VESSEL_TARGET} ${TOIT_LINK_LIBS}
    )

    set_target_properties(${VESSEL_TARGET}
      PROPERTIES
      RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/sdk/lib/toit/vessels"
    )
    set_target_properties(${VESSEL_TARGET}
      PROPERTIES
      LINK_FLAGS_RELEASE "-s"
    )

    # Unsign the vessel executables.
    if ("${CMAKE_SYSTEM_NAME}" MATCHES "Darwin")
      add_custom_command(
        TARGET ${VESSEL_TARGET}
        POST_BUILD
        COMMAND "codesign" "--remove-signature" "${VESSEL_TARGET}"
        WORKING_DIRECTORY "${CMAKE_BINARY_DIR}/sdk/lib/toit/vessels"
        COMMENT "Removing signature from vessel executable"
      )
    endif()

    add_dependencies(build_vessels ${VESSEL_TARGET})

    # Install the vessels to /usr/lib/toit/vessels.
    install(TARGETS ${VESSEL_TARGET}
      RUNTIME DESTINATION lib/toit/vessels
    )
  endforeach()
  include(${TOIT_SDK_SOURCE_DIR}/tools/toit.cmake)

  if (NOT ${TOIT_IS_CROSS})
    add_custom_target(download_embedded_program_packages)

    # Prepare the pkg install for the embedded programs.
    set(embedded_program_dirs)

    foreach (embedded_program ${EMBEDDED_TOIT_PROGRAMS})
      get_filename_component(embedded_program_dir "${EMBEDDED_PROGRAM_SOURCE_${embedded_program}}" DIRECTORY)
      list(APPEND embedded_program_dirs "${embedded_program_dir}")
      # We don't use the '.packages' directory as usual, as this would lead to two different
      # targets being able to produce the same file. We will end up downloading these packages
      # again with the 'download_packages' target, but that's after we have built the 'toit' executable.
      set(EMBEDDED_PROGRAM_PACKAGES_DIR_${embedded_program} "${embedded_program_dir}/.packages-bootstrap")
      set(EMBEDDED_PROGRAM_PACKAGES_TIMESTAMP_${embedded_program} "${embedded_program_dir}/.packages-bootstrap/package-timestamp")
    endforeach()

    # Filter out duplicates.
    list(REMOVE_DUPLICATES embedded_program_dirs)

    foreach (embedded_program_dir ${embedded_program_dirs})
      set(package_lock "${embedded_program_dir}/package.lock")
      set(package_dir "${embedded_program_dir}/.packages-bootstrap")
      set(package_timestamp "${package_dir}/package-timestamp")
      # The host `toit` is the same as the one we are trying to compile.
      # We can't use it to download packages or compile itself.
      add_custom_command(
        OUTPUT "${package_timestamp}"
        COMMAND "${CMAKE_COMMAND}"
          "-DPACKAGE_LOCK_PATH=${package_lock}"
          "-DPACKAGES_DIR=${package_dir}"
          "-DQUIET=1"
           -P "${CMAKE_SOURCE_DIR}/tools/pkg-install.cmake"
        COMMAND ${CMAKE_COMMAND} -E touch "${package_timestamp}"

        # TODO(florian): enable this line again.
        # Currently we don't use it, as a `toit pkg install` writes the lock file, even if nothing
        # has changed. This would lead to unnecessary rebuilds.
        # DEPENDS "${package_lock}"

        # The working directory isn't really important, but we must set it to
        # something that exists, as the current bin-dir might not exist yet.
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
      )

      string(MD5 dir_hash "${embedded_program_dir}")
      add_custom_target(download_embedded_program_packages_${dir_hash} DEPENDS "${package_timestamp}")
      add_dependencies(download_embedded_program_packages download_embedded_program_packages_${dir_hash})

    endforeach()
  endif()

  # The SDK has the sources of the system program, so programs can be
  # compiled into it. The default build keeps them up to date.
  if (NOT ${TOIT_IS_CROSS})
    set(SYSTEM_SOURCES_DIR "${CMAKE_BINARY_DIR}/sdk/lib/toit/system-sources")
    add_custom_target(
      build_system_sources
      ALL
      COMMAND "${CMAKE_COMMAND}"
          "-DSOURCE_DIR=${TOIT_SDK_SOURCE_DIR}"
          "-DTARGET_DIR=${SYSTEM_SOURCES_DIR}"
          -P "${TOIT_SDK_SOURCE_DIR}/tools/copy-system-sources.cmake"
    )
    add_dependencies(build_system_sources download_embedded_program_packages)
    add_dependencies(build_tools build_system_sources)
    install(DIRECTORY "${SYSTEM_SOURCES_DIR}/" DESTINATION lib/toit/system-sources)
  endif()

  foreach (embedded_program ${EMBEDDED_TOIT_PROGRAMS})
    set(embedded_source "${EMBEDDED_PROGRAM_SOURCE_${embedded_program}}")
    set(embedded_snapshot "${EMBEDDED_PROGRAM_SNAPSHOT_${embedded_program}}")
    set(embedded_image "${EMBEDDED_PROGRAM_IMAGE_${embedded_program}}")
    set(embedded_snapshot_cc "${EMBEDDED_PROGRAM_SNAPSHOT_CC_${embedded_program}}")
    set(embedded_image_cc "${EMBEDDED_PROGRAM_IMAGE_CC_${embedded_program}}")
    set(embedded_dep "${CMAKE_BINARY_DIR}/run_image/${embedded_program}.dep")
    set(embedded_packages_dir "${EMBEDDED_PROGRAM_PACKAGES_DIR_${embedded_program}}")
    set(embedded_packages_timestamp "${EMBEDDED_PROGRAM_PACKAGES_TIMESTAMP_${embedded_program}}")

    if (${TOIT_IS_CROSS})
      ADD_TOIT_SNAPSHOT(
        ${embedded_source}
        ${embedded_snapshot}
        ${embedded_dep}
        ""
      )
    else()
      # We can't use the 'ADD_TOIT_SNAPSHOT' here, as that one uses the 'toit'
      # executable which we are in the process of building.
      add_custom_command(
        OUTPUT "${embedded_snapshot}"
        DEPFILE "${embedded_dep}"
        DEPENDS "${embedded_packages_timestamp}" "${embedded_source}" "$<TARGET_FILE:toit.compile>"
        COMMAND ${CMAKE_COMMAND} -E env
            ASAN_OPTIONS=detect_leaks=false
            TOIT_PACKAGE_CACHE_PATHS="${embedded_packages_dir}"
          $<TARGET_FILE:toit.compile>
          --dependency-file "${embedded_dep}"
          --dependency-format ninja
          -O2
          -w "${embedded_snapshot}"
          "${embedded_source}"
      )
    endif()

    # If the target architecture is 32-bit use -m32; otherwise -m64.
    if (CMAKE_SIZEOF_VOID_P EQUAL 4)
      set(run_image_arch_flag "-m32")
    else()
      set(run_image_arch_flag "-m64")
    endif()
    add_custom_command(
      OUTPUT "${embedded_image}"
      COMMAND "${HOST_TOIT}" tool snapshot-to-image
          -o "${embedded_image}"
          --format binary
          "${run_image_arch_flag}"
          "${embedded_snapshot}"
      DEPENDS "${HOST_TOIT}" "${embedded_snapshot}"
    )

    # Embed the snapshot/image binaries into C++ source files instead of using
    # `xxd -i` (see `tools/embed-binary.cmake`). This is a pure-CMake generator,
    # so it needs no external tool and works with any compiler and C++ standard.
    add_custom_command(
      OUTPUT "${embedded_snapshot_cc}"
      COMMAND "${CMAKE_COMMAND}"
          "-DSYMBOL=${embedded_program}_snapshot"
          "-DINPUT=${embedded_snapshot}"
          "-DOUTPUT=${embedded_snapshot_cc}"
          -P "${CMAKE_SOURCE_DIR}/tools/embed-binary.cmake"
      DEPENDS "${embedded_snapshot}" "${CMAKE_SOURCE_DIR}/tools/embed-binary.cmake"
    )

    add_custom_command(
      OUTPUT "${embedded_image_cc}"
      COMMAND "${CMAKE_COMMAND}"
          "-DSYMBOL=${embedded_program}_image"
          "-DINPUT=${embedded_image}"
          "-DOUTPUT=${embedded_image_cc}"
          -P "${CMAKE_SOURCE_DIR}/tools/embed-binary.cmake"
      DEPENDS "${embedded_image}" "${CMAKE_SOURCE_DIR}/tools/embed-binary.cmake"
    )

  endforeach()

  if (DEFINED USE_LWIP)
    include_directories(toit.run PRIVATE ${LWIP_INCLUDE_DIRS})
    target_compile_options(toit.run PRIVATE ${LWIP_COMPILER_FLAGS})
    target_compile_definitions(toit.run PRIVATE ${LWIP_DEFINITIONS} ${LWIP_MBEDTLS_DEFINITIONS})
  endif()

  # Install the main binary to /usr/bin.
  install(TARGETS toit
    RUNTIME DESTINATION bin
  )

  # Install other binaries to /usr/lib/toit/bin.
  install(TARGETS toit.run toit.compile
    RUNTIME DESTINATION lib/toit/bin
  )
endif() # NOT TOIT_IS_EMBEDDED
