// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import zlib

main:
  data := ByteArray 100_000: (it * it) >> 5
  compressed := compress zlib.RunLengthZlibEncoder data
  test-inflater data compressed: zlib.BufferingInflater
  test-inflater data compressed: zlib.CopyingInflater
  test-inflater data (compress zlib.RunLengthGzipEncoder data): zlib.GzipDecoder
  test-timeout-in-history data compressed

  // Test whether support is compiled into the VM.
  decoder := null
  catch: decoder = zlib.Decoder
  if not decoder:
    print "Zlib support is not compiled in."
    return

  // Corrupt input is an invalid argument (and is not reported on stdout).
  expect-throw "INVALID_ARGUMENT":
    decoder.out.write #[0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]
  test-native data (compress zlib.Encoder data)

  // Data with copies that need several pieces of the history.
  text := ByteArray 20_000: (it * it * 7 / 1000) % 11 + (it % 300 < 200 ? 0 : 'a')
  test-timeouts-in-history text (compress zlib.Encoder text)

compress encoder/zlib.Coder_ data/ByteArray -> ByteArray:
  task::
    encoder.out.write data
    encoder.out.close
  return encoder.in.read-all

/**
Decompresses the $input with a reader and a writer that catch errors, but don't
  close anything.

Checks that both of them get the $error.
Returns the data before the error.
*/
expect-error error/string decoder/zlib.Coder_ input/ByteArray --chunk-size/int -> ByteArray:
  with-timeout --ms=10_000:
    write-error := monitor.Latch
    task::
      write-error.set
          catch:
            // If the decoder accepts everything, then only the next write fails.
            100.repeat:
              for i := 0; i < input.size; i += chunk-size:
                decoder.out.write input[i..min input.size (i + chunk-size)]
              sleep --ms=1
    result := #[]
    read-error := catch:
      while chunk := decoder.in.read: result += chunk
    expect-equals error read-error
    expect-equals error write-error.get
    // The error stays.
    expect-throw error: decoder.in.read
    expect-throw error: decoder.in.read --no-wait
    expect-throw error: decoder.out.try-write input
    // The reader still gets the error if the writer is closed.
    decoder.out.close
    expect-throw error: decoder.in.read
    decoder.in.close
    return result
  unreachable

test-inflater data/ByteArray compressed/ByteArray [create]:
  [100, compressed.size].do: | chunk-size/int |
    // The first block has an invalid type.
    is-gzip := create.call is zlib.GzipDecoder
    damaged := compressed.copy
    damaged[is-gzip ? 10 : 2] = 0xff
    expect-equals #[] (expect-error "Corrupt data" create.call damaged --chunk-size=chunk-size)

    // Damaged checksum. All data arrives first.
    damaged = compressed.copy
    damaged[damaged.size - (is-gzip ? 8 : 4)] ^= 1
    expect-equals data (expect-error "Checksum mismatch" create.call damaged --chunk-size=chunk-size)

test-native data/ByteArray compressed/ByteArray:
  [100, compressed.size].do: | chunk-size/int |
    damaged := compressed.copy
    damaged[1] ^= 1
    expect-equals #[] (expect-error "INVALID_ARGUMENT" zlib.Decoder damaged --chunk-size=chunk-size)

    damaged = compressed.copy
    damaged[damaged.size - 1] ^= 1
    expect-equals data (expect-error "INVALID_ARGUMENT" zlib.Decoder damaged --chunk-size=chunk-size)

  // The writer closes the decoder when it fails.
  decoder := zlib.Decoder
  task::
    catch:
      try:
        decoder.out.write #[0xff, 0xff, 0xff, 0xff]
      finally:
        decoder.out.close
  with-timeout --ms=10_000:
    expect-throw "INVALID_ARGUMENT": decoder.in.read

class FlakyHistory extends zlib.BufferingHistory_:
  calls := 0
  fail-in-record/bool

  constructor --.fail-in-record:

  look-back distance/int [block]:
    if not fail-in-record and calls++ % 2 == 1: throw DEADLINE-EXCEEDED-ERROR
    super distance block

  record result/ByteArray:
    if fail-in-record and calls++ == 3: throw DEADLINE-EXCEEDED-ERROR
    super result

/** No data may be missing after a timeout, wherever it happens. */
test-timeouts-in-history data/ByteArray compressed/ByteArray:
  history := FlakyHistory --no-fail-in-record
  backend := zlib.InflaterBackend history
  backend.write compressed
  backend.close
  result := #[]
  while true:
    chunk := null
    if (catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR): chunk = backend.read): continue
    if not chunk: break
    result += chunk
  expect history.calls > 100
  expect-equals data result

  // The result is lost if it can't be recorded. Reading must not continue after it.
  backend = zlib.InflaterBackend (FlakyHistory --fail-in-record)
  backend.write compressed
  3.repeat: backend.read
  2.repeat: expect-throw DEADLINE-EXCEEDED-ERROR: backend.read

class SlowHistory extends zlib.CopyingHistory_:
  timeouts := 3

  look-back distance/int [block]:
    if timeouts > 0:
      timeouts--
      throw DEADLINE-EXCEEDED-ERROR
    super distance block

/** A timeout while looking back isn't an error in the data. */
test-timeout-in-history data/ByteArray compressed/ByteArray:
  history := SlowHistory
  decoder := zlib.Inflater history
  task::
    decoder.out.write compressed
    decoder.out.close
  result := #[]
  timeouts := 0
  while true:
    chunk := null
    if (catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR): chunk = decoder.in.read):
      timeouts++
      continue
    if not chunk: break
    result += chunk
  expect-equals 3 timeouts
  expect-equals data result
