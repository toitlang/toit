// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import cli.test show TestUi
import expect show *
import host.directory
import host.os

import ...tools.pkg.registry

/**
Tests that syncing doesn't revert registry changes of another process.
*/
main:
  tmp-dir := directory.mkdtemp "/tmp/registries-save-test-"
  try:
    os.env["TOIT_PKG_CACHE_DIR"] = "$tmp-dir/cache"
    ui := TestUi
    // The default registry isn't needed and would require a network.
    (Registries --ui=ui --no-auto-sync).remove "toit"

    // Each object represents a different process.
    syncing := Registries --ui=ui --no-auto-sync
    adding := Registries --ui=ui --no-auto-sync
    directory.mkdir "$tmp-dir/registry"
    adding.add --local "added" "$tmp-dir/registry"
    syncing.sync --no-clear-cache

    registries := (Registries --ui=ui --no-auto-sync).registries
    expect-equals ["added"] registries.keys
  finally:
    directory.rmdir --force --recursive tmp-dir
