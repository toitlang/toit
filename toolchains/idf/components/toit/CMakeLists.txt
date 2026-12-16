cmake_minimum_required(VERSION 3.11)

set(TOIT_BASE_DIR ${COMPONENT_PATH}/../../../..)

# esp_psram is listed explicitly so that a build restricted with -DCOMPONENTS
# still initializes PSRAM; nothing else pulls it in once lwIP is not built.
set(TOIT_COMPONENT_REQUIRES
        "efuse" "esp_adc" "esp_eth" "esp_hw_support" "esp_netif" "esp_psram" "esp_rom"
        "nvs_flash" "spi_flash" "mbedtls" "bt" "app_update" "ulp" "fatfs")
if(CONFIG_TOIT_ENABLE_SPI_TARGET AND CONFIG_SOC_CACHE_INTERNAL_MEM_VIA_L1CACHE)
    list(APPEND TOIT_COMPONENT_REQUIRES "esp_mm")
endif()

# Register without sources, this will create an INTERFACE lib and we can then specify link options later
idf_component_register(INCLUDE_DIRS "${TOIT_BASE_DIR}/src" "${TOIT_BASE_DIR}/include"
        REQUIRES ${TOIT_COMPONENT_REQUIRES})

cmake_policy(SET CMP0079 NEW)

set(TOIT_SYSTEM_NAME "esp32")

set(TOIT_INTERPRETER_FLAGS "-fno-crossjumping;-fno-tree-tail-merge" CACHE STRING "toit interpreter flags")
if (CMAKE_CXX_COMPILER_ID MATCHES "Clang")
    # ESP-IDF built with clang (IDF_TOOLCHAIN=clang, experimental): clang
    # has no such options (clang-launcher.sh drops them likewise).
    set(TOIT_INTERPRETER_FLAGS "")
endif()

# If TOIT_SDK_DIR is not set, do it now.
if (NOT TOIT_SDK_DIR)
    set(TOIT_SDK_DIR ${TOIT_BASE_DIR}/build/host/sdk)
endif()
set(TOIT_SDK_DIR ${TOIT_SDK_DIR} PARENT_SCOPE)
set(TOIT ${TOIT_SDK_DIR}/bin/toit)
set(CMAKE_BUILD_TYPE Release)

# The Rust toolchain of the Xtensa chips (classic ESP32, ESP32-S3): the Toit
# fork of the esp-rs toolchain, built from github.com/toitlang/rust and
# installed as a rustup toolchain (docs/xtensa-rust-toolchain.md). The build
# fails unless that toolchain reports the pinned release; an empty
# TOIT_XTENSA_RUST_RELEASE accepts any (for trying another build).
set(TOIT_XTENSA_RUST_TOOLCHAIN "toit-esp" CACHE STRING
    "rustup toolchain for the Xtensa chips (docs/xtensa-rust-toolchain.md)")
set(TOIT_XTENSA_RUST_RELEASE "toit-esp-1.99.0.0-1" CACHE STRING
    "Release the Xtensa Rust toolchain must report in rustc -V (empty: any)")
function(toit_check_xtensa_rust_toolchain)
  set(hint "Build and install it with toit/build.sh of https://github.com/toitlang/rust, tag ${TOIT_XTENSA_RUST_RELEASE} (docs/xtensa-rust-toolchain.md).")
  find_program(TOIT_RUSTUP rustup)
  if (NOT TOIT_RUSTUP)
    message(FATAL_ERROR "The verified core for ${IDF_TARGET} needs the rustup toolchain '${TOIT_XTENSA_RUST_TOOLCHAIN}', but rustup was not found. ${hint}")
  endif()
  execute_process(COMMAND "${TOIT_RUSTUP}" run "${TOIT_XTENSA_RUST_TOOLCHAIN}" rustc -V
                  OUTPUT_VARIABLE version ERROR_VARIABLE error RESULT_VARIABLE result
                  OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_STRIP_TRAILING_WHITESPACE)
  if (NOT result EQUAL 0)
    message(FATAL_ERROR "The verified core for ${IDF_TARGET} needs the rustup toolchain '${TOIT_XTENSA_RUST_TOOLCHAIN}', which is not installed (${error}). ${hint}")
  endif()
  if (TOIT_XTENSA_RUST_RELEASE AND NOT version MATCHES "\\(${TOIT_XTENSA_RUST_RELEASE}\\)$")
    message(FATAL_ERROR "The rustup toolchain '${TOIT_XTENSA_RUST_TOOLCHAIN}' is '${version}', not the pinned release ${TOIT_XTENSA_RUST_RELEASE}. ${hint} (-DTOIT_XTENSA_RUST_RELEASE= accepts any release.)")
  endif()
  message(STATUS "Xtensa Rust toolchain: ${TOIT_XTENSA_RUST_TOOLCHAIN}, ${version}")
endfunction()

# The verified core (verified/CMakeLists.txt): off unless selected in
# menuconfig; RISC-V parts with atomics and the Xtensa chips (see Kconfig).
if (CONFIG_TOIT_VERIFIED_CORE)
    set(TOIT_VERIFIED_CORE ON CACHE BOOL "" FORCE)
    if (CONFIG_IDF_TARGET_ESP32 OR CONFIG_IDF_TARGET_ESP32S3)
      # The Xtensa chips: the Toit fork of the esp-rs Rust toolchain
      # (docs/xtensa-rust-toolchain.md), with no prebuilt `core`
      # (-Zbuild-std).
      toit_check_xtensa_rust_toolchain()
      if (CONFIG_IDF_TARGET_ESP32)
        set(TOIT_VERIFIED_CORE_RUST_TARGET "xtensa-esp32-none-elf" CACHE STRING "" FORCE)
      else()
        set(TOIT_VERIFIED_CORE_RUST_TARGET "xtensa-esp32s3-none-elf" CACHE STRING "" FORCE)
      endif()
      set(TOIT_VERIFIED_CORE_CARGO_TOOLCHAIN "+${TOIT_XTENSA_RUST_TOOLCHAIN}" CACHE STRING "" FORCE)
      set(TOIT_VERIFIED_CORE_CARGO_ARGS "-Zbuild-std=core,alloc" CACHE STRING "" FORCE)
    else()
      set(TOIT_VERIFIED_CORE_RUST_TARGET "riscv32imac-unknown-none-elf" CACHE STRING "" FORCE)
    endif()
    set(TOIT_VERIFIED_CORE_OPT_LEVEL "${CONFIG_TOIT_VERIFIED_CORE_OPT_LEVEL}" CACHE STRING "" FORCE)
    if (CONFIG_TOIT_VERIFIED_CORE_LOOP_IN_IRAM)
        set(TOIT_VERIFIED_CORE_LOOP_IN_IRAM ON CACHE BOOL "" FORCE)
    else()
        set(TOIT_VERIFIED_CORE_LOOP_IN_IRAM OFF CACHE BOOL "" FORCE)
    endif()
    if (CONFIG_TOIT_VERIFIED_CORE_SPLIT_LOOP)
        set(TOIT_VERIFIED_CORE_SPLIT_LOOP ON CACHE BOOL "" FORCE)
    else()
        set(TOIT_VERIFIED_CORE_SPLIT_LOOP OFF CACHE BOOL "" FORCE)
    endif()
    set(TOIT_VERIFIED_CORE_IRAM_FUNCTIONS "${CONFIG_TOIT_VERIFIED_CORE_IRAM_FUNCTIONS}" CACHE STRING "" FORCE)
    set(TOIT_VERIFIED_CORE_VERIFIER_OPT_LEVEL "${CONFIG_TOIT_VERIFIED_CORE_VERIFIER_OPT_LEVEL}" CACHE STRING "" FORCE)
    if (CONFIG_TOIT_VERIFIED_CORE_INFER)
        set(TOIT_VERIFIED_CORE_INFER ON CACHE BOOL "" FORCE)
    else()
        set(TOIT_VERIFIED_CORE_INFER OFF CACHE BOOL "" FORCE)
    endif()
    if (CONFIG_TOIT_VERIFIED_CORE_CHECKED_LOOP)
        set(TOIT_VERIFIED_CORE_CHECKED_LOOP ON CACHE BOOL "" FORCE)
    else()
        set(TOIT_VERIFIED_CORE_CHECKED_LOOP OFF CACHE BOOL "" FORCE)
    endif()
else()
    set(TOIT_VERIFIED_CORE OFF CACHE BOOL "" FORCE)
endif()
# Sandboxed (untrusted) containers (Kconfig TOIT_SANDBOX, which needs the
# verified core): the verifier, the untrusted policy and the C++ only
# sandboxed processes reach. Off, the firmware refuses untrusted installs
# and launches (verified/CMakeLists.txt).
if (CONFIG_TOIT_SANDBOX)
    set(TOIT_SANDBOX ON CACHE BOOL "" FORCE)
else()
    set(TOIT_SANDBOX OFF CACHE BOOL "" FORCE)
endif()
# The proved in-place collector for the heaps of sandboxed processes (Kconfig
# TOIT_SANDBOX_RUST_GC; verified/CMakeLists.txt).
if (CONFIG_TOIT_SANDBOX_RUST_GC)
    set(TOIT_SANDBOX_RUST_GC ON CACHE BOOL "" FORCE)
else()
    set(TOIT_SANDBOX_RUST_GC OFF CACHE BOOL "" FORCE)
endif()
# EXPERIMENTAL measurement builds (Kconfig TOIT_SANDBOX_RUST_GC_EXPERIMENT,
# default off; verified/gc/DEVICE-GEN.md): the proved minor, sweeping and
# evacuating collections linked too (verified/CMakeLists.txt).
if (CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT)
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT ON CACHE BOOL "" FORCE)
    # The speed features of the proved collector for the experiment
    # (Kconfig TOIT_SANDBOX_RUST_GC_EXPERIMENT_FEATURES).
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_FEATURES "${CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT_FEATURES}" CACHE STRING "" FORCE)
    # The proved collector's opt-level and IRAM functions for the experiment
    # (Kconfig TOIT_SANDBOX_RUST_GC_EXPERIMENT_OPT / _IRAM; DEVICE-GEN.md
    # stage 6).
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_OPT "${CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT_OPT}" CACHE STRING "" FORCE)
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM "${CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM}" CACHE STRING "" FORCE)
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE "${CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE}" CACHE STRING "" FORCE)
else()
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT OFF CACHE BOOL "" FORCE)
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_FEATURES "" CACHE STRING "" FORCE)
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_OPT "" CACHE STRING "" FORCE)
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM "" CACHE STRING "" FORCE)
    set(TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE "" CACHE STRING "" FORCE)
endif()

# The bytecode format of the firmware's own programs (the system snapshot
# and the entry program) and whether the C++ interpreter for format 1 is
# linked (Kconfig TOIT_BYTECODE_FORMAT_2, TOIT_CXX_INTERPRETER;
# docs/format2-migration.md, "Devices"). The envelope records the formats
# the firmware runs.
if (CONFIG_TOIT_BYTECODE_FORMAT_2)
    set(TOIT_BYTECODE_FORMAT 2 CACHE STRING "" FORCE)
else()
    set(TOIT_BYTECODE_FORMAT 1 CACHE STRING "" FORCE)
endif()
if (CONFIG_TOIT_CXX_INTERPRETER)
    set(TOIT_CXX_INTERPRETER ON CACHE BOOL "" FORCE)
else()
    set(TOIT_CXX_INTERPRETER OFF CACHE BOOL "" FORCE)
endif()
set(TOIT_DEVICE_BYTECODE_FORMATS "")
if (CONFIG_TOIT_CXX_INTERPRETER)
    list(APPEND TOIT_DEVICE_BYTECODE_FORMATS 1)
endif()
if (CONFIG_TOIT_VERIFIED_CORE)
    list(APPEND TOIT_DEVICE_BYTECODE_FORMATS 2)
endif()
list(JOIN TOIT_DEVICE_BYTECODE_FORMATS "," TOIT_DEVICE_BYTECODE_FORMATS)

add_subdirectory(${TOIT_BASE_DIR} toit EXCLUDE_FROM_ALL)

# Add the include directories from the required components to the imported toit_vm target.
target_include_directories(toit_vm PRIVATE "$<TARGET_PROPERTY:${COMPONENT_LIB},INTERFACE_INCLUDE_DIRECTORIES>")
if(CONFIG_TOIT_ENABLE_SPI_TARGET AND CONFIG_SOC_CACHE_INTERNAL_MEM_VIA_L1CACHE)
    target_include_directories(toit_vm PRIVATE "$<TARGET_PROPERTY:idf::esp_mm,INTERFACE_INCLUDE_DIRECTORIES>")
endif()

# idf cmake does not honor the CMAKE_BUILD_TARGET, so we can not use the CMAKE_C(XX)?_FLAGS.
# Add the required flags and defines with target_compile_* commands.
target_compile_definitions(toit_vm PUBLIC
        -DDEPLOY=1
        -DTOIT_DEPLOY
        -DESP32
        -D__FREERTOS__
        -DRAW)

if (CONFIG_IDF_TARGET_ARCH_XTENSA)
    if (CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
        set(TOIT_ARCH_COMPILE_OPTIONS -mlongcalls)
    else()
        # clang (IDF_TOOLCHAIN=clang) has no -mlongcalls: its Xtensa backend
        # always calls through a literal (l32r + callx8).
        set(TOIT_ARCH_COMPILE_OPTIONS "")
    endif()
else()
    set(TOIT_ARCH_COMPILE_OPTIONS -fpermissive -Wno-error=all)
endif()

# The idf cmake system adds some compile flags that if not undone causes the toit compile to fail.
# -Wextra combined with -Werror=all causes the Toit code to not compile.
target_compile_options(toit_vm PRIVATE
        -fjump-tables                   # idf (cmake) sets no-jump-tables which was not set by make.
        ${TOIT_ARCH_COMPILE_OPTIONS}
        )
if (CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
    # idf (cmake) sets no-tree-switch-conversion which was not set by make.
    # (GCC only; clang has no such option: ESP-IDF built with
    # IDF_TOOLCHAIN=clang.)
    target_compile_options(toit_vm PRIVATE -ftree-switch-conversion)
elseif (CMAKE_CXX_COMPILER_ID MATCHES "Clang")
    # Diagnostics clang has in -Wall/-Werror=all and GCC has not (the same
    # as clang-launcher.sh): empty structs in ESP-IDF's extern "C" headers,
    # unused private fields, the one variable-length array, ESP-IDF's DPORT
    # register macros (they redeclare one function with different error
    # attributes; clang keeps the first).
    target_compile_options(toit_vm PRIVATE
        -Wno-extern-c-compat -Wno-error=unused-private-field -Wno-vla-cxx-extension
        -Wno-ignored-attributes)
    if (CONFIG_IDF_TARGET_ARCH_XTENSA)
        # No frame pointer (clang keeps one by default on Xtensa): with one,
        # a call with stack arguments leaves SP not 16-byte aligned in the
        # callee (espressif/llvm-project#142; see clang-launcher.sh).
        target_compile_options(toit_vm PRIVATE -fomit-frame-pointer)
    endif()
endif()

# Experimental: the VM's own C and C++ (toit_vm) compiled with Espressif's
# clang (esp-clang) while ESP-IDF and its components stay on GCC.
# TOIT_VM_CLANG (CMake variable, or the environment variable of that name
# when configuring) is the bin directory of an esp-clang release; unset (the
# default) nothing changes. clang-launcher.sh rewrites each GCC command line
# of the target for clang (GCC's libstdc++ and newlib headers, the same
# target CPU, 16-bit wchar_t; see there). Without effect when ESP-IDF
# itself is built with clang (IDF_TOOLCHAIN=clang).
if (NOT DEFINED TOIT_VM_CLANG)
    set(TOIT_VM_CLANG "$ENV{TOIT_VM_CLANG}")
endif()
if (NOT "${TOIT_VM_CLANG}" STREQUAL "" AND CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
    if (NOT EXISTS "${TOIT_VM_CLANG}/clang++")
        message(FATAL_ERROR "TOIT_VM_CLANG=${TOIT_VM_CLANG} has no clang++")
    endif()
    message(STATUS "Compiling the Toit VM with ${TOIT_VM_CLANG}/clang++")
    set(toit_clang_launcher
        "${CMAKE_CURRENT_LIST_DIR}/clang-launcher.sh" "${TOIT_VM_CLANG}" "${CMAKE_BINARY_DIR}/toit_vm_clang")
    set_target_properties(toit_vm PROPERTIES
        C_COMPILER_LAUNCHER "${toit_clang_launcher}"
        CXX_COMPILER_LAUNCHER "${toit_clang_launcher}")
    # The launcher decides the clang options: recompile when it changes.
    get_target_property(toit_vm_sources toit_vm SOURCES)
    set_source_files_properties(${toit_vm_sources} TARGET_DIRECTORY toit_vm
        PROPERTIES OBJECT_DEPENDS "${CMAKE_CURRENT_LIST_DIR}/clang-launcher.sh")
endif()

# The hot flash code (Kconfig TOIT_PIN_HOT_FLASH_CODE): an output section
# inserted before ESP-IDF's .flash.text, so at the start of the
# flash-mapped instructions (0x400d0020 on the classic ESP32), that holds
# the functions of the hot list in its order, each function's literals
# right before its code (L32R reaches only backwards). Their addresses, and
# so their flash-cache sets, then no longer depend on the size of any other
# code. An entry is a glob for the section names after ".text."/
# ".literal."; gcc's clones ($part$N, $constprop$N, $isra$N on Xtensa) come
# with their function. Functions that are in IRAM (IRAM_ATTR, ldgen
# fragments, TOIT_VERIFIED_CORE_IRAM_FUNCTIONS) have other section names
# or are claimed by .iram0.text first and stay there; entries that match
# nothing are ignored. toit_postprocess() puts the script before ESP-IDF's
# sections.ld on the link line (ld resolves INSERT only against scripts
# read after it). After the link, hot_flash_check.sh fails the build when
# an entry places nothing (a renamed, inlined or split hot function) and
# reports the larger unpinned functions the pinned code calls
# (build/hot_flash_report.txt).
if (CONFIG_TOIT_PIN_HOT_FLASH_CODE)
    # The default list (hot_flash_functions.txt) and its tags ("f1:", "f2:",
    # "f2v:", "f2g:", the optional marker '?'): hot_flash.cmake.
    include(${CMAKE_CURRENT_LIST_DIR}/hot_flash.cmake)
    set(toit_hot_file "${CMAKE_CURRENT_LIST_DIR}/hot_flash_functions.txt")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${toit_hot_file}" "${CMAKE_CURRENT_LIST_DIR}/hot_flash.cmake")
    set(TOIT_HOT_FLASH_LD "${CMAKE_CURRENT_BINARY_DIR}/toit_hot_flash.ld")
    set(TOIT_HOT_FLASH_ENTRIES "${CMAKE_CURRENT_BINARY_DIR}/toit_hot_flash_entries.txt")
    toit_hot_flash_generate("${toit_hot_file}" "${TOIT_BYTECODE_FORMAT}" "${CONFIG_TOIT_SANDBOX}"
        "${CONFIG_TOIT_SANDBOX_RUST_GC_PIN}" "${CONFIG_TOIT_HOT_FLASH_FUNCTIONS}"
        "${TOIT_HOT_FLASH_LD}" "${TOIT_HOT_FLASH_ENTRIES}")
    idf_component_set_property(${COMPONENT_NAME} TOIT_HOT_FLASH_LD "${TOIT_HOT_FLASH_LD}")
    idf_component_set_property(${COMPONENT_NAME} TOIT_HOT_FLASH_ENTRIES "${TOIT_HOT_FLASH_ENTRIES}")
    idf_component_set_property(${COMPONENT_NAME} TOIT_HOT_FLASH_CHECK "${CMAKE_CURRENT_LIST_DIR}/hot_flash_check.sh")
endif()

target_link_libraries(${COMPONENT_LIB} INTERFACE toit_vm)
# With the proved collector for every process no heap scavenges: no VM-wide
# spare chunk at start-up (Kconfig TOIT_SANDBOX_RUST_GC_NO_SPARE_CHUNK;
# src/third_party/dartino/object_memory.cc).
if (CONFIG_TOIT_SANDBOX_RUST_GC_NO_SPARE_CHUNK)
    target_compile_definitions(toit_vm PRIVATE TOIT_NO_VM_SPARE_CHUNK)
endif()
# EXPERIMENTAL measurement (Kconfig TOIT_GC_DEVICE_STATS, default off): the
# per-heap GC statistics of src/heap.cc. PUBLIC: it changes ObjectHeap's
# and TwoSpaceHeap's layout.
if (CONFIG_TOIT_GC_DEVICE_STATS)
    target_compile_definitions(toit_vm PUBLIC TOIT_GC_DEVICE_STATS)
endif()
target_link_options(${COMPONENT_LIB} INTERFACE "SHELL: -Wl,--whole-archive $<TARGET_FILE:toit_vm> -Wl,--no-whole-archive")

idf_component_set_property(${COMPONENT_NAME} TOIT_SDK_DIR ${TOIT_SDK_DIR})
idf_component_set_property(${COMPONENT_NAME} SYSTEM_SNAPSHOT ${CMAKE_BINARY_DIR}/system.snapshot)
idf_component_set_property(${COMPONENT_NAME} TOIT ${TOIT})
idf_component_set_property(${COMPONENT_NAME} TOIT_BASE_DIR ${TOIT_BASE_DIR})
idf_component_set_property(${COMPONENT_NAME} TOIT_BYTECODE_FORMAT ${TOIT_BYTECODE_FORMAT})
idf_component_set_property(${COMPONENT_NAME} TOIT_DEVICE_BYTECODE_FORMATS ${TOIT_DEVICE_BYTECODE_FORMATS})
idf_build_set_property(TOIT_COMPONENT_NAME "${COMPONENT_NAME}")

include(${CMAKE_CURRENT_LIST_DIR}/resolve_file.cmake)

function(toit_postprocess)
    idf_build_get_property(TOIT_COMPONENT_NAME TOIT_COMPONENT_NAME)
    idf_component_get_property(TOIT_SDK_DIR ${TOIT_COMPONENT_NAME} TOIT_SDK_DIR)
    idf_component_get_property(TOIT ${TOIT_COMPONENT_NAME} TOIT)
    idf_component_get_property(TOIT_BASE_DIR ${TOIT_COMPONENT_NAME} TOIT_BASE_DIR)
    idf_component_get_property(SYSTEM_SNAPSHOT ${TOIT_COMPONENT_NAME} SYSTEM_SNAPSHOT)

    idf_component_get_property(TOIT_BYTECODE_FORMAT ${TOIT_COMPONENT_NAME} TOIT_BYTECODE_FORMAT)
    idf_component_get_property(TOIT_DEVICE_BYTECODE_FORMATS ${TOIT_COMPONENT_NAME} TOIT_DEVICE_BYTECODE_FORMATS)

    idf_build_get_property(EXECUTABLE_NAME EXECUTABLE_NAME)

    # The hot flash code's linker script (TOIT_PIN_HOT_FLASH_CODE) goes
    # right before ESP-IDF's sections.ld (after memory.ld, whose regions it
    # uses): ld resolves its INSERT BEFORE .flash.text only against scripts
    # read after it. The scripts are esp_system's interface link options.
    idf_component_get_property(TOIT_HOT_FLASH_LD ${TOIT_COMPONENT_NAME} TOIT_HOT_FLASH_LD)
    if (TOIT_HOT_FLASH_LD)
        idf_component_get_property(system_lib esp_system COMPONENT_LIB)
        get_target_property(system_link_options ${system_lib} INTERFACE_LINK_OPTIONS)
        list(FIND system_link_options "SHELL:-T sections.ld" sections_index)
        if (sections_index LESS 0)
            message(FATAL_ERROR "TOIT_PIN_HOT_FLASH_CODE: no sections.ld in esp_system's link options")
        endif()
        get_filename_component(hot_dir "${TOIT_HOT_FLASH_LD}" DIRECTORY)
        get_filename_component(hot_name "${TOIT_HOT_FLASH_LD}" NAME)
        list(INSERT system_link_options ${sections_index} "SHELL:-T ${hot_name}")
        set_target_properties(${system_lib} PROPERTIES INTERFACE_LINK_OPTIONS "${system_link_options}")
        target_link_directories(${system_lib} INTERFACE "${hot_dir}")
        if (TARGET ${EXECUTABLE_NAME}.elf)
            set_property(TARGET ${EXECUTABLE_NAME}.elf APPEND PROPERTY LINK_DEPENDS "${TOIT_HOT_FLASH_LD}")
            # The pinned code against the list (hot_flash_check.sh): fails
            # the build when an entry places nothing; the report of group
            # sizes and unpinned callees goes to hot_flash_report.txt.
            idf_component_get_property(TOIT_HOT_FLASH_ENTRIES ${TOIT_COMPONENT_NAME} TOIT_HOT_FLASH_ENTRIES)
            idf_component_get_property(TOIT_HOT_FLASH_CHECK ${TOIT_COMPONENT_NAME} TOIT_HOT_FLASH_CHECK)
            add_custom_command(TARGET ${EXECUTABLE_NAME}.elf POST_BUILD
                COMMAND bash "${TOIT_HOT_FLASH_CHECK}"
                        --entries "${TOIT_HOT_FLASH_ENTRIES}"
                        --map "${CMAKE_BINARY_DIR}/${EXECUTABLE_NAME}.map"
                        --elf "$<TARGET_FILE:${EXECUTABLE_NAME}.elf>"
                        --objdump "${CMAKE_OBJDUMP}"
                        --nm "${CMAKE_NM}"
                        --report "${CMAKE_BINARY_DIR}/hot_flash_report.txt"
                VERBATIM)
        endif()
    endif()

    # The system snapshot and the entry program are compiled in the
    # firmware's format (Kconfig TOIT_BYTECODE_FORMAT_2), independent of the
    # host compiler's default (docs/format2-migration.md, "Devices").
    # Format 2 is trusted (first-party) code: the compiler's default.
    set(DEVICE_COMPILE_ENV ${CMAKE_COMMAND} -E env TOIT_BYTECODE_FORMAT=${TOIT_BYTECODE_FORMAT})

    add_custom_target(firmware ALL DEPENDS bootloader partition_table_bin gen_project_binary)
    # The envelope packaging below reads ota_data_initial.bin.
    if(TARGET blank_ota_data)
        add_dependencies(firmware blank_ota_data)
    endif()
    add_dependencies(flash firmware)
    resolve_file(BOOT ${CONFIG_TOIT_SYSTEM_SOURCE} ${TOIT_BASE_DIR} "system toit")
    resolve_file(BOOT_PROJECT_ROOT ${CONFIG_TOIT_SYSTEM_SOURCE_PROJECT_ROOT} ${TOIT_BASE_DIR} "")

    if (EXISTS ${BOOT_PROJECT_ROOT})
        set(BOOT_PROJECT_ROOT_ARGS "--project-root" "${BOOT_PROJECT_ROOT}")
    else()
        message(WARNING "Missing project root for system toit file: ${CONFIG_TOIT_SYSTEM_SOURCE_PROJECT_ROOT}. Build might fail")
    endif()

    add_custom_command(
            TARGET firmware
            POST_BUILD
            COMMAND ${DEVICE_COMPILE_ENV} ${TOIT} compile --snapshot -O2 -o ${CMAKE_BINARY_DIR}/system.snapshot ${BOOT_PROJECT_ROOT_ARGS} ${BOOT}
            VERBATIM)

    add_custom_command(
            TARGET firmware
            POST_BUILD
            COMMAND rm -f firmware.envelope
            COMMAND "${TOIT}" tool firmware
                    "--envelope=firmware.envelope"
                    "create" "esp32"
                    "--bootloader.bin=bootloader/bootloader.bin"
                    "--firmware.bin=${EXECUTABLE_NAME}.bin"
                    "--firmware.elf=${EXECUTABLE_NAME}.elf"
                    "--partitions.bin=partition_table/partition-table.bin"
                    "--otadata.bin=ota_data_initial.bin"
                    "--flashing.json=flasher_args.json"
                    "--system.snapshot=${SYSTEM_SNAPSHOT}"
                    "--bytecode-formats=${TOIT_DEVICE_BYTECODE_FORMATS}"
            COMMAND echo envelope: created
    )

    if (CONFIG_TOIT_WIFI_SSID AND CONFIG_TOIT_WIFI_PASSWORD)
        add_custom_command(
                TARGET firmware
                POST_BUILD
                COMMAND "${TOIT}" tool firmware
                        "--envelope=firmware.envelope"
                        "property" "set" "wifi" "'{\"wifi.ssid\":\"${CONFIG_TOIT_WIFI_SSID}\",\"wifi.password\":\"${CONFIG_TOIT_WIFI_PASSWORD}\"}'"
                COMMAND echo envelope: set wifi
        )
    endif()

    if (CONFIG_TOIT_ENTRY_POINT)
        resolve_file(RUN_PROGRAM ${CONFIG_TOIT_ENTRY_POINT} ${TOIT_BASE_DIR} "program toit")
        resolve_file(RUN_PROGRAM_PROJECT_ROOT "${CONFIG_TOIT_ENTRY_POINT_PROJECT_ROOT}" ${TOIT_BASE_DIR} "")
        resolve_file(RUN_PROGRAM_ASSETS_FILE "${CONFIG_TOIT_ENTRY_POINT_ASSETS_FILE}" ${TOIT_BASE_DIR} "")

        if(CONFIG_TOIT_ENTRY_POINT_PROJECT_ROOT AND EXISTS ${RUN_PROGRAM_PROJECT_ROOT})
            set(ENTRY_PROJECT_ROOT_ARGS "--project-root" "${RUN_PROGRAM_PROJECT_ROOT}")
        endif()

        IF(CONFIG_TOIT_ENTRY_POINT_ASSETS_FILE AND EXISTS ${RUN_PROGRAM_ASSETS_FILE})
            get_filename_component(ASSET_NAME ${RUN_PROGRAM_ASSETS_FILE} NAME_WLE)
            message("${ASSET_NAME}")
            add_custom_command(
                    TARGET firmware
                    POST_BUILD
                    COMMAND "${TOIT}" tool assets "--assets=entry_assets.bin" create
                    COMMAND "${TOIT}" tool assets "--assets=entry_assets.bin" "add" "--format" "ubjson"
                            ${ASSET_NAME} ${RUN_PROGRAM_ASSETS_FILE}
                    COMMAND echo envelope: asset for program created
            )
            set(ENTRY_ASSETS_ARGS "--assets" "entry_assets.bin")
        endif()

        add_custom_command(
                TARGET firmware
                POST_BUILD
                COMMAND ${DEVICE_COMPILE_ENV} "${TOIT}" compile --snapshot -o "${CMAKE_BINARY_DIR}/program.snapshot" ${ENTRY_PROJECT_ROOT_ARGS} ${RUN_PROGRAM}
                COMMAND "${TOIT}" tool firmware "--envelope=firmware.envelope"
                        "container" "install" ${ENTRY_ASSETS_ARGS} "program" ${CMAKE_BINARY_DIR}/program.snapshot
                COMMAND echo envelope: program added
        )
    endif()

    add_custom_command(
            TARGET firmware
            POST_BUILD
            COMMAND "${TOIT}" tool firmware
                    "--envelope=firmware.envelope"
                    "extract" "--format=binary" "-o" "${EXECUTABLE_NAME}-firmware.bin"
            COMMAND echo envelope: firmware extracted
    )

    add_custom_target(mod_flash_args DEPENDS firmware)
    add_dependencies(flash mod_flash_args)
    add_dependencies(app mod_flash_args)
    # To convince idf.py that it should flash the generated binary from the firmware tool, the flash_args file
    # is updated with an alternative name for the application binary
    add_custom_command(
            TARGET mod_flash_args
            POST_BUILD
            COMMAND sed -i.orig s/${EXECUTABLE_NAME}\\.bin/${EXECUTABLE_NAME}-firmware\\.bin/g ${CMAKE_BINARY_DIR}/flash_args
            COMMAND sed -i.orig s/${EXECUTABLE_NAME}\\.bin/${EXECUTABLE_NAME}-firmware\\.bin/g ${CMAKE_BINARY_DIR}/flasher_args.json
    )

endfunction()
