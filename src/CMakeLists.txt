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

# The bytecode format of the build (docs/format2-migration.md): the default
# of the compiler (toit.compile, toit.run; -Xbytecode_format and
# TOIT_BYTECODE_FORMAT override it) and the format of the embedded programs
# (the toit CLI, the boot snapshot of toit.run with the system process, the
# run image). Format 2 runs on the verified core, so it is the default
# whenever the VM has the core; -DTOIT_BYTECODE_FORMAT=1 selects the C++
# interpreter and format 1 for everything.
# Must be before the add_subdirectory(compiler) below, which passes it to
# the compiler as TOIT_DEFAULT_BYTECODE_FORMAT.
if (TOIT_VERIFIED_CORE_ENABLED)
  set(TOIT_BYTECODE_FORMAT_DEFAULT 2)
else()
  set(TOIT_BYTECODE_FORMAT_DEFAULT 1)
endif()
set(TOIT_BYTECODE_FORMAT "${TOIT_BYTECODE_FORMAT_DEFAULT}" CACHE STRING "Bytecode format of the compiler's default and the embedded programs (1 or 2)")
set_property(CACHE TOIT_BYTECODE_FORMAT PROPERTY STRINGS 1 2)
if (NOT TOIT_BYTECODE_FORMAT MATCHES "^[12]$")
  message(FATAL_ERROR "TOIT_BYTECODE_FORMAT must be 1 or 2, not '${TOIT_BYTECODE_FORMAT}'")
endif()
if (TOIT_BYTECODE_FORMAT EQUAL 2 AND NOT TOIT_VERIFIED_CORE_ENABLED)
  if (${TOIT_IS_EMBEDDED})
    # A device firmware whose system snapshot is format 2 would not boot.
    message(FATAL_ERROR "TOIT_BYTECODE_FORMAT=2 needs the verified core (cargo and the Rust target, see verified/README.md)")
  endif()
  message(WARNING "TOIT_BYTECODE_FORMAT=2 without the verified core: this VM cannot run the programs its compiler generates")
endif()

# The C++ interpreter for format-1 programs (interpreter_run.cc and the
# method entry table that checks method ids read from the heap). A VM whose
# programs are all format 2 (a device firmware with the verified core,
# Kconfig TOIT_CXX_INTERPRETER) can leave it out; it then refuses format-1
# programs. Hosts keep it: the compiler interprets format 1 for -O2 and the
# test suite still runs format 1 (docs/format2-migration.md).
option(TOIT_CXX_INTERPRETER "Link the C++ interpreter for format-1 programs into the VM" ON)
if (NOT TOIT_CXX_INTERPRETER)
  if (NOT TOIT_VERIFIED_CORE_ENABLED)
    message(FATAL_ERROR "TOIT_CXX_INTERPRETER=OFF needs the verified core (TOIT_VERIFIED_CORE)")
  endif()
  if (NOT TOIT_BYTECODE_FORMAT EQUAL 2)
    message(FATAL_ERROR "TOIT_CXX_INTERPRETER=OFF needs TOIT_BYTECODE_FORMAT=2")
  endif()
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
list(FILTER toit_core_SRC EXCLUDE REGEX "/(toit|toit_run|toit_run_image|vessel|vm|objects_runtime).cc$")
list(REMOVE_ITEM toit_core_SRC ${run_SRC})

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

set(toit_vm_core_SRC ${toit_core_SRC})
if (NOT TOIT_CXX_INTERPRETER)
  # printing.cc stays: its contents are compiled only with TOIT_DEBUG (the
  # C++ interpreter's bytecode tracing, but also the heap and object
  # printers of debug builds), so it is empty in device builds.
  list(FILTER toit_vm_core_SRC EXCLUDE REGEX "/(interpreter_run|method_entries).cc$")
endif()

add_library(
  toit_vm
  ${TOIT_VM_LIBRARY_TYPE}
  ${toit_vm_SRC}
  ${toit_vm_core_SRC}
  )
if (NOT TOIT_CXX_INTERPRETER)
  target_compile_definitions(toit_vm PRIVATE TOIT_NO_CXX_INTERPRETER)
endif()

add_library(
  toit_porting
  ${porting_sources_SRC}
  )

if (DEFINED ENV{TOIT_CHECK_PROPAGATED_TYPES})
  set(TOIT_INTERPRETER_FLAGS "${TOIT_INTERPRETER_FLAGS};-DTOIT_CHECK_PROPAGATED_TYPES")
endif()

# Run-time checked field accesses for every process: LOAD_FIELD*,
# STORE_FIELD* check that the receiver is an instance with enough fields.
# Without this option only processes with the untrusted policy are checked
# (the structural verifier does not prove the receivers of field accesses).
if (DEFINED ENV{TOIT_CHECKED_FIELD_ACCESS})
  set(TOIT_INTERPRETER_FLAGS "${TOIT_INTERPRETER_FLAGS};-DTOIT_CHECKED_FIELD_ACCESS")
endif()

set_source_files_properties(interpreter_core.cc PROPERTIES COMPILE_OPTIONS "-O3;$ENV{LOCAL_INTERPRETER_CXXFLAGS}")
set_source_files_properties(interpreter_run.cc PROPERTIES COMPILE_OPTIONS "-O3;${TOIT_INTERPRETER_FLAGS};$ENV{LOCAL_INTERPRETER_CXXFLAGS}")
set_source_files_properties(utils.cc PROPERTIES COMPILE_FLAGS "-DTOIT_MODEL=\"\\\"${TOIT_MODEL}\\\"\" -DVM_GIT_INFO=\"\\\"${VM_GIT_INFO}\\\"\" -DVM_GIT_VERSION=\"\\\"${TOIT_GIT_VERSION}\\\"\"")

# The verification epoch (verified/verification-epoch.cmake): recorded with
# every install-time verdict and compared when an image is started. Computed
# from the sources of the install-time checks; an edit of one of them
# reconfigures the build, which recompiles flash_allocation.cc with the new
# epoch.
include("${CMAKE_CURRENT_SOURCE_DIR}/../verified/verification-epoch.cmake")
get_filename_component(TOIT_VERIFICATION_EPOCH_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/.." ABSOLUTE)
toit_verification_epoch("${TOIT_VERIFICATION_EPOCH_ROOT}" TOIT_VERIFICATION_EPOCH TOIT_VERIFICATION_EPOCH_DIGEST
                        TOIT_VERIFICATION_EPOCH_FILES CONFIGURE_DEPENDS)
list(TRANSFORM TOIT_VERIFICATION_EPOCH_FILES PREPEND "${TOIT_VERIFICATION_EPOCH_ROOT}/")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
             ${TOIT_VERIFICATION_EPOCH_FILES} "${TOIT_VERIFICATION_EPOCH_ROOT}/verified/verification-epoch.cmake")
set(TOIT_VERIFICATION_EPOCH "${TOIT_VERIFICATION_EPOCH}" PARENT_SCOPE)
set_source_files_properties(flash_allocation.cc PROPERTIES
                            COMPILE_DEFINITIONS "TOIT_VERIFICATION_EPOCH=0x${TOIT_VERIFICATION_EPOCH}u")

set(GEN_DIR "${PROJECT_BINARY_DIR}/generated")

# The embedded programs are first-party (trusted) code: in format 2 they get
# the unchecked twins of the field accesses (format note 20), which is the
# compiler's default.
set(EMBEDDED_PROGRAM_FORMAT_FLAG "-Xbytecode_format=${TOIT_BYTECODE_FORMAT}")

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
target_include_directories(toit_vm PRIVATE "${TOIT_SDK_SOURCE_DIR}/third_party/dragonbox/include")

# The Verus-verified interpreter core (see verified/CMakeLists.txt).
# Without sandboxes (CMake/Kconfig TOIT_SANDBOX, or no verified core) the
# VM refuses untrusted containers and leaves their code out
# (src/primitive_policy.h, SANDBOX_SUPPORTED).
if (NOT TOIT_SANDBOX_ENABLED)
  target_compile_definitions(toit_vm PUBLIC TOIT_NO_SANDBOX)
endif()
# The proved in-place collector for sandboxed heaps (verified/CMakeLists.txt,
# TOIT_SANDBOX_RUST_GC; src/sandbox_gc.cc).
# PUBLIC: the definitions change the layout of TwoSpaceHeap, ObjectHeap and
# the finalizer nodes (src/heap.h, src/heap_roots.h, two_space_heap.h), so
# every target that includes those headers and links toit_vm (the tools, the
# C++ tests under tests/ctest, which construct processes themselves) must
# see them too; with PRIVATE such a test allocated a Process smaller than
# the VM's constructor writes.
if (TOIT_SANDBOX_RUST_GC_ENABLED)
  target_compile_definitions(toit_vm PUBLIC TOIT_SANDBOX_RUST_GC TOIT_SANDBOX_COPYING_HEAP)
endif()
# The sweeping collection's glue (hosts, verified/CMakeLists.txt
# TOIT_SANDBOX_RUST_GC_SWEEP; verified/gc/SWEEP.md). PUBLIC for the same
# reason: it changes TwoSpaceHeap's layout.
if (TOIT_SANDBOX_RUST_GC_SWEEP_ENABLED)
  target_compile_definitions(toit_vm PUBLIC TOIT_SANDBOX_RUST_GC_SWEEP)
endif()
# The evacuating collection's glue (hosts, verified/CMakeLists.txt
# TOIT_SANDBOX_RUST_GC_EVACUATE, which needs the sweep's; verified/gc/
# EVACUATE.md). PUBLIC for the same reason.
if (TOIT_SANDBOX_RUST_GC_EVACUATE_ENABLED)
  target_compile_definitions(toit_vm PUBLIC TOIT_SANDBOX_RUST_GC_EVACUATE)
endif()
# The proved minor collection on top of the proved collector (verified/CMakeLists.txt,
# TOIT_SANDBOX_RUST_GC_GEN; hosts only; src/sandbox_gc.cc). PUBLIC for the
# same reason (TwoSpaceHeap's layout).
if (TOIT_SANDBOX_RUST_GC_GEN_ENABLED)
  target_compile_definitions(toit_vm PUBLIC TOIT_SANDBOX_RUST_GC_GEN)
endif()
# EXPERIMENTAL device measurement builds (verified/CMakeLists.txt,
# TOIT_SANDBOX_RUST_GC_EXPERIMENT; verified/gc/DEVICE-GEN.md): the collector
# and its knobs from Kconfig TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENV.
if (TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENABLED)
  target_compile_definitions(toit_vm PUBLIC TOIT_SANDBOX_RUST_GC_EXPERIMENT)
  # Functions of the collector's C++ glue for IRAM (Kconfig
  # TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE; DEVICE-GEN.md stage 6): their
  # sections renamed in the archive after it is built
  # (toolchains/idf/components/toit/gc_glue_iram.cmake). A build directory
  # keeps the renaming until the archive is rebuilt: one directory per list.
  set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE "" CACHE STRING "Devices, EXPERIMENT only: functions of the collector's glue for IRAM")
  if (NOT "${TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE}" STREQUAL "")
    add_custom_command(TARGET toit_vm POST_BUILD
      COMMAND ${CMAKE_COMMAND} -DOBJCOPY=${CMAKE_OBJCOPY} -DOBJDUMP=${CMAKE_OBJDUMP}
              "-DFUNCTIONS=${TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE}" -DARCHIVE=$<TARGET_FILE:toit_vm>
              -P "${CMAKE_CURRENT_SOURCE_DIR}/../toolchains/idf/components/toit/gc_glue_iram.cmake"
      VERBATIM)
  endif()
endif()
# The C++ prototypes of the sandbox collectors (src/sandbox_gc.cc: the
# copying and the in-place collector, TOIT_SANDBOX_GC=copying|inplace, the
# heap dumps of verified/gc's differential test, TOIT_GC_STATS): hosts
# only, for measurements and tests; default off, so that a default build
# has the generational collector's code exactly as the C++ proofs see it
# (verified/cxx).
option(TOIT_SANDBOX_GC_PROTOTYPES "Link the C++ prototypes of the sandbox collectors (hosts)" OFF)
if (TOIT_SANDBOX_GC_PROTOTYPES AND TOIT_SANDBOX_ENABLED AND NOT ${TOIT_IS_EMBEDDED})
  # PUBLIC for the same reason as TOIT_SANDBOX_RUST_GC above.
  target_compile_definitions(toit_vm PUBLIC TOIT_SANDBOX_GC_PROTOTYPES TOIT_SANDBOX_COPYING_HEAP)
endif()
if (TOIT_VERIFIED_CORE_ENABLED)
  target_compile_definitions(toit_vm PRIVATE TOIT_VERIFIED_CORE)
  if (TOIT_VERIFIED_CORE_INFER_ENABLED)
    target_compile_definitions(toit_vm PRIVATE TOIT_VERIFIED_CORE_INFER)
  endif()
  if (TOIT_VERIFIED_CORE_CHECKED_LOOP_ENABLED)
    target_compile_definitions(toit_vm PRIVATE TOIT_VERIFIED_CORE_CHECKED_LOOP)
  endif()
  target_link_libraries(toit_vm PRIVATE toit_verified_core)
  if (TARGET toit_verified_core_layout)
    add_dependencies(toit_vm toit_verified_core_layout)
  endif()
endif()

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
        # The host compiler's default may differ from this build's format.
        "TOIT_BYTECODE_FORMAT=${TOIT_BYTECODE_FORMAT}"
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
          "${EMBEDDED_PROGRAM_FORMAT_FLAG}"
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
