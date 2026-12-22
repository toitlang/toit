// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import log
import system.api.log show LogService
import system.api.print show PrintService
import system.services show ServiceProvider ServiceClient ServiceHandler ServiceSelector

/**
Checks that a process can still print and log after the provider of the print
  or log service is gone.
*/
main:
  test-uninstalled
  // First the print service: the fallback for logging prints.
  test-process-stopped PrintService.SELECTOR: print it
  test-process-stopped LogService.SELECTOR: log.info it

class OutputProvider extends ServiceProvider implements ServiceHandler:
  messages/int := 0

  constructor selector/ServiceSelector:
    super "test/output" --major=0 --minor=1
    provides selector --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    messages++
    return null

test-uninstalled:
  // The first provider gets the first message.
  [LogService.SELECTOR, PrintService.SELECTOR].do: | selector/ServiceSelector |
    output := : | message/string |
      if selector == LogService.SELECTOR: log.info message
      else: print message
    first := OutputProvider selector
    first.install
    output.call "to the first provider"
    expect-equals 1 first.messages
    first.uninstall

    // The next one takes over.
    second := OutputProvider selector
    second.install
    output.call "to the second provider"
    expect-equals 1 second.messages
    second.uninstall

test-process-stopped selector/ServiceSelector [output]:
  // The previous test left us with a client of an uninstalled provider.
  uuid := selector.uuid
  spawn:: run-provider uuid
  // Printing and logging don't wait for a provider to show up.
  client := ServiceClient selector
  client.open --timeout=(Duration --s=10)
  client.close
  output.call "before stop"
  sleep --ms=500
  output.call "after stop"
  output.call "after fallback"

run-provider uuid/string:
  selector := uuid == LogService.SELECTOR.uuid ? LogService.SELECTOR : PrintService.SELECTOR
  provider := OutputProvider selector
  provider.install
  while provider.messages == 0: sleep --ms=1
  // Give the reply a chance to be sent.
  sleep --ms=100
  exit 0
