// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Network driver as a service for wired Ethernet on the ESP32.

See $EthernetServiceProvider for details.
*/

import esp32
import gpio
import log
import monitor
import net
import net.ethernet
import net.modules.dns as dns-module
import net.modules.udp as udp-module
import net.udp
import spi
import system

import system.api.ethernet show EthernetService
import system.api.network show NetworkService
import system.services show ServiceProvider ServiceHandler
import system.base.network show NetworkModule NetworkState NetworkResource

MAC-CHIP-ESP32    ::= 0
MAC-CHIP-W5500    ::= 1
MAC-CHIP-OPENETH  ::= 2

PHY-CHIP-NONE     ::= 0
PHY-CHIP-IP101    ::= 1
PHY-CHIP-LAN8720  ::= 2
PHY-CHIP-DP83848  ::= 3

// Keep in sync with the definitions in EthernetResourceGroup.
OWN-ADDRESS-INDEX_        ::= 0
MAIN-DNS-ADDRESS-INDEX_   ::= 1
BACKUP-DNS-ADDRESS-INDEX_ ::= 2

// Keep in sync with the definitions in ethernet_esp32.cc.
CLOCK-MODE-DEFAULT_ ::= 0
CLOCK-MODE-IN_      ::= 1
CLOCK-MODE-OUT_     ::= 2

// The private base class is used only for sharing parts of the
// construction code, so the constructors in the subclass are
// kept small without turning them into factory constructors.
abstract class EthernetServiceProviderBase_ extends ServiceProvider
    implements ServiceHandler:
  create-resource-group_/Lambda
  constructor .create-resource-group_:
    super "system/ethernet/esp32" --major=0 --minor=2
        --tags=[NetworkService.TAG-ETHERNET]
    provides NetworkService.SELECTOR
        --handler=this
        --priority=ServiceProvider.PRIORITY-PREFERRED
    provides EthernetService.SELECTOR
        --handler=this
  abstract handle index/int arguments/any --gid/int --client/int -> any

/**
Service provider for networking via the Ethernet peripheral.

This provider must be installed before Ethernet networking can be used
  on the ESP32. The provider can be installed in a separate container
  or in the same container as the application.

# Example

An example of how to install the service provider in the same
  container. This example is for the Olimex ESP32-POE board.

```
import gpio
import net.ethernet
import esp32.net.ethernet as esp32

main:
  power := gpio.Pin --output 12
  power.set 1
  provider := esp32.EthernetServiceProvider.mac-esp32
      --phy-chip=esp32.PHY-CHIP-LAN8720
      --phy-address=0
      --mac-mdc=23
      --mac-mdio=18
      --mac-clock-out=17
  provider.install
  network := ethernet.open
  try:
    use network
  finally:
    network.close
    provider.uninstall
    power.close
```

# Clock
The MAC of the ESP32 and the Ethernet PHY share a 50MHz clock (RMII). By default,
  the ESP32 expects an external clock on GPIO 0. Some boards need the ESP32 to
  generate the clock instead. For these, pass the pin of the clock as
  `--mac-clock-out` to $EthernetServiceProvider.mac-esp32. The ESP32 can output
  the clock on GPIO 0, 16, or 17.

To explicitly select an external clock (overriding a firmware default), pass
  `--mac-clock-in=0` to $EthernetServiceProvider.mac-esp32.

Without `--mac-clock-out` or `--mac-clock-in`, the firmware decides. The
  envelopes with `eth-clk-out` in their name output the clock, as they set the
  option `CONFIG_TOIT_ETHERNET_CLOCK_OUT_GPIO`. All others use an external clock
  on GPIO 0. In all cases, the selected clock GPIO is reserved while Ethernet is
  open.

# Olimex Ethernet boards
The Olimex Ethernet boards (Gateway and ESP32-POE) need the clock on
  GPIO 17 (WROOM) or GPIO 0 (WROVER). Pass `--mac-clock-out=17` or
  `--mac-clock-out=0`, or use the `esp32-eth-clk-out17` or
  `esp32-eth-clk-out0-spiram` envelope.

# Lilygo T-Internet-COM
The [Lilygo T-Internet-COM](https://lilygo.cc/products/t-internet-com) is similar
  to the Olimex board. It needs the clock on GPIO 0 and uses GPIO 4 as power pin.
  The rest is the same.
*/
class EthernetServiceProvider extends EthernetServiceProviderBase_:
  state_/NetworkState ::= NetworkState

  /**
  The $mac-chip must be one of $MAC-CHIP-ESP32 or $MAC-CHIP-OPENETH.
  The $phy-chip must be one of $PHY-CHIP-IP101, $PHY-CHIP-LAN8720, or $PHY-CHIP-DP83848.

  Deprecated. Use $EthernetServiceProvider.mac-esp32,
    $EthernetServiceProvider.mac-openeth, or $EthernetServiceProvider.w5500 instead.
  */
  // __TYPE-MIGRATION__ phy-reset: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ phy-reset: int?
  // __TYPE-MIGRATION__ mac-mdc: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-mdc: int?
  // __TYPE-MIGRATION__ mac-mdio: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-mdio: int?
  // __TYPE-MIGRATION__ mac-interrupt: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-interrupt: int?
  constructor
      --phy-chip/int
      --phy-address/int=-1
      --phy-reset/any=null
      --mac-chip/int
      --mac-mdc/any
      --mac-mdio/any
      --mac-spi-device/spi.Device?
      --mac-interrupt/any:
    if mac-chip != MAC-CHIP-ESP32 and mac-chip != MAC-CHIP-OPENETH:
      throw "unsupported mac type: $mac-chip"
    super::
      ethernet-init_
          mac-chip
          phy-chip
          phy-address
          gpio.to-pin-num_ phy-reset
          gpio.to-pin-num_ mac-mdc
          gpio.to-pin-num_ mac-mdio
          CLOCK-MODE-DEFAULT_
          -1

  /**
  The $phy-chip must be one of $PHY-CHIP-IP101, $PHY-CHIP-LAN8720, or $PHY-CHIP-DP83848.

  The $phy-reset, $mac-mdc, and $mac-mdio are GPIO numbers.

  Uses the clock configuration of the firmware. By default, it expects an
    external clock on GPIO 0. See $EthernetServiceProvider.

  Passing a $gpio.Pin is deprecated; provide the integer GPIO number instead.
    The $gpio.Pin form will be removed in a future release.
  */
  // __TYPE-MIGRATION__ phy-reset: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ phy-reset: int?
  // __TYPE-MIGRATION__ mac-mdc: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-mdc: int?
  // __TYPE-MIGRATION__ mac-mdio: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-mdio: int?
  constructor.mac-esp32
      --phy-chip/int
      --phy-address/int=-1
      --phy-reset/any=null
      --mac-mdc/any=null
      --mac-mdio/any=null:
    super::
      ethernet-init_
          MAC-CHIP-ESP32
          phy-chip
          phy-address
          gpio.to-pin-num_ phy-reset
          gpio.to-pin-num_ mac-mdc
          gpio.to-pin-num_ mac-mdio
          CLOCK-MODE-DEFAULT_
          -1

  /**
  Variant of $EthernetServiceProvider.mac-esp32 that outputs the RMII clock
    from the ESP32 on the GPIO $mac-clock-out.

  The $mac-clock-out must be 0, 16, or 17.
  */
  // __TYPE-MIGRATION__ phy-reset: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ phy-reset: int?
  // __TYPE-MIGRATION__ mac-mdc: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-mdc: int?
  // __TYPE-MIGRATION__ mac-mdio: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-mdio: int?
  constructor.mac-esp32
      --phy-chip/int
      --phy-address/int=-1
      --phy-reset/any=null
      --mac-mdc/any=null
      --mac-mdio/any=null
      --mac-clock-out/int:
    super::
      ethernet-init_
          MAC-CHIP-ESP32
          phy-chip
          phy-address
          gpio.to-pin-num_ phy-reset
          gpio.to-pin-num_ mac-mdc
          gpio.to-pin-num_ mac-mdio
          CLOCK-MODE-OUT_
          mac-clock-out

  /**
  Variant of $EthernetServiceProvider.mac-esp32 that uses an external RMII
    clock on the GPIO $mac-clock-in.

  The $mac-clock-in must be 0.

  Overrides any firmware clock-output configuration
    (`CONFIG_TOIT_ETHERNET_CLOCK_OUT_GPIO`).
  */
  // __TYPE-MIGRATION__ phy-reset: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ phy-reset: int?
  // __TYPE-MIGRATION__ mac-mdc: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-mdc: int?
  // __TYPE-MIGRATION__ mac-mdio: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ mac-mdio: int?
  constructor.mac-esp32
      --phy-chip/int
      --phy-address/int=-1
      --phy-reset/any=null
      --mac-mdc/any=null
      --mac-mdio/any=null
      --mac-clock-in/int:
    super::
      ethernet-init_
          MAC-CHIP-ESP32
          phy-chip
          phy-address
          gpio.to-pin-num_ phy-reset
          gpio.to-pin-num_ mac-mdc
          gpio.to-pin-num_ mac-mdio
          CLOCK-MODE-IN_
          mac-clock-in

  /**
  The $phy-chip must be one of $PHY-CHIP-IP101, $PHY-CHIP-LAN8720, or $PHY-CHIP-DP83848.

  The $phy-reset is a GPIO number.

  Passing a $gpio.Pin is deprecated; provide the integer GPIO number instead.
    The $gpio.Pin form will be removed in a future release.
  */
  // __TYPE-MIGRATION__ phy-reset: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ phy-reset: int?
  constructor.mac-openeth
      --phy-chip/int
      --phy-address/int=-1
      --phy-reset/any=null:
    super::
      ethernet-init_
          MAC-CHIP-OPENETH
          phy-chip
          phy-address
          gpio.to-pin-num_ phy-reset
          -1
          -1
          CLOCK-MODE-DEFAULT_
          -1

  /**
  The $cs and $interrupt are GPIO numbers.

  Passing a $gpio.Pin is deprecated; provide the integer GPIO number instead.
    The $gpio.Pin form will be removed in a future release.
  */
  // __TYPE-MIGRATION__ cs: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ cs: int
  // __TYPE-MIGRATION__ interrupt: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ interrupt: int
  constructor.w5500
      --bus/spi.Bus
      --frequency/int
      --cs/any
      --interrupt/any:
    super::
      ethernet-init-spi_
          MAC-CHIP-W5500
          bus.spi_
          frequency
          gpio.to-pin-num_ cs
          gpio.to-pin-num_ interrupt

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == NetworkService.CONNECT-INDEX:
      return connect client
    if index == NetworkService.ADDRESS-INDEX:
      network := (resource client arguments) as NetworkResource
      return address network
    if index == NetworkService.RESOLVE-INDEX:
      network := (resource client arguments[0]) as NetworkResource
      return resolve network arguments[1]
    unreachable

  connect client/int -> List:
    module := (state_.up: EthernetModule_ this create-resource-group_) as EthernetModule_
    try:
      // The link can be lost before the resource exists. The client would never
      // hear about it. Nothing yields between this check and the creation.
      if module.is-closed: throw "CONNECT_FAILED"
      resource := NetworkResource this client state_ --notifiable
      return [
        resource.serialize-for-rpc,
        NetworkService.PROXY-ADDRESS | NetworkService.PROXY-RESOLVE,
        "ethernet"
      ]
    finally: | is-exception exception |
      // If we're not returning a network resource to the client, we
      // must take care to decrement the usage count correctly.
      if is-exception:
        critical-do: state_.down

  address resource/NetworkResource -> ByteArray:
    return (state_.module as EthernetModule_).address.to-byte-array

  resolve resource/NetworkResource host/string -> List:
    return ((state_.module as EthernetModule_).resolve host).map: it.raw

  /**
  Called when the module is first opened, for example through `ethernet.open`.

  # Inheritance
  This method must be called by any subclass that overrides it.
  */
  on-module-opened module/EthernetModule_ -> none:

  /**
  Called when the module is closed, for example through `network.close`.

  # Inheritance
  This method must be called by any subclass that overrides it.
  */
  on-module-closed module/EthernetModule_ -> none:
    critical-do:
      resources-do: | resource/NetworkResource |
        if not resource.is-closed:
          resource.notify_ NetworkService.NOTIFY-CLOSED --close

class EthernetModule_ implements NetworkModule udp.Interface:
  static ETHERNET-CONNECT-TIMEOUT ::= Duration --s=10
  static ETHERNET-DHCP-TIMEOUT    ::= Duration --s=16

  static ETHERNET-CONNECTED    ::= 1 << 0
  static ETHERNET-DHCP-SUCCESS ::= 1 << 1
  static ETHERNET-DISCONNECTED ::= 1 << 2
  static ETHERNET-IP-LOST      ::= 1 << 3

  logger_/log.Logger ::= log.default.with-name "ethernet"
  service/EthernetServiceProvider

  resource-group_ := ?
  ethernet-events_/monitor.ResourceState_? := null
  ip-events_/monitor.ResourceState_? := null
  address_/net.IpAddress? := null
  // Asks the DNS servers of the network. Null if the network has none.
  dns-client_/dns-module.DnsClient? := null

  constructor .service create-resource-group/Lambda:
    resource-group_ = create-resource-group.call

  is-closed -> bool:
    return resource-group_ == null

  address -> net.IpAddress:
    if not address_: throw "NETWORK_CLOSED"
    return address_

  resolve host/string -> List:
    if is-closed: throw "NETWORK_CLOSED"
    // An explicitly set client wins. For ".local" names, pass null so
    // $dns-module.dns-lookup-multi uses the default mDNS client. Otherwise
    // use the Ethernet network's DHCP DNS servers, or fall back to
    // $dns-module.DEFAULT-CLIENT rather than another interface's DHCP client.
    client/dns-module.DnsClient? := dns-module.user-set-client_
    if not client and not (host.ends-with ".local"):
      client = dns-client_ or dns-module.DEFAULT-CLIENT
    return dns-module.dns-lookup-multi host --network=this --client=client

  // This method comes from the udp.Interface definition. It is necessary
  // to allow the DNS client to use the Ethernet when sending out requests.
  udp-open --port/int?=null -> udp.Socket:
    return udp-module.Socket this "0.0.0.0" (port ? port : 0)

  connect -> none:
    service.on-module-opened this
    ethernet-set-hostname_ resource-group_ system.hostname
    with-timeout ETHERNET-CONNECT-TIMEOUT: wait-for-connected_
    with-timeout ETHERNET-DHCP-TIMEOUT: wait-for-dhcp-ip-address_

  disconnect -> none:
    resource-group := resource-group_
    if not resource-group: return
    resource-group_ = null
    // We may be running in a canceled task, or after a timeout. Logging is an RPC
    // to a service that may be gone, so it comes last.
    try:
      critical-do --no-respect-deadline:
        if ethernet-events_:
          ethernet-events_.dispose
          ethernet-events_ = null
        if ip-events_:
          // Also ends the wait for an address.
          ip-events_.dispose
          ip-events_ = null
    finally:
      ethernet-close_ resource-group
      address_ = null
      dns-client_ = null
      service.on-module-closed this
    critical-do: logger_.debug "closed"

  wait-for-connected_ -> none:
    logger_.debug "connecting"
    resource := ethernet-connect_ resource-group_
    ethernet-events := monitor.ResourceState_ resource-group_ resource
    ethernet-events_ = ethernet-events
    state := ethernet-events.wait
    if (state & ETHERNET-DISCONNECTED) != 0 or (state & ETHERNET-CONNECTED) == 0:
      logger_.warn "connect failed"
      throw "CONNECT_FAILED"
    ethernet-events.clear-state ETHERNET-CONNECTED
    // Set the callback before logging, which can yield. Otherwise we could miss
    // that the link goes down.
    ethernet-events.set-callback:: on-ethernet-event_ it
    logger_.debug "connected"

  wait-for-dhcp-ip-address_ -> none:
    resource-group := resource-group_
    if not resource-group: throw "CONNECT_FAILED"
    resource := ethernet-setup-ip_ resource-group
    ip-events := monitor.ResourceState_ resource-group resource
    ip-events_ = ip-events
    state := ip-events.wait
    if (state & ETHERNET-IP-LOST) != 0 or (state & ETHERNET-DHCP-SUCCESS) == 0:
      throw "IP_ASSIGN_FAILED"
    // Clear the handled bit and register the callback before anything yields.
    ip-events.clear-state ETHERNET-DHCP-SUCCESS
    ip-events.set-callback:: on-ip-event_ it
    ip := ethernet-get-ip_ resource-group OWN-ADDRESS-INDEX_
    if not ip: throw "IP_ASSIGN_FAILED"
    address_ = net.IpAddress ip
    configure-dns_ resource-group
    logger_.info "network address dynamically assigned through dhcp" --tags={"ip": address_}
    if not dns-client_:
      logger_.info "dns server address not supplied by network; using fallback dns servers"

  configure-dns_ resource-group -> none:
    main-dns := ethernet-get-ip_ resource-group MAIN-DNS-ADDRESS-INDEX_
    backup-dns := ethernet-get-ip_ resource-group BACKUP-DNS-ADDRESS-INDEX_
    dns-ips := []
    if main-dns: dns-ips.add (net.IpAddress main-dns)
    if backup-dns: dns-ips.add (net.IpAddress backup-dns)
    dns-client_ = dns-ips.is-empty ? null : dns-module.DnsClient dns-ips

  on-ethernet-event_ state/int -> none:
    if (state & ETHERNET-DISCONNECTED) == 0: return
    disconnect
    logger_.info "link lost"

  on-ip-event_ state/int -> none:
    if (state & ETHERNET-IP-LOST) != 0:
      disconnect
    else if (state & ETHERNET-DHCP-SUCCESS) != 0:
      ip-events := ip-events_
      resource-group := resource-group_
      if not ip-events or not resource-group: return
      ip-events.clear-state ETHERNET-DHCP-SUCCESS
      // The server can assign different addresses when the lease is renewed.
      ip := ethernet-get-ip_ resource-group OWN-ADDRESS-INDEX_
      if ip:
        address_ = net.IpAddress ip
        configure-dns_ resource-group

ethernet-init_ mac-chip/int phy-chip/int phy-addr/int phy-reset-num/int mac-mdc-num/int mac-mdio-num/int clock-mode/int clock-pin/int:
  #primitive.ethernet.init

ethernet-init-spi_ mac-chip/int spi frequency/int cs-num/int int-num/int:
  #primitive.ethernet.init-spi

ethernet-close_ resource-group:
  #primitive.ethernet.close

ethernet-connect_ resource-group:
  #primitive.ethernet.connect

ethernet-setup-ip_ resource-group:
  #primitive.ethernet.setup-ip

ethernet-disconnect_ resource-group resource:
  #primitive.ethernet.disconnect

ethernet-get-ip_ resource-group index/int -> ByteArray?:
  #primitive.ethernet.get-ip

ethernet-set-hostname_ resource-group hostname:
  #primitive.ethernet.set-hostname
