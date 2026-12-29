// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests pure IoT standard-library modules (`math`, `encoding.base64`,
// `crypto.sha256`, `crypto.sha`, `crypto.sha1`, `crypto.hmac`) and safe copied
// `system.assets` inside untrusted sandboxes, including isolation of flash
// asset bytes when the sandbox mutates its decoded asset ByteArray.

import crypto.hmac
import crypto.sha
import crypto.sha1
import crypto.sha256
import encoding.base64
import encoding.hex
import expect show *
import host.file
import math
import system
import system.assets
import .sandbox-util show *

ASSET-PROGRAM ::= """
import crypto.hmac
import crypto.sha
import crypto.sha1
import crypto.sha256
import encoding.base64
import encoding.hex
import expect show *
import math
import system.assets

main:
  // 1. Transcendental & power math.
  expect ((math.sin (math.PI / 6.0)) - 0.5).abs < 1e-12
  expect ((math.cos (math.PI / 3.0)) - 0.5).abs < 1e-12
  expect ((math.tan (math.PI / 4.0)) - 1.0).abs < 1e-12
  expect ((math.asin 0.5) - (math.PI / 6.0)).abs < 1e-12
  expect ((math.acos 0.5) - (math.PI / 3.0)).abs < 1e-12
  expect ((math.atan 1.0) - (math.PI / 4.0)).abs < 1e-12
  expect ((math.atan2 1.0 1.0) - (math.PI / 4.0)).abs < 1e-12
  expect ((math.sinh 0.0)).abs < 1e-12
  expect ((math.cosh 0.0) - 1.0).abs < 1e-12
  expect ((math.tanh 0.0)).abs < 1e-12
  expect-equals 12.0 (math.sqrt 144)
  expect-equals 81.0 (math.pow 3 4)
  expect ((math.log (math.exp 2.5)) - 2.5).abs < 1e-12

  // 2. Base64 & Base64URL + error parity.
  expect-equals "fn5+fn4=" (base64.encode "~~~~~")
  expect-equals "fn5-fn4" (base64.encode "~~~~~" --url-mode)
  expect-equals "~~~~~" (base64.decode "fn5+fn4=").to-string
  expect-equals "~~~~~" (base64.decode "fn5-fn4" --url-mode).to-string
  expect-throw "OUT_OF_RANGE": base64.decode "AAa="
  expect-throw "OUT_OF_RANGE": base64.decode "fn5-fn4=" --url-mode

  // 3. SHA-256, SHA-224, SHA-1 (streaming + clone + ALREADY_CLOSED) & HMAC.
  expect-equals "dffd6021bb2bd5b0af676290809ec3a53191dd81c7f70a4b28688a362182986f"
      (hex.encode (sha256.sha256 "Hello, World!"))
  expect-equals "0a0a9f2a6772942557ab5355d76af442f8f65e01"
      (hex.encode (sha1.sha1 "Hello, World!"))
  expect-equals "d14a028c2a3a2bc9476102bb288234c415a2b01f828ea62ac5b3e42f"
      (hex.encode (sha.sha224 ""))

  h := sha256.Sha256
  h.add "Hello, "
  h2 := h.clone
  h.add "World!"
  h2.add "World!"
  d1 := h.get
  d2 := h2.get
  expect-equals d1 d2
  expect-throw "ALREADY_CLOSED": h.get

  // RFC 4231 / RFC 2202 HMAC-SHA256, HMAC-SHA224, and HMAC-SHA1 ("Jefe").
  expect-equals "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
      (hex.encode (hmac.hmac-sha256 --key="Jefe" "what do ya want for nothing?"))
  expect-equals "a30e01098bc6dbbf45690f3a7e9e6d0f8bbea2a39e6148008fd05e44"
      (hex.encode (hmac.hmac-sha224 --key="Jefe" "what do ya want for nothing?"))
  expect-equals "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79"
      (hex.encode (hmac.hmac-sha1 --key="Jefe" "what do ya want for nothing?"))

  // 4. Safe copied system.assets: mutating the decoded ByteArray must NOT
  // corrupt subsequent decodes or flash memory.
  first := assets.decode
  payload /ByteArray := first["config"]
  expect-equals "sensor-v1" payload.to-string
  payload[0] = 'X'
  expect-equals "Xensor-v1" payload.to-string

  second := assets.decode
  expect-equals "sensor-v1" (second["config"] as ByteArray).to-string
  print "stdlib-iot-ok"
"""

main args:
  run := args[0]
  compiler := args[1]
  sdk := compiler[..compiler.size - "/lib/toit/bin/toit.compile".size]
  toit := "$sdk/bin/toit"
  bits := system.BITS-PER-WORD

  // Verify trusted C++ paths agree with the RFC vectors too.
  expect-equals "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
      (hex.encode (hmac.hmac-sha256 --key="Jefe" "what do ya want for nothing?"))
  expect-equals "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79"
      (hex.encode (hmac.hmac-sha1 --key="Jefe" "what do ya want for nothing?"))
  expect-equals "fn5+fn4=" (base64.encode "~~~~~")
  expect-equals 12.0 (math.sqrt 144)

  with-tmp-directory: | dir |
    flash := "$dir/flash.registry"
    environment := {"TOIT_FLASH_REGISTRY_FILE": flash}
    installer := "tests/sandbox/install-verdict-installer.toit"

    assets-path := "$dir/app.assets"
    encoded-assets := assets.encode {"config": "sensor-v1".to-byte-array}
    file.write-contents encoded-assets --path=assets-path

    write-file "$dir/app.toit" ASSET-PROGRAM
    snapshot := "$dir/app.snapshot"
    compile-snapshot compiler "$dir/app.toit" snapshot --untrusted
    image := "$dir/app.image"
    res := run-process [
      toit, "tool", "snapshot-to-image", "--untrusted",
      "--format=binary", "-m$bits",
      "--assets=$assets-path",
      "-o", image, snapshot,
    ]
    if res.exit-code != 0: throw "snapshot-to-image failed: $res.output"

    result := run-process ["setarch", "-R", run, installer, "install", image] --environment=environment --timeout-ms=120_000
    print result.output
    expect-equals 0 result.exit-code
    expect (result.output.contains "stdlib-iot-ok")
    expect (result.output.contains "exit: 0")
    id := (result.output.split "id: ")[1].trim[..36]

    // Re-run from flash in a fresh VM process to ensure flash bytes were untouched.
    result = run-process ["setarch", "-R", run, installer, "start", id] --environment=environment --timeout-ms=60_000
    print result.output
    expect-equals 0 result.exit-code
    expect (result.output.contains "stdlib-iot-ok")
    expect (result.output.contains "exit: 0")
