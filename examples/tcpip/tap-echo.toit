// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

/**
Runs the Toit TCP/IP stack on a Linux TAP device and serves a TCP echo.

Set up the device first:

```
sudo ip tuntap add dev toit0 mode tap user $USER
sudo ip addr add 10.0.0.1/24 dev toit0
sudo ip link set toit0 up
```

Then run this program and connect with `nc 10.0.0.2 7`.
*/

import net.tcpip show TapLink StackNetwork InterfaceConfig

main:
  link := TapLink "toit0"
  network := StackNetwork "tap" link
      (InterfaceConfig #[0x02, 0x00, 0x00, 0x00, 0x00, 0x02] #[10, 0, 0, 2] --mtu=link.mtu)
  server := network.tcp-listen 7
  print "echo server on 10.0.0.2:7"
  while true:
    socket := server.accept
    task::
      while data := socket.in.read:
        socket.out.write data
      socket.close
