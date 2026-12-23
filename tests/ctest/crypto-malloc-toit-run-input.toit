// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.ec
import crypto.rsa
import expect show *
import io show LITTLE-ENDIAN
import system.external
import tls.session show tls-get-random_

EXTERNAL-ID ::= "toit.io/crypto-malloc-test"

client/external.Client ::= external.Client.open EXTERNAL-ID

/**
Makes the allocation with the given $position fail (including its retry).

Returns whether the previously requested failure happened, or null if failures
  aren't supported.
*/
fail-allocation position/int -> bool?:
  request := ByteArray 2
  LITTLE-ENDIAN.put-uint16 request 0 position
  response/ByteArray := client.request 0 request
  if response[0] == 0: return null
  return response[1] == 2

/**
Runs the $block again and again, with another failing allocation each time.

The $block must always succeed, since there is enough memory when the
  primitive is tried again.
*/
test name/string [block] -> none:
  position := 1
  while true:
    fail-allocation position
    exception := catch: block.call
    failed := fail-allocation 0
    if exception: throw "$name, allocation $position: $exception"
    // There were fewer allocations.
    if not failed: break
    // Computations on curves allocate the same things hundreds of times.
    position += max 1 (position / 16)
  // Make sure that the test tests something.
  expect position > 5

main:
  if (fail-allocation 0) == null:
    print "Can't inject allocation failures on this platform"
    return

  message := "message"

  key := ec.EcKeyPair.generate
  signature := key.sign message
  secret := key.compute-shared-secret key.public-key
  test "ec generate":
    ec.EcKeyPair.generate
  test "ec parse public":
    expect-equals key.public-key.der (ec.EcKey.parse-public key.public-key.der).der
  test "ec parse private":
    expect-equals key.private-key.der (ec.EcKey.parse-private key.private-key.der).der
  test "ec sign":
    key.sign message
  test "ec verify":
    expect (key.verify message signature)
  test "ec shared secret":
    expect-equals secret (key.compute-shared-secret key.public-key)

  rsa-key := rsa.RsaKey.generate --bits=1024
  rsa-signature := rsa-key.sign message
  encrypted := rsa-key.encrypt message.to-byte-array
  test "rsa parse public":
    expect-equals rsa-key.public-key.der (rsa.RsaKey.parse-public rsa-key.public-key.der).der
  test "rsa parse private":
    expect-equals rsa-key.private-key.der (rsa.RsaKey.parse-private rsa-key.private-key.der).der
  test "rsa sign":
    expect-equals rsa-signature (rsa-key.sign message)
  test "rsa verify":
    expect (rsa-key.verify message rsa-signature)
  test "rsa encrypt":
    rsa-key.encrypt message.to-byte-array
  test "rsa decrypt":
    expect-equals message (rsa-key.decrypt encrypted).to-string

  // The key is generated on another thread, so the VM can't just repeat the
  // computation. The program must get the right error, though.
  [1, 2, 5, 20].do: | position/int |
    fail-allocation position
    expect-throw "MALLOC_FAILED": rsa.RsaKey.generate --bits=1024
    expect (fail-allocation 0)
  rsa.RsaKey.generate --bits=1024

  // The entropy pool is protected by a lock, which must allow the allocator to
  // collect garbage. A failed allocation must not leave a broken pool behind.
  2.repeat:
    fail-allocation 1
    random-bytes := ByteArray 16
    tls-get-random_ random-bytes
    expect (fail-allocation 0)
    expect (random-bytes.any: it != 0)

  // Real errors are still reported as such.
  expect-not (key.verify "other" signature)
  expect-throw "INVALID_ARGUMENT": ec.EcKey.parse-public rsa-key.public-key.der
