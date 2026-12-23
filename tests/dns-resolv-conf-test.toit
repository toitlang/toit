// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.modules.dns show parse-resolv-conf_

main:
  expect-equals [] (parse-resolv-conf_ "")
  expect-equals ["10.0.0.1", "10.0.0.2"]
      parse-resolv-conf_ "nameserver 10.0.0.1\nnameserver 10.0.0.2\n"
  // Tabs are allowed as separator.
  expect-equals ["10.0.0.1", "10.0.0.2"]
      parse-resolv-conf_ "nameserver\t10.0.0.1\nnameserver \t 10.0.0.2\t# Comment.\r\n"
  // Only IPv4 servers are supported.
  expect-equals []
      parse-resolv-conf_ "# nameserver 10.0.0.1\nnameserver fe80::1\nsearch local\n"
