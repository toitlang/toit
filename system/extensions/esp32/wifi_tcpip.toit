// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the GNU Lesser General Public License
// version 2.1, found in the LICENSE file in the repository root.

import encoding.tison
import log
import net
import net.wifi as wifi
import net.tcpip show Stack Effects RawWifiLink StackNetwork InterfaceConfig DhcpServerConfig TcpPolicy UdpReceivePolicy
import net.tcpip.network show TcpSocket_
import system
import system.assets
import system.firmware
import system.storage
import system.api.network show NetworkService
import system.api.wifi show WifiService
import system.base.network show ProxyingNetworkServiceProviderBase NetworkModule NetworkState

// Open the bucket only on the first request that needs persisted Wi-Fi settings.
bucket_/storage.Bucket ::= storage.Bucket.open --flash "toitlang.org/wifi"

/**
The Wi-Fi network provider backed by the Toit TCP/IP stack.

It serves the $WifiService and $NetworkService selectors, and proxies socket
  operations to the station and access point networks in the system process.
*/
class RawWifiServiceProvider extends ProxyingNetworkServiceProviderBase:
  static WIFI-CONFIG-STORE-KEY ::= "system/wifi"
  static CONNECT-TIMEOUT_ ::= Duration --s=24
  static DHCP-TIMEOUT_ ::= Duration --s=16
  // Match the standard ESP32 Wi-Fi provider's captive portal address.
  static AP-ADDRESS_ ::= #[200, 200, 200, 1]

  logger_/log.Logger ::= log.default.with-name "wifi"

  station-state_/NetworkState ::= NetworkState
  ap-state_/NetworkState ::= NetworkState
  memory_/WifiMemory_ ::= WifiMemory_

  constructor:
    super "system/wifi/esp32" --major=0 --minor=1
    provides NetworkService.SELECTOR --handler=this --tags=[NetworkService.TAG-WIFI]
    provides WifiService.SELECTOR --handler=this

  proxy-mask -> int:
    return NetworkService.PROXY-ADDRESS | NetworkService.PROXY-RESOLVE |
        NetworkService.PROXY-UDP | NetworkService.PROXY-TCP

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == WifiService.CONNECT-INDEX: return connect client arguments
    if index == WifiService.ESTABLISH-INDEX: return establish client arguments
    if index == WifiService.AP-INFO-INDEX:
      return ap-info (network-for client arguments)
    if index == WifiService.SCAN-INDEX: return scan arguments
    if index == WifiService.CONFIGURE-INDEX: return configure arguments
    if index == NetworkService.SOCKET-WRITE-INDEX:
      // The argument array belongs to this request and can move into the send buffer.
      socket := convert-to-socket_ client arguments[0]
      data := arguments[1]
      if socket is TcpSocket_ and data is ByteArray:
        return (socket as TcpSocket_).write-owned data
    return super index arguments --gid=gid --client=client

  connect client/int -> List: return connect client null

  connect client/int config/Map? -> List:
    effective := config or default-configuration_
    return acquire_ client (WifiConfiguration_ effective --no-ap)

  establish client/int config/Map? -> List:
    return acquire_ client (WifiConfiguration_ (config or {:}) --ap)

  default-configuration_ -> Map:
    effective := null
    catch --trace: effective = bucket_.get WIFI-CONFIG-STORE-KEY
    if not effective: effective = firmware.config["wifi"]
    if not effective:
      effective = {:}
      assets.decode.get "wifi" --if-present=: | encoded |
        catch --trace: effective = tison.decode encoded
    return effective

  configure config/Map? -> none:
    if config: bucket_[WIFI-CONFIG-STORE-KEY] = config
    else: bucket_.remove WIFI-CONFIG-STORE-KEY

  acquire_ client/int requested/WifiConfiguration_ -> List:
    state := requested.ap ? ap-state_ : station-state_
    return acquire-network client state --create=(: WifiNetworkModule_ this requested):
      | module/WifiNetworkModule_ |
      module.configuration.check-compatible requested
      module.network

  open-network configuration/WifiConfiguration_ -> net.Interface:
    radio := RawWifiLink configuration.ssid
        --password=configuration.password
        --ap=configuration.ap
        --broadcast=configuration.broadcast
        --channel=configuration.channel
        --no-power-save  // Keep the frame receive path responsive.
    network/WifiStackNetwork_? := null
    try:
      network = configuration.ap
          ? (WifiStackNetwork_.ap radio memory_ --udp-policy=configuration.udp-policy)
          : (WifiStackNetwork_.sta radio memory_ --udp-policy=configuration.udp-policy)
      memory_.attach network
      if configuration.ipv6: network.enable-ipv6
      if configuration.ap:
        // DHCP leases can outlive a station's association with the AP.
        network.start-dhcp-server --config=(DhcpServerConfig --pool-size=64)
        logger_.info "access point established" --tags={"ssid": configuration.ssid, "ip": network.address}
      else:
        logger_.debug "connecting"
        if not (network.wait-for-link --timeout=CONNECT-TIMEOUT_):
          if network.is-closed: throw "CONNECT_FAILED: link closed"
          logger_.warn "connect failed" --tags={"reason": "timeout"}
          throw "CONNECT_FAILED: timeout"
        logger_.debug "connected"
        network.start-dhcp --hostname=system.hostname
        if network.wait-for-ipv4 --timeout=DHCP-TIMEOUT_:
          logger_.info "network address dynamically assigned through dhcp" --tags={"ip": network.address}
        else if not configuration.ipv6 or network.ipv6-addresses.is-empty:
          throw "IP_ASSIGN_FAILED"
      return network
    finally: | is-exception _ |
      if is-exception:
        critical-do --respect-deadline=false:
          catch --trace:
            if network: network.close
            else: radio.close

  ap-info network/net.Interface -> List:
    radio := (network as WifiStackNetwork_).radio
    if radio.ap: throw "wifi is AP mode or not initialized"
    return convert-records_ radio.ap-info

  scan config/Map -> List:
    channels/ByteArray := config[wifi.CONFIG-SCAN-CHANNELS]
    passive/bool := config[wifi.CONFIG-SCAN-PASSIVE]
    period/int := config[wifi.CONFIG-SCAN-PERIOD]
    module := station-state_.up --if-unconnected=:
      // Scan with a temporary station that never associates, even if the AP is running.
      radio := RawWifiLink "" --scan-only --frame-capacity=64 --receive-queue-size=1
      try:
        return convert-records_ (radio.scan channels --passive=passive --period-ms=period)
      finally:
        critical-do --respect-deadline=false: radio.close
    try:
      network := (module as WifiNetworkModule_).network
      if not network or network.is-closed: throw "Network closed"
      radio := (network as WifiStackNetwork_).radio
      return convert-records_ (radio.scan channels --passive=passive --period-ms=period)
    finally:
      critical-do --respect-deadline=false: station-state_.down

  /** Converts native byte SSIDs to the strings the Wi-Fi service returns. */
  static convert-records_ records/List -> List:
    for offset := 0; offset < records.size; offset += 5:
      records[offset] = (records[offset] as ByteArray).to-string-non-throwing
    return records

/** Owns one station or AP interface for the duration of a connection. */
class WifiNetworkModule_ implements NetworkModule:
  provider_/RawWifiServiceProvider
  configuration/WifiConfiguration_
  network/net.Interface? := null

  constructor .provider_ .configuration:

  connect -> none:
    opened := provider_.open-network configuration
    network = opened
    opened.on-closed:: disconnect
    if not network: throw "Network closed"

  disconnect -> none:
    opened := network
    if not opened: return
    network = null
    provider_.close-proxied-network opened: opened.close

class WifiConfiguration_:
  ssid/string
  password/string
  ap/bool
  ipv6/bool
  channel/int
  broadcast/bool
  udp-policy/UdpReceivePolicy
  /** Whether the configuration has any UDP limits. */
  has-udp-limits/bool

  constructor config/Map --.ap:
    name := config.get wifi.CONFIG-SSID
    if not name or name.is-empty: throw "wifi ssid not provided"
    ssid = name
    ipv6 = config.get wifi.CONFIG-IPV6 --if-absent=: false
    password = config.get wifi.CONFIG-PASSWORD --if-absent=: ""
    if ap and password.size != 0 and password.size < 8:
      throw "wifi password must be at least 8 characters"
    channel = ap ? (config.get wifi.CONFIG-CHANNEL --if-absent=: 1) : 0
    if ap and not 1 <= channel <= 13: throw "wifi channel must be between 1 and 13"
    broadcast = ap ? (config.get wifi.CONFIG-BROADCAST --if-absent=: true) : true
    udp-policy = parse-udp-policy_ config
    has-udp-limits = config.contains wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE
        or config.contains wifi.CONFIG-UDP-MAX-DATAGRAMS
        or config.contains wifi.CONFIG-UDP-MAX-BYTES

  static parse-udp-policy_ config/Map -> UdpReceivePolicy:
    defaults := UdpReceivePolicy
    size := config.get wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE --if-absent=: defaults.max-datagram-size
    // The fragments of larger datagrams would be dropped.
    if not 0 < size <= UdpReceivePolicy.MAX-REASSEMBLED-SIZE:
      throw "wifi udp datagram size must be between 1 and $UdpReceivePolicy.MAX-REASSEMBLED-SIZE"
    datagrams := config.get wifi.CONFIG-UDP-MAX-DATAGRAMS --if-absent=: defaults.max-datagrams
    if datagrams <= 0: throw "wifi udp datagram count must be positive"
    bytes := config.get wifi.CONFIG-UDP-MAX-BYTES --if-absent=: max defaults.max-bytes size
    if bytes < size: throw "wifi udp bytes must not be less than the datagram size"
    return UdpReceivePolicy --max-datagram-size=size --max-datagrams=datagrams --max-bytes=bytes

  check-compatible requested/WifiConfiguration_ -> none:
    if ssid != requested.ssid or password != requested.password:
      if ap: throw "wifi already established with different credentials"
      throw "wifi already connected with different credentials"
    if requested.ipv6 and not ipv6: throw "wifi already open without IPv6"
    if requested.has-udp-limits:
      wanted := requested.udp-policy
      if wanted.max-datagram-size > udp-policy.max-datagram-size
          or wanted.max-datagrams > udp-policy.max-datagrams
          or wanted.max-bytes > udp-policy.max-bytes:
        throw "wifi already open with smaller UDP limits"
    if channel != requested.channel: throw "wifi already established on channel $channel"
    if broadcast != requested.broadcast:
      no := requested.broadcast ? "no " : ""
      throw "wifi already established with $(no)ssid broadcasting"

/** Limits for one interface. GC is shared by the whole system process. */
class WifiBudget_:
  static NORMAL ::= WifiBudget_ 5840 4 12 (32 * 1024)
  static CONSTRAINED ::= WifiBudget_ 2920 1 6 (28 * 1024)
  static CRITICAL ::= WifiBudget_ 1460 0 3 (24 * 1024)

  bytes/int
  cached/int
  frames/int
  gc-target/int

  constructor .bytes .cached .frames .gc-target:

  /** Selects a budget using separate thresholds for tightening and recovery. */
  select --free/int --largest/int -> WifiBudget_:
    if free < 32 * 1024 or largest < 16 * 1024: return CRITICAL
    if this == CRITICAL and (free < 44 * 1024 or largest < 24 * 1024): return CRITICAL
    if free < 56 * 1024 or largest < 32 * 1024: return CONSTRAINED
    if this != NORMAL and (free < 68 * 1024 or largest < 48 * 1024): return CONSTRAINED
    return NORMAL

/** Tightens on one sample and recovers after two qualifying samples. */
class WifiBudgetPolicy_:
  budget_/WifiBudget_ := WifiBudget_.NORMAL
  previous-candidate_/WifiBudget_ := WifiBudget_.NORMAL

  budget -> WifiBudget_: return budget_

  reset -> none:
    budget_ = WifiBudget_.NORMAL
    previous-candidate_ = budget_

  sample --free/int --largest/int -> WifiBudget_:
    candidate := budget_.select --free=free --largest=largest
    // On recovery, use the largest budget that both samples support.
    if candidate.bytes <= budget_.bytes or candidate.bytes <= previous-candidate_.bytes:
      budget_ = candidate
    else if previous-candidate_.bytes > budget_.bytes:
      budget_ = previous-candidate_
    previous-candidate_ = candidate
    return budget_

/** Samples once for both interfaces while either one is open. */
monitor WifiMemory_:
  networks_/List := []
  stats_/List := List system.STATS-LIST-SIZE_
  policy_/WifiBudgetPolicy_ ::= WifiBudgetPolicy_
  running_/bool := false

  attach network/WifiStackNetwork_ -> none:
    networks_.add network
    network.apply-budget policy_.budget
    if running_: return
    task --background::
      while sample:
        sleep --ms=125
    running_ = true

  detach network/WifiStackNetwork_ -> none:
    networks_.remove network
    if networks_.is-empty and policy_.budget != WifiBudget_.NORMAL:
      policy_.reset
      set-gc-target_ WifiBudget_.NORMAL.gc-target

  // Hold the monitor while applying changes so neither interface closes
  // between the radio update and the TCP update.
  sample -> bool:
    if networks_.is-empty:
      running_ = false
      return false
    system.process-stats stats_
    free := stats_[system.STATS-INDEX-SYSTEM-FREE-MEMORY]
    largest := stats_[system.STATS-INDEX-SYSTEM-LARGEST-FREE]
    previous := policy_.budget
    next := policy_.sample --free=free --largest=largest
    if next == previous: return true
    set-gc-target_ next.gc-target
    networks_.do: | network/WifiStackNetwork_ | network.apply-budget next
    // Reclaim the trimmed chunks now even if the sockets have gone idle.
    if next.bytes < previous.bytes: system.process-stats --gc stats_
    return true

/** A stack network that owns and closes its radio. */
class WifiStackNetwork_ extends StackNetwork:
  radio/RawWifiLink
  memory_/WifiMemory_

  constructor.sta .radio .memory_ --udp-policy/UdpReceivePolicy:
    super.unconfigured "wifi:sta" radio radio.mac --mtu=radio.mtu
        --tcp-policy=(TcpPolicy --transfer-reads)
        --udp-policy=udp-policy

  constructor.ap .radio .memory_ --udp-policy/UdpReceivePolicy:
    super "wifi:ap" radio (InterfaceConfig radio.mac RawWifiServiceProvider.AP-ADDRESS_ --mtu=radio.mtu)
        --tcp-policy=(TcpPolicy --transfer-reads)
        --udp-policy=udp-policy

  apply-budget budget/WifiBudget_ -> none:
    reactor_.command --if-open: | stack/Stack now/int effects/Effects |
      radio.set-receive-limit budget.frames
      stack.set-tcp-buffer-limits now effects --bytes=budget.bytes --cached-chunks=budget.cached

  close -> none:
    critical-do --respect-deadline=false:
      memory_.detach this
      try:
        super
      finally:
        radio.close
