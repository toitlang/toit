// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Capability-scoped GPIO service for sandboxed containers (experimental).

A sandboxed container cannot open raw physical GPIO pins directly. This
  service is provided by a trusted container (`services/sandbox_gpio/`)
  that grants pins to images (by image id; the provider maps the
  VM-reported `--gid` of a call to the caller's image through the system
  process): read, write, pull-up, pull-down and open-drain permissions per
  pin, and exclusive physical pin ownership (releasing pins when the
  sandbox closes them or terminates, or its grant is revoked).
*/

import system.services show ServiceSelector ServiceClient

interface SandboxGpioService:
  static SELECTOR ::= ServiceSelector
      --uuid="d1b3f2e6-9a4c-4e77-bc53-7f8a9b0c1d04"
      --major=0
      --minor=1

  /**
  Opens pin $num with [input, output, pull-up, pull-down, open-drain, value]
    and returns a resource handle.
  */
  open-pin num/int input/bool output/bool pull-up/bool pull-down/bool open-drain/bool value/int? -> int
  static OPEN-INDEX ::= 0

  get handle/int -> int
  static GET-INDEX ::= 1

  set handle/int value/int -> none
  static SET-INDEX ::= 2

  configure handle/int input/bool output/bool pull-up/bool pull-down/bool open-drain/bool value/int? -> none
  static CONFIGURE-INDEX ::= 3

open-sandbox-gpio --timeout/Duration=(Duration --ms=100) -> SandboxGpioClient:
  deadline := Time.monotonic-us + timeout.in-us
  while true:
    remaining := deadline - Time.monotonic-us
    client := SandboxGpioClient
    exception := catch --unwind=(: remaining <= 0 or (it != "NO_SUCH_PROCESS" and it != "Cannot disambiguate")):
      return client.open --timeout=(Duration --us=(max 0 remaining)) --if-absent=:
        throw "Sandbox GPIO unavailable"
    sleep --ms=20

class SandboxGpioClient extends ServiceClient implements SandboxGpioService:
  static SELECTOR ::= SandboxGpioService.SELECTOR

  constructor selector/ServiceSelector=SELECTOR:
    assert: selector.matches SELECTOR
    super selector

  open-pin num/int input/bool output/bool pull-up/bool pull-down/bool open-drain/bool value/int? -> int:
    return invoke_ SandboxGpioService.OPEN-INDEX [num, input, output, pull-up, pull-down, open-drain, value]

  get handle/int -> int:
    return invoke_ SandboxGpioService.GET-INDEX handle

  set handle/int value/int -> none:
    invoke_ SandboxGpioService.SET-INDEX [handle, value]

  configure handle/int input/bool output/bool pull-up/bool pull-down/bool open-drain/bool value/int? -> none:
    invoke_ SandboxGpioService.CONFIGURE-INDEX [handle, input, output, pull-up, pull-down, open-drain, value]
