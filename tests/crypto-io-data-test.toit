// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.aes show *
import crypto.chacha20 show *
import crypto.hmac show *
import expect show *

import .io-utils

main:
  test-hmac
  test-authenticated-data

test-hmac:
  ["", "secret", "sæcret", "long" * 50].do: | key/string |
    [
      :: | k | hmac-sha224 --key=k "data",
      :: | k | hmac-sha256 --key=k "data",
      :: | k | hmac-sha384 --key=k "data",
      :: | k | hmac-sha512 --key=k "data",
    ].do: | compute/Lambda |
      expected := compute.call key
      bytes := key.to-byte-array
      expect-equals expected (compute.call bytes)
      expect-equals expected (compute.call (FakeData key))
      // The key isn't changed.
      expect-equals key bytes.to-string

test-authenticated-data:
  key := ByteArray 32: it
  nonce := ByteArray 12: it
  [
    [:: AesGcm.encryptor key nonce, :: AesGcm.decryptor key nonce],
    [:: ChaCha20Poly1305.encryptor key nonce, :: ChaCha20Poly1305.decryptor key nonce],
  ].do: | creators/List |
    ["", "header", "long" * 50].do: | data/string |
      encrypted := creators[0].call.encrypt "plain text" --authenticated-data=data
      [data, data.to-byte-array, FakeData data].do:
        expect-equals encrypted
            creators[0].call.encrypt "plain text" --authenticated-data=it
        expect-equals "plain text"
            (creators[1].call.decrypt encrypted --authenticated-data=it).to-string

        encryptor := creators[0].call
        encryptor.start --authenticated-data=it
        parts := (encryptor.add "plain text".to-byte-array).copy
        parts += encryptor.finish
        expect-equals encrypted parts
      expect-throw "INVALID_SIGNATURE":
        creators[1].call.decrypt encrypted --authenticated-data=(FakeData "other")
