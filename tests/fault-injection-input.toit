// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Uses many different allocations: objects, big arrays, external byte arrays,
// native memory, messages, and new processes.
// See fault-injection-test-compiler.toit.

import crypto.sha256
import encoding.json
import encoding.tison
import expect show *
import io
import monitor
import system.services
import zlib

main:
  test-objects
  test-encodings
  test-native
  test-tasks
  test-processes
  test-services

test-objects:
  list := List 20_000: it
  expect-equals 19_999 list.last
  map := {:}
  1_000.repeat: map["key-$it"] = it * 1.5
  expect-equals 1_000 map.size
  text := "hello" * 10_000
  expect-equals 50_000 text.size
  bytes := ByteArray 100_000: it & 0xff
  expect-equals 0x23 (bytes.copy 1)[0x22]
  buffer := io.Buffer
  1_000.repeat: buffer.write "some data"
  expect-equals 9_000 buffer.size

test-encodings:
  value := {"list": [1, 2.5, "three", null, true], "text": "x" * 5_000}
  expect-structural-equals value (json.decode (json.encode value))
  expect-structural-equals value (tison.decode (tison.encode value))

test-native:
  data := ByteArray 20_000: it & 0x3f
  hash := sha256.sha256 data
  expect-equals 32 hash.size
  // Compress more than fits in the window.
  compressor := zlib.Encoder
  task::
    compressor.out.write data
    compressor.out.close
  compressed := compressor.in.read-all
  decompressor := zlib.Decoder
  task::
    decompressor.out.write compressed
    decompressor.out.close
  expect-bytes-equal data decompressor.in.read-all

test-tasks:
  channel := monitor.Channel 2
  10.repeat: | i |
    task:: channel.send i
  sum := 0
  10.repeat: sum += channel.receive
  expect-equals 45 sum

test-processes:
  3.repeat:
    argument := ByteArray 10_000: it & 0xff
    spawn:: expect-equals 10_000 argument.size

test-services:
  provider := EchoProvider
  provider.install
  client := EchoClient
  client.open
  expect-equals "hello" (client.echo "hello")
  expect-equals 40_000 (client.echo (ByteArray 40_000)).size
  client.close
  provider.uninstall

class EchoClient extends services.ServiceClient:
  static SELECTOR ::= services.ServiceSelector
      --uuid="3dd2fb7c-1e2f-4c07-a5b8-2ce3aa1f0a53"
      --major=1
      --minor=0

  constructor:
    super SELECTOR

  echo value -> any:
    return invoke_ 0 value

class EchoProvider extends services.ServiceProvider implements services.ServiceHandler:
  constructor:
    super "test/echo" --major=1 --minor=0
    provides EchoClient.SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    return arguments
