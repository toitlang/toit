# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by the LGPL-2.1 license in LICENSE.
cmake_minimum_required(VERSION 3.20...4.0)
list(APPEND BOARD_ROOT "${CMAKE_CURRENT_LIST_DIR}")
list(APPEND DTS_ROOT "${CMAKE_CURRENT_LIST_DIR}")
find_package(Zephyr REQUIRED HINTS $ENV{ZEPHYR_BASE})
project(toit_zephyr C CXX)
target_sources(app PRIVATE fatal.c)
if (CONFIG_BT_HCI_HOST AND NOT CONFIG_BT_HOST_CRYPTO AND NOT CONFIG_BT_CTLR_CRYPTO)
  target_sources(app PRIVATE bluetooth_crypto.c)
endif()
option(TOIT_ZEPHYR_BUILD_VM "Build the Toit VM" ON)
if (NOT TOIT_ZEPHYR_BUILD_VM)
  set(TOIT_ZEPHYR_NATIVE_SOURCE "${CMAKE_CURRENT_LIST_DIR}/bringup.c" CACHE FILEPATH "Native probe source")
  set(TOIT_ZEPHYR_NATIVE_DEFINITIONS "" CACHE STRING "Native probe compile definitions")
  target_sources(app PRIVATE "${TOIT_ZEPHYR_NATIVE_SOURCE}")
  target_compile_definitions(app PRIVATE ${TOIT_ZEPHYR_NATIVE_DEFINITIONS})
endif()
target_sources_ifdef(CONFIG_SOC_NRF5340_CPUAPP app PRIVATE entropy_nrf5340.c nrf-flash-layout.c)
if (CONFIG_SOC_NRF5340_CPUAPP OR TOIT_ZEPHYR_BUILD_VM)
  zephyr_linker_sources(SECTIONS "${CMAKE_CURRENT_LIST_DIR}/toit-extension.ld")
endif()

if (TOIT_ZEPHYR_BUILD_VM)
  if (NOT CONFIG_TOIT_CRYPTO)
    message(FATAL_ERROR "The Toit VM requires CONFIG_TOIT_CRYPTO for flash storage")
  endif()
  get_filename_component(TOIT_ROOT "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
  if (CONFIG_TOIT_PSA_CRYPTO)
    if (CONFIG_MBEDTLS)
      message(FATAL_ERROR "Toit PSA must use the custom provider, not Zephyr's Mbed TLS module")
    endif()
    # Zephyr's Bluetooth libraries and Toit must agree on the PSA ABI. Use
    # the vendored Toit headers and configuration for every translation unit.
    zephyr_include_directories(
      "${TOIT_ROOT}/third_party/esp-idf/components/mbedtls/mbedtls/include"
      "${TOIT_ROOT}/mbedtls/include"
      "${CMAKE_CURRENT_LIST_DIR}/include")
    zephyr_compile_definitions(MBEDTLS_CONFIG_FILE="${TOIT_ROOT}/mbedtls/include/zephyr_config.h")
  endif()
  set(TOIT_SYSTEM_NAME zephyr)
  set(TOIT_VM_LIBRARY_TYPE OBJECT)
  set(TOIT_MODEL "${BOARD}")
  set(TOIT_HOST "${TOIT_ROOT}/build/host/sdk/bin/toit" CACHE FILEPATH "Matching host compiler")
  set(TOIT_ZEPHYR_PROGRAM "${TOIT_ROOT}/tests/hw/nrf5340/vm-smoke.toit" CACHE FILEPATH "Bundled application source; empty for system only")
  set(TOIT_ZEPHYR_PROGRAM_ASSETS "" CACHE FILEPATH "Encoded assets for the bundled application")
  set(TOIT_ZEPHYR_BUNDLED_IMAGES "" CACHE STRING "Additional relocatable 32-bit images to bundle")
  add_compile_definitions(TOIT_ZEPHYR RAW _POSIX_C_SOURCE=200809L _DEFAULT_SOURCE)
  include_directories("${CMAKE_CURRENT_LIST_DIR}/include")
  add_subdirectory("${TOIT_ROOT}" toit EXCLUDE_FROM_ALL)
  foreach(target toit_vm mbedtls mbedcrypto mbedx509 everest p256m)
    target_link_libraries(${target} PRIVATE zephyr_interface)
    add_dependencies(${target} zephyr_generated_headers)
    set_property(TARGET ${target} PROPERTY C_STANDARD 11)
  endforeach()
  function(toit_compile_image name source assets)
    add_custom_command(OUTPUT "${name}.snapshot"
      COMMAND "${TOIT_HOST}" compile -s -o "${name}.snapshot"
        --dependency-file "${name}.d" --dependency-format ninja "${source}"
      DEPENDS "${TOIT_HOST}" "${source}"
      DEPFILE "${name}.d"
      VERBATIM)
    set(asset_args "")
    if (assets)
      list(APPEND asset_args --assets "${assets}")
    endif()
    add_custom_command(OUTPUT "${name}.image"
      COMMAND "${TOIT_HOST}" tool snapshot-to-image --format=binary -m32
        -o "${name}.image" ${asset_args} "${name}.snapshot"
      DEPENDS "${name}.snapshot" "${TOIT_HOST}" ${assets}
      VERBATIM)
  endfunction()
  toit_compile_image(boot "${TOIT_ROOT}/system/extensions/zephyr/boot.toit" "")
  set(bundled_images ${TOIT_ZEPHYR_BUNDLED_IMAGES})
  if (TOIT_ZEPHYR_PROGRAM)
    toit_compile_image(application "${TOIT_ZEPHYR_PROGRAM}" "${TOIT_ZEPHYR_PROGRAM_ASSETS}")
    list(PREPEND bundled_images "application.image")
  endif()
  add_custom_command(OUTPUT "boot.S"
    COMMAND "${TOIT_HOST}" run "${TOIT_ROOT}/tools/zephyr/image-to-assembly.toit" -- boot.image boot.S ${bundled_images}
    DEPENDS "boot.image" ${bundled_images} "${TOIT_HOST}"
      "${TOIT_ROOT}/tools/zephyr/image-to-assembly.toit"
    VERBATIM)

  target_sources(app PRIVATE main.cc atomics.c "${CMAKE_CURRENT_BINARY_DIR}/boot.S")
  set(TOIT_ZEPHYR_STARTUP_TEST "" CACHE FILEPATH "Optional native qualification test after VM platform initialization")
  if (TOIT_ZEPHYR_STARTUP_TEST)
    target_sources(app PRIVATE "${TOIT_ZEPHYR_STARTUP_TEST}")
    target_compile_definitions(app PRIVATE TOIT_ZEPHYR_STARTUP_TEST=1)
  endif()
  target_include_directories(app PRIVATE "${TOIT_ROOT}/src" "${TOIT_ROOT}/include"
    "${TOIT_ROOT}/third_party/esp-idf/components/mbedtls/mbedtls/include")
  target_compile_definitions(app PRIVATE MBEDTLS_CONFIG_FILE="${TOIT_ROOT}/mbedtls/include/zephyr_config.h")
  target_link_libraries(app PRIVATE toit_vm mbedtls mbedx509 mbedcrypto)
endif()

if (CONFIG_TOIT_PSA_CRYPTO AND NOT TOIT_ZEPHYR_BUILD_VM)
  message(FATAL_ERROR "Toit's PSA provider requires the VM's Mbed TLS and entropy support")
endif()
