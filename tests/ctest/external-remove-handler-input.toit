// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system.external

main:
  expect-throw "NOT_FOUND": external.Client.open "early"
  with-timeout --ms=30_000:
    while (catch: (external.Client.open "self").close) != "NOT_FOUND": sleep --ms=1
  late := external.Client.open "late"
  late.notify #[1, 2, 3]
  late.close
  // The C side checks the exit code.
  exit 17
