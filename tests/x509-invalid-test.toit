// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.x509

main:
  // The error for characters that aren't allowed in base64 has a high-level
  // code (PEM) and a low-level code (base64). It must not be mistaken for a
  // failed allocation.
  exception := catch: x509.Certificate.parse """
      -----BEGIN CERTIFICATE-----
      <- insert the certificate here ->
      -----END CERTIFICATE-----
      """
  expect (exception.contains "PEM")

  exception = catch: x509.Certificate.parse """
      -----BEGIN CERTIFICATE-----
      MIIB
      -----END CERTIFICATE-----
      """
  expect (exception.contains "X509")
