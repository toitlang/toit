// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import net
import system.api.wifi show WifiServiceClient

CONFIG-SSID      /string ::= "wifi.ssid"
CONFIG-PASSWORD  /string ::= "wifi.password"

/** Enables IPv6 autoconfiguration on the Toit TCP/IP provider. */
CONFIG-IPV6      /string ::= "wifi.ipv6"

/**
The size in bytes of the largest UDP datagram that sockets receive.

Only used by the Toit TCP/IP provider, which drops larger datagrams. The default is
  1472, the largest size that fits into a single packet. The maximum is 8144.
*/
CONFIG-UDP-MAX-DATAGRAM-SIZE /string ::= "wifi.udp.max-datagram-size"
/**
The number of received UDP datagrams that can wait in each socket.

Only used by the Toit TCP/IP provider, which drops datagrams when a socket already has
  that many. The default is 4. The datagrams must also fit into
  $CONFIG-UDP-MAX-BYTES.
*/
CONFIG-UDP-MAX-DATAGRAMS /string ::= "wifi.udp.max-datagrams"
/**
The number of bytes that received UDP datagrams can use while they wait in a socket.

Only used by the Toit TCP/IP provider. The default is 4096, or
  $CONFIG-UDP-MAX-DATAGRAM-SIZE if that is more. Every socket can use that
  much of the memory of the system process.
*/
CONFIG-UDP-MAX-BYTES /string ::= "wifi.udp.max-bytes"

CONFIG-BROADCAST /string ::= "wifi.broadcast"
CONFIG-CHANNEL   /string ::= "wifi.channel"

CONFIG-SCAN-CHANNELS /string ::= "scan.channels"
CONFIG-SCAN-PASSIVE  /string ::= "scan.passive"
CONFIG-SCAN-PERIOD   /string ::= "scan.period"

SCAN-AP-SSID     /string ::= "scan.ap.ssid"
SCAN-AP-BSSID    /string ::= "scan.ap.bssid"
SCAN-AP-RSSI     /string ::= "scan.ap.rssi"
SCAN-AP-AUTHMODE /string ::= "scan.ap.authmode"
SCAN-AP-CHANNEL  /string ::= "scan.ap.channel"

WIFI-SCAN-SSID_     ::= 0
WIFI-SCAN-BSSID_    ::= 1
WIFI-SCAN-RSSI_     ::= 2
WIFI-SCAN-AUTHMODE_ ::= 3
WIFI-SCAN-CHANNEL_  ::= 4
WIFI-SCAN-ELEMENT-COUNT_ ::= 5

SCAN-TIMEOUT-MS_/int := 1000

service_/WifiServiceClient? ::= (WifiServiceClient).open
    --if-absent=: null

class AccessPoint:
  ssid/string
  bssid/ByteArray
  rssi/int
  authmode/int
  channel/int

  static WIFI-AUTHMODE-NAME_/List ::= [
    "Open",
    "WEP",
    "WPA PSK",
    "WPA2 PSK",
    "WPA/WPA2 PSK",
    "WPA2 Enterprise",
    "WPA3 PSK",
    "WPA2/WPA3 PSK",
    "WAPI PSK",
  ]

  constructor --.ssid/string --.bssid/ByteArray --.rssi/int --.authmode/int --.channel/int:

  authmode-name -> string:
    if authmode < 0 or authmode >= WIFI-AUTHMODE-NAME_.size:
      return "Undefined"
    return WIFI-AUTHMODE-NAME_[authmode]

  bssid-name -> string:
    return (List bssid.size: "$(%02x bssid[it])").join ":"

class Client extends net.Client:
  constructor client/WifiServiceClient --name/string? connection/List:
    super client --name=name connection

  /**
  Returns information about the access point this $Client is currently
    connected to.

  Throws an exception if this network isn't currently connected to an
    access point.
  */
  access-point -> AccessPoint:
    info := (client_ as WifiServiceClient).ap-info handle_
    return AccessPoint
        --ssid=info[WIFI-SCAN-SSID_]
        --bssid=info[WIFI-SCAN-BSSID_]
        --rssi=info[WIFI-SCAN-RSSI_]
        --authmode=info[WIFI-SCAN-AUTHMODE_]
        --channel=info[WIFI-SCAN-CHANNEL_]

  /**
  Returns the signal strength of the current access point association
    as a float in the range [0..1].

  Throws an exception if this network isn't currently connected to an
    access point.
  */
  signal-strength -> float:
    info := (client_ as WifiServiceClient).ap-info handle_
    rssi := info[WIFI-SCAN-RSSI_]
    // RSSI is usually in the range [-100..-35].
    rssi = min 65 (max 0 rssi + 100)
    return rssi / 65.0

open --ssid/string --password/string -> Client
    --ipv6/bool=false
    --name/string?=null
    --save/bool=false:
  return open --name=name --save=save {
    CONFIG-SSID: ssid,
    CONFIG-IPV6: ipv6,
    CONFIG-PASSWORD: password,
  }

open config/Map? -> Client
    --name/string?=null
    --save/bool=false:
  service := service_
  if not service: throw "WiFi unavailable"
  connection := service.connect config
  if save: service.configure config
  return Client service --name=name connection

/**
Establishes a soft AP with the given $ssid and $password credentials.

If the $password is the empty string, the AP will be open.

On ESP32 firmware using the Toit TCP/IP stack, a station and a soft AP
  can run at the same time. They share one radio, so the station's network
  determines the channel while it is associated. Use the returned client
  to open sockets on the AP's network.
*/
establish --ssid/string --password/string -> Client
    --ipv6/bool=false
    --name/string?=null
    --broadcast/bool=true
    --channel/int=1:
  return establish --name=name {
    CONFIG-SSID: ssid,
    CONFIG-IPV6: ipv6,
    CONFIG-PASSWORD: password,
    CONFIG-BROADCAST: broadcast,
    CONFIG-CHANNEL: channel,
  }

/**
Variant of $(establish --ssid --password) that takes a configuration
  map instead of individual arguments.
*/
establish config/Map? -> Client
    --name/string?=null:
  service := service_
  if not service: throw "WiFi unavailable"
  return Client service --name=name (service.establish config)

/**
Scans the given $channels for access points and returns a list of
  the found access points.

The $channels must be a byte-array, where each byte represents a
  channel number. Channels must be in the range 1-14.

Returns a list of $AccessPoint objects.
*/
scan channels/ByteArray --passive/bool=false --period-per-channel-ms/int=SCAN-TIMEOUT-MS_ -> List:
  if channels.size < 1: throw "Channels are unspecified"

  service := service_
  if not service: throw "WiFi unavailable"

  config ::= {
    CONFIG-SCAN-PASSIVE: passive,
    CONFIG-SCAN-CHANNELS: channels,
    CONFIG-SCAN-PERIOD: period-per-channel-ms,
  }

  data-list := service.scan config
  ap-count := data-list.size / WIFI-SCAN-ELEMENT-COUNT_
  return List ap-count:
    offset := it * WIFI-SCAN-ELEMENT-COUNT_
    AccessPoint
        --ssid=data-list[offset + WIFI-SCAN-SSID_]
        --bssid=data-list[offset + WIFI-SCAN-BSSID_]
        --rssi=data-list[offset + WIFI-SCAN-RSSI_]
        --authmode=data-list[offset + WIFI-SCAN-AUTHMODE_]
        --channel=data-list[offset + WIFI-SCAN-CHANNEL_]

/**
Configure the WiFi service to connect using the given $ssid and
  $password credentials by default.

The new defaults will take effect on the next call to $open that
  where no configuration is explicitly provided.

Use $(open --ssid --password --save) to configure the WiFi
  service only after verifying that connecting succeeds.
*/
configure --ssid/string --password/string --ipv6/bool=false -> none:
  configure {
    CONFIG-SSID: ssid,
    CONFIG-IPV6: ipv6,
    CONFIG-PASSWORD: password,
  }

/**
Configure the WiFi service's default way of connecting to
  an access point. The $config contains entries for the
  credentials such as ssid and password.

The new defaults will take effect on the next call to $open that
  where no configuration is explicitly provided.

Use $(configure --reset) to reset the stored configuration.
*/
configure config/Map -> none:
  service := service_
  if not service: throw "WiFi unavailable"
  service.configure config

/**
Reset the stored WiFi configuration and go back to using
  the WiFi credentials embedded in the firmware image.
*/
configure --reset/True -> none:
  service := service_
  if not service: throw "WiFi unavailable"
  service.configure null
