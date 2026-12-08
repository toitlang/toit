// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import .fixture-preparation_ show *

main arguments/List:
  command := cli.Command "prepare-container-test"
      --help="Build the worker image and package it as a controller asset."
      --options=preparation-options
      --run=:: prepare it
  command.run arguments

prepare invocation/cli.Invocation -> none:
  fixture := FixturePreparation invocation "nrf5340-containers"
  out := fixture.out
  fixture.write-payload
  fixture.create-assets "$out/worker.assets" {"payload": "$out/payload.bin"}
  fixture.compile "container-worker.toit" "worker"
  fixture.snapshot-to-image "worker" "$out/worker.assets"
  fixture.create-assets "$out/controller.assets" {"worker.image": "$out/worker.image"}
  print "Controller assets: $out/controller.assets"
