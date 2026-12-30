// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import cli.test show TestUi
import encoding.yaml
import expect show *
import fs
import host.directory
import host.file
import host.os

import ...tools.pkg.registry

SAVES ::= 300

/**
Tests that the list of registries can be loaded while another process saves it.
*/
main:
  tmp-dir := directory.mkdtemp "/tmp/registries-concurrent-test-"
  try:
    os.env["TOIT_PKG_CACHE_DIR"] = tmp-dir
    file.write-contents --path=(fs.join tmp-dir "registries.yaml")
        yaml.encode {"local": {"type": "local", "path": tmp-dir}}

    done-path := fs.join tmp-dir "done"
    spawn::
      try:
        registries := load-registries
        // Syncing a local registry only saves the list.
        SAVES.repeat: registries.sync --no-clear-cache
      finally:
        file.write-contents --path=done-path ""

    loads := 0
    while not file.is-file done-path:
      expect-equals ["local"] load-registries.registries.keys
      loads++
    expect loads > 0
  finally:
    directory.rmdir --force --recursive tmp-dir

load-registries -> Registries:
  return Registries --ui=TestUi --no-auto-sync
