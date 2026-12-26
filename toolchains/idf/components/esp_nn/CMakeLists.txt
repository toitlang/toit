cmake_minimum_required(VERSION 3.11)

# Compiles the convolutions of the submodule third_party/esp-nn, if the
# firmware has the option TOIT_TENSOR_ESP_NN. Otherwise this component is empty.
#
# The submodule is a component itself, but it always compiles all of its files,
# and every toolchain would have to know its directory.

set(ESP_NN_DIR ${COMPONENT_PATH}/../../../../third_party/esp-nn)

if(NOT CONFIG_TOIT_TENSOR_ESP_NN)
    idf_component_register()
    return()
endif()

if(NOT EXISTS ${ESP_NN_DIR}/include/esp_nn.h)
    message(FATAL_ERROR "TOIT_TENSOR_ESP_NN needs the submodule third_party/esp-nn")
endif()

file(GLOB ESP_NN_SRCS
        ${ESP_NN_DIR}/src/convolution/*.c ${ESP_NN_DIR}/src/convolution/*.S
        ${ESP_NN_DIR}/src/common/*.c ${ESP_NN_DIR}/src/common/*.S)

# The names of the files say for which chip they are.
if(NOT CONFIG_IDF_TARGET_ESP32)
    list(FILTER ESP_NN_SRCS EXCLUDE REGEX "_esp32\\.[cS]$")
endif()
if(NOT CONFIG_IDF_TARGET_ESP32S3)
    list(FILTER ESP_NN_SRCS EXCLUDE REGEX "_esp32s3\\.[cS]$")
endif()
if(NOT CONFIG_IDF_TARGET_ESP32P4)
    list(FILTER ESP_NN_SRCS EXCLUDE REGEX "_riscv_pie\\.[cS]$")
endif()

idf_component_register(
        SRCS ${ESP_NN_SRCS}
        INCLUDE_DIRS ${ESP_NN_DIR}/include
        PRIV_INCLUDE_DIRS ${ESP_NN_DIR}/src/common
        PRIV_REQUIRES esp_hw_support heap)

# The same options as in the submodule.
target_compile_options(${COMPONENT_LIB} PRIVATE -O2 -Wno-unused-function)
if(CONFIG_IDF_TARGET_ESP32S3)
    target_compile_options(${COMPONENT_LIB} PRIVATE -mlongcalls -fno-unroll-loops)
endif()
