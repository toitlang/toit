#!/usr/bin/env bash

# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the tests/LICENSE file.

# Builds an ESP32 envelope that supports the ULP coprocessor.
# The configuration is the one of the normal ESP32 firmware, with the ULP
# enabled. Keep the options in sync with the `esp32-ulp` variant of
# https://github.com/toitlang/envelopes.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="${1:-${ROOT_DIR}/build/esp32-ulp}"
SDKCONFIG="${BUILD_DIR}/sdkconfig.ulp"

mkdir -p "${BUILD_DIR}"
grep -v 'CONFIG_ULP_COPROC_ENABLED' "${ROOT_DIR}/toolchains/esp32/sdkconfig" > "${SDKCONFIG}"
cat >> "${SDKCONFIG}" <<EOF
CONFIG_ULP_COPROC_ENABLED=y
CONFIG_ULP_COPROC_TYPE_FSM=y
CONFIG_ULP_COPROC_RESERVE_MEM=2048
EOF

export IDF_PATH="${ROOT_DIR}/third_party/esp-idf"
source "${IDF_PATH}/export.sh"
IDF_TARGET=esp32 IDF_CCACHE_ENABLE=1 python \
  "${IDF_PATH}/tools/idf.py" \
  -C "${ROOT_DIR}/toolchains/esp32" \
  -B "${BUILD_DIR}" \
  -D "SDKCONFIG=${SDKCONFIG}" \
  build

CONFIG_HEADER="${BUILD_DIR}/config/sdkconfig.h"
if ! grep -q '^#define CONFIG_ULP_COPROC_TYPE_FSM 1$' "${CONFIG_HEADER}" ||
    ! grep -q '^#define CONFIG_ULP_COPROC_RESERVE_MEM 2048$' "${CONFIG_HEADER}"; then
  echo "The ULP configuration was not selected." >&2
  exit 1
fi
