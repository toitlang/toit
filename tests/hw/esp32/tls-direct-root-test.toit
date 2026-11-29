// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a server certificate signed directly by a trusted root verifies
  with an ECDHE-ECDSA cipher suite.

With CONFIG_MBEDTLS_DYNAMIC_BUFFER, ESP-IDF's mbedtls_ssl_setup left the
  restart context of the handshake zeroed, and in TLS 1.2 with an ECDHE-ECDSA
  cipher suite the first search for the certificate's parent then skipped the
  trusted roots: the handshake failed with "Unknown root certificate ...
  NOT_TRUSTED". Chains with an intermediate certificate were not affected.

No network: the client gets a recorded first flight of a server (ServerHello,
  Certificate, ServerKeyExchange, ServerHelloDone; TLS 1.2,
  ECDHE-ECDSA-CHACHA20-POLY1305) with the "localhost" certificate signed by
  the Toitware test CA (secp384r1), from tests/tls-no-net-test.toit. The
  recording answered another ClientHello, so the handshake can't complete:
  with the right root it must fail after the certificate was accepted (at the
  ServerKeyExchange's signature), not with a certificate error. With another
  root it must fail with a certificate error.

Runs on board1 (and on the host).
*/

import encoding.base64
import expect show *
import io
import net.x509
import tls

import .test

main:
  run-test: test

test:
  error := handshake-error [x509.Certificate.parse ROOT]
  print "With the root: $error"
  expect-not (is-certificate-error error)

  // The leaf itself is not a root of the chain.
  error = handshake-error [x509.Certificate.parse LEAF]
  print "Without the root: $error"
  expect (is-certificate-error error)

is-certificate-error error/string -> bool:
  return (error.contains "NOT_TRUSTED") or (error.contains "Unknown root")

handshake-error roots/List -> string:
  session := tls.Session.client (FlightReader) (DiscardingWriter)
      --server-name="localhost"
      --root-certificates=roots
  exception := catch: session.handshake
  expect-not-null exception
  return "$exception".replace --all "\n" " / "

class FlightReader extends io.CloseableReader:
  done_/bool := false

  read_ -> ByteArray?:
    if done_: return null
    done_ = true
    return base64.decode (FLIGHT.replace --all "\n" "")

  close_:

class DiscardingWriter extends io.CloseableWriter:
  try-write_ data/io.Data from/int to/int -> int:
    return to - from

  close_:

// The first flight of a TLS 1.2 server with the LEAF certificate.
FLIGHT ::= """
FgMDAFsCAABXAwNrDKhbeCgnGRtud7b0LU85h13LTx+50OsqahpWSzS8qyBAF6A3
rOMZ9va6QAK6EiUxczmRTRy3B8TN1V98OUArPMypAAAP/wEAAQAAFwAAAAsAAgEA
FgMDAkALAAI8AAI5AAI2MIICMjCCAbegAwIBAgIRANI/YAhp/9uzAt8d+5DRE3ow
CgYIKoZIzj0EAwIwVzELMAkGA1UEBhMCREsxETAPBgNVBAoMCFRvaXR3YXJlMRUw
EwYDVQQLDAxUZXN0IFJvb3QgQ0ExHjAcBgNVBAMMFVRvaXR3YXJlIFRlc3QgUm9v
dCBDQTAeFw0yMTEwMDYxMzIyMTFaFw00NjEwMjUxMzIyMTFaMDsxCzAJBgNVBAYT
AkRLMRgwFgYDVQQKDA9Mb2NhbGhvc3QgT3duZXIxEjAQBgNVBAMMCWxvY2FsaG9z
dDB2MBAGByqGSM49AgEGBSuBBAAiA2IABBB23lxavbPvx2/wHsBsbj/Iwj6Oa8qn
S0zwMKwoUD4jqaVSw+zRr+6OpfjtZwmxJyM23dGmaF6uu7lQecxHOPnfnZOATWWG
Z0RlypeJOFWso4RmDYvGz9K1i6CzfFXKTaNjMGEwCQYDVR0TBAIwADAdBgNVHQ4E
FgQUYbBQbTUo1O4gcOr6gpOyIMaujnswHwYDVR0jBBgwFoAUswPsq/UZFMf8Z9Tp
XfLIvIvit+IwFAYDVR0RBA0wC4IJbG9jYWxob3N0MAoGCCqGSM49BAMCA2kAMGYC
MQDkofJBA00OhUecSsjSUq88oqpJB5hc2gYPIn6ClkJ/0fSfdwnW79nsXR88TgmQ
pVMCMQDbDPzSj97e3ir0Ov8WPwNpToYAlB6wWUXbamEINGfq2GPwg+8PECg3gJbZ
/Im4VcoWAwMAlAwAAJADAB0gfzYuVF/T9sQzRiTdnA/9MTLj3MOIDWHcOkueLC5N
6zUGAwBoMGYCMQCZhDdxrDqhDcCJQu1bEps0wCEUPknxo+VtlXNsBkVsnKyT3iij
Ojrijm0BowawkPsCMQDCLWoIWYkabfRDeqTzZsKL0Is0hGGNrPDeT/uLFcPrQXDc
T2hNeqM9kDv7YFWRwCQWAwMABA4AAAA="""

// Trusted test CA root (from tests/tls-no-net-test.toit). Uses the secp384r1
// curve.
ROOT ::= """
-----BEGIN CERTIFICATE-----
MIICQjCCAcigAwIBAgIUDdyhQ31l1+iRSq4QLmK+YLru/jswCgYIKoZIzj0EAwIw
VzELMAkGA1UEBhMCREsxETAPBgNVBAoMCFRvaXR3YXJlMRUwEwYDVQQLDAxUZXN0
IFJvb3QgQ0ExHjAcBgNVBAMMFVRvaXR3YXJlIFRlc3QgUm9vdCBDQTAgFw0yMTEw
MDYxMzIyMTFaGA8yMjIxMDgxOTEzMjIxMVowVzELMAkGA1UEBhMCREsxETAPBgNV
BAoMCFRvaXR3YXJlMRUwEwYDVQQLDAxUZXN0IFJvb3QgQ0ExHjAcBgNVBAMMFVRv
aXR3YXJlIFRlc3QgUm9vdCBDQTB2MBAGByqGSM49AgEGBSuBBAAiA2IABIvCQ6eF
SWk5aM7nhl5TFU2mMSIZHUBxwuhCYMWO+tdZdGAYfkBX+8uhRwcTJTugh8Duexer
ItU32QrlHg+doIBrxbSLL+B1yHAAa0Q9UN/zKGyr58ANCKrN55x0aclpWqNTMFEw
HQYDVR0OBBYEFLMD7Kv1GRTH/GfU6V3yyLyL4rfiMB8GA1UdIwQYMBaAFLMD7Kv1
GRTH/GfU6V3yyLyL4rfiMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDaAAw
ZQIwd6IXFPhbZEq4K9n4FpBpUjBB+6JRZwBpUtOYlufKawQv06jLdBp+hVJGx8Hc
nbfZAjEAhm5O1+WZUYXNXxgUO1LTzdo3ceNIW0nOrU6VYg6c5olPojD8tlbBISvO
HtNDoMEE
-----END CERTIFICATE-----"""

// The "localhost" certificate signed directly by $ROOT (from
// tests/tls-no-net-test.toit). Uses the secp384r1 curve.
LEAF ::= """
-----BEGIN CERTIFICATE-----
MIICMjCCAbegAwIBAgIRANI/YAhp/9uzAt8d+5DRE3owCgYIKoZIzj0EAwIwVzEL
MAkGA1UEBhMCREsxETAPBgNVBAoMCFRvaXR3YXJlMRUwEwYDVQQLDAxUZXN0IFJv
b3QgQ0ExHjAcBgNVBAMMFVRvaXR3YXJlIFRlc3QgUm9vdCBDQTAeFw0yMTEwMDYx
MzIyMTFaFw00NjEwMjUxMzIyMTFaMDsxCzAJBgNVBAYTAkRLMRgwFgYDVQQKDA9M
b2NhbGhvc3QgT3duZXIxEjAQBgNVBAMMCWxvY2FsaG9zdDB2MBAGByqGSM49AgEG
BSuBBAAiA2IABBB23lxavbPvx2/wHsBsbj/Iwj6Oa8qnS0zwMKwoUD4jqaVSw+zR
r+6OpfjtZwmxJyM23dGmaF6uu7lQecxHOPnfnZOATWWGZ0RlypeJOFWso4RmDYvG
z9K1i6CzfFXKTaNjMGEwCQYDVR0TBAIwADAdBgNVHQ4EFgQUYbBQbTUo1O4gcOr6
gpOyIMaujnswHwYDVR0jBBgwFoAUswPsq/UZFMf8Z9TpXfLIvIvit+IwFAYDVR0R
BA0wC4IJbG9jYWxob3N0MAoGCCqGSM49BAMCA2kAMGYCMQDkofJBA00OhUecSsjS
Uq88oqpJB5hc2gYPIn6ClkJ/0fSfdwnW79nsXR88TgmQpVMCMQDbDPzSj97e3ir0
Ov8WPwNpToYAlB6wWUXbamEINGfq2GPwg+8PECg3gJbZ/Im4Vco=
-----END CERTIFICATE-----"""
