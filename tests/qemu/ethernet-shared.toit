// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system.containers
import .ethernet as app
import .ethernet-provider as provider

// Each instance must get a fresh copy of the program's globals.
entered_ := false

main arguments:
  expect-not entered_
  entered_ = true
  if arguments is Map:
    if arguments["role"] == "provider":
      provider.main
    else:
      app.exercise --rounds=[arguments["round"]]
    return

  // Keep the provider running while replacing its client. All instances
  // use the same flash program, including this small launcher.
  image := containers.current
  server := containers.start image {"role": "provider"}
  try:
    previous := null
    2.repeat: | round |
      client := containers.start image {"role": "client", "round": round}
      expect client.gid != server.gid
      expect client.gid != previous
      previous = client.gid
      expect-equals 0 client.wait
  finally:
    expect-equals 0 server.stop
  print "ETHERNET-DONE"
