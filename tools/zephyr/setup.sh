#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by the LGPL-2.1 license in LICENSE.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
workspace="$root/.cache/zephyr-workspace"
venv="$root/.cache/zephyr-venv"
revision=3d1b02ecf00144ece298ac04a33601760f24cfcf # Toitware Zephyr v4.4.1.
repository=https://github.com/toitware/zephyr.git
mkdir -p "$workspace"
if [[ ! -d "$workspace/zephyr" ]]; then
  git init -q "$workspace/zephyr"
  git -C "$workspace/zephyr" remote add origin "$repository"
fi
# Retry the initial fetch after a network interruption.
if ! git -C "$workspace/zephyr" rev-parse --verify HEAD >/dev/null 2>&1; then
  [[ "$(git -C "$workspace/zephyr" remote get-url origin)" == "$repository" ]]
  git -C "$workspace/zephyr" fetch --depth 1 origin "$revision"
  git -C "$workspace/zephyr" checkout --detach FETCH_HEAD
fi
[[ "$(git -C "$workspace/zephyr" rev-parse HEAD)" == "$revision" ]] || {
  echo "Unexpected Zephyr revision; expected $revision from $repository" >&2
  echo "Move the existing Zephyr checkout aside and rerun setup." >&2
  exit 1
}
git -C "$workspace/zephyr" diff --quiet HEAD || {
  echo "The pinned Zephyr checkout has local modifications" >&2
  exit 1
}
if [[ ! -x "$venv/bin/python" ]]; then
  python3 -m venv "$venv"
fi
"$venv/bin/python" -m pip install west==1.5.0 -r "$workspace/zephyr/scripts/requirements-base.txt"
cd "$workspace"
if [[ ! -d .west ]]; then
  "$venv/bin/west" init -l zephyr
fi
# Includes OpenAMP for HCI and the official custom-PSA-provider Kconfig
# definitions. The latter module's library is not linked alongside Toit's
# Mbed TLS. Their revisions are pinned by Zephyr's west.yml.
"$venv/bin/west" update --narrow -o=--depth=1 cmsis cmsis_6 hal_nordic libmetal open-amp mbedtls
