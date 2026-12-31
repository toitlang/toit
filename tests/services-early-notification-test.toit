// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system.services

/**
Checks that notifications aren't lost if they arrive before the client has
  created the proxy for the resource.
*/

SELECTOR ::= services.ServiceSelector
    --uuid="5b1c7a52-9c44-4a07-8f0f-eb6f1f7a1e0c"
    --major=0
    --minor=1

class Client extends services.ServiceClient:
  constructor: super SELECTOR
  open-resource count/int -> int: return invoke_ 0 count
  open-chatty-resource -> int: return invoke_ 1 null
  open-counting-resource -> int: return invoke_ 2 null

class Proxy extends services.ServiceResourceProxy:
  notifications/List ::= []

  constructor client/Client handle/int: super client handle
  on-notified_ notification/any -> none: notifications.add notification

/** Other messages are handled whenever this proxy handles a notification. */
class ChannelProxy extends services.ServiceResourceProxy:
  channel/monitor.Channel ::= monitor.Channel 10

  constructor client/Client handle/int: super client handle
  on-notified_ notification/any -> none:
    channel.send notification
    // Give the later notifications time to arrive while the early ones are delivered.
    if notification == 0: sleep --ms=2

class Resource extends services.ServiceResource:
  constructor provider/services.ServiceProvider client/int:
    super provider client --notifiable
  on-closed -> none:

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  constructor:
    super "test/early-notification" --major=0 --minor=1
    provides SELECTOR --handler=this

  handle index/int count/any --gid/int --client/int -> any:
    resource := Resource this client
    handle := resource.serialize-for-rpc
    if index == 1:
      // Sends notifications until the client closes the resource. Not without a limit,
      // since a client that handles them more slowly than they arrive would never get
      // to closing it.
      task --background::
        for i := 0; i < 500 and not resource.is-closed; i++:
          resource.notify_ 499
          sleep (Duration --us=50)
      return handle
    if index == 2:
      // Some notifications are sent before the reply, and the others right after it.
      3.repeat: resource.notify_ it
      task --background:: 5.repeat: resource.notify_ it + 3
      return handle
    count.repeat: resource.notify_ it
    return handle

main:
  // The first client of a process, opened without a timeout like the one of 'net.open'.
  test:: run-first-client
  test:: run-clients
  test:: run-closed-proxies
  test:: run-order

test clients/Lambda:
  provider := Provider
  provider.install
  spawn clients
  provider.uninstall --wait

run-first-client:
  client := (Client).open --if-absent=: unreachable
  proxy := Proxy client (client.open-resource 2)
  sleep --ms=50
  expect-list-equals [0, 1] proxy.notifications
  client.close

run-clients:
  client := Client
  client.open --timeout=(Duration --s=10)
  other := Client
  other.open

  // Nobody ever creates a proxy for these resources.
  10.repeat: client.open-resource 3

  // Late enough for all notifications to have arrived.
  first := client.open-resource 3
  second := other.open-resource 1
  third := client.open-resource 2
  sleep --ms=50
  expect-list-equals [0, 1, 2] (Proxy client first).notifications
  expect-list-equals [0, 1] (Proxy client third).notifications
  expect-list-equals [0] (Proxy other second).notifications

  // Only delivered once.
  expect-list-equals [] (Proxy client first).notifications

  // Closing a client drops the notifications.
  client.open-resource 1
  other.open-resource 1
  client.close
  expect-equals 1 early-notifications_.size
  other.close
  expect early-notifications_.is-empty

/** Closed proxies don't leave any notifications behind. */
run-closed-proxies:
  client := (Client).open as Client
  early := early-notifications_
  20.repeat:
    proxy := Proxy client client.open-chatty-resource
    while proxy.notifications.is-empty: sleep --ms=1
    proxy.close
    expect early.is-empty

  Proxy client client.open-chatty-resource
  client.close
  expect early.is-empty

/** New notifications don't overtake the early ones. */
run-order:
  client := (Client).open as Client
  50.repeat:
    proxy := ChannelProxy client client.open-counting-resource
    received := List 8: proxy.channel.receive
    expect-list-equals [0, 1, 2, 3, 4, 5, 6, 7] received
    proxy.close
  client.close
