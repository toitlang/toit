// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io
import monitor show ResourceState_ Mutex

import .reactor-link show ReactorLink LinkEvent
import .reactor-wakeup show ReactorWakeup_

// Keep in sync with the native RawWifiState enum.
RAW-WIFI-DATA_ ::= 1 << 0
RAW-WIFI-LINK_ ::= 1 << 1
RAW-WIFI-ERROR_ ::= 1 << 2
RAW-WIFI-SCAN_ ::= 1 << 3

/** Native receive and transmit counters of a $RawWifiLink. */
class RawWifiStatistics:
  received-frames/int
  received-bytes/int
  full-drops/int
  oversized-drops/int
  transmitted-frames/int
  transmit-errors/int
  event-drops/int
  /** Times a transmit waited for a driver buffer. */
  transmit-waits/int
  /** Total and maximum time spent handing frames to the driver. */
  transmit-us/int
  transmit-max-us/int

  constructor values/List:
    received-frames = values[0]
    received-bytes = values[1]
    full-drops = values[2]
    oversized-drops = values[3]
    transmitted-frames = values[4]
    transmit-errors = values[5]
    event-drops = values[6]
    transmit-waits = values[7]
    transmit-us = values[8]
    transmit-max-us = values[9]

  stringify -> string:
    return "rx=$received-frames/$received-bytes drops=$full-drops/$oversized-drops/$event-drops tx=$transmitted-frames err=$transmit-errors waits=$transmit-waits tx-us=$transmit-us tx-max=$transmit-max-us"

/**
An ESP32 Wi-Fi radio exposed as an Ethernet frame link.

The native driver moves frames and reports link transitions. A station
  reconnects with exponential backoff after a disconnect. A station link,
  a SoftAP link and ESP-NOW can share the radio on one channel. Each link
  has its own MAC address, receive queue and connection state.
*/
class RawWifiLink extends ReactorLink:
  static RETRY-MINIMUM-MS_ ::= 1000
  static RETRY-MAXIMUM-MS_ ::= 30_000
  /** How long a transmit may wait for a free driver buffer. */
  static TRANSMIT-WAIT-MS_ ::= 20

  resource_/ByteArray? := null
  state_/ResourceState_? := null
  wakeup_/ReactorWakeup_? := null
  mac_/ByteArray := #[]
  mtu_/int := 0
  observed-generation_/int := -1
  retry-deadline-us_/int? := null
  retry-ms_/int := RETRY-MINIMUM-MS_
  ipv4-ready-generation_/int? := null
  scan-lock_/Mutex := Mutex
  frame-event_/LinkEvent
  connected_/bool := false
  // Watchdog: the driver has been seen to stop delivering frames without
  // reporting a disconnect; transmitting for this long without receiving
  // anything forces a reassociation.
  static WATCHDOG-US_ ::= 30_000_000
  static WATCHDOG-TRANSMITS_ ::= 8
  last-frame-us_/int := 0
  transmits-since-frame_/int := 0
  /** Whether this link is an access point. */
  ap/bool
  /** Whether this link only scans and never associates. */
  scan-only/bool

  /**
  Starts a station or access point named $ssid.

  An empty $ssid with $scan-only starts the radio in station mode without
    associating. An empty $password selects an open network; otherwise WPA2.
    For a station, a $password with 64 hexadecimal digits is the key itself.
    $frame-capacity bounds each received frame and $receive-queue-size the
    number of frames buffered by the driver.
  */
  constructor ssid/io.Data
      --password/string=""
      --.ap=false
      --broadcast/bool=true
      --.scan-only=false
      --channel/int=0
      --frame-capacity/int=1536
      --receive-queue-size/int=12
      --power-save/bool=true:
    if scan-only and (ap or ssid.byte-size != 0): throw "INVALID_ARGUMENT"
    if not scan-only and not 0 < ssid.byte-size <= 32: throw "INVALID_ARGUMENT"
    if ap and channel == 0: channel = 6
    frame-event_ = LinkEvent LinkEvent.FRAME null 0 false 0 0
    group := raw-wifi-resource-group_
    opened := raw-wifi-open_ group ap (ByteArray.from ssid) password channel \
        frame-capacity receive-queue-size broadcast power-save
    try:
      resource_ = opened[0]
      mac_ = opened[1]
      mtu_ = opened[2]
      state_ = ResourceState_ group opened[0]
      add-finalizer this:: close
    finally: | is-exception _ |
      if is-exception:
        critical-do --respect-deadline=false:
          if state_: close
          else: raw-wifi-close_ group opened[0]

  /** The six-byte MAC address of the radio. */
  mac -> ByteArray: return mac_

  /** The IP payload MTU. */
  mtu -> int: return mtu_

  is-closed -> bool: return resource_ == null

  close -> none:
    resource := resource_
    state := state_
    if not resource or not state: return
    critical-do --respect-deadline=false:
      resource_ = null
      state_ = null
      remove-finalizer this
      if wakeup_: wakeup_.signal
      wakeup_ = null
      try:
        state.dispose
      finally:
        raw-wifi-close_ raw-wifi-resource-group_ resource

  attach-wakeup wakeup/ReactorWakeup_ -> none:
    state := state_
    if not state: throw "LINK_CLOSED"
    if wakeup_: throw "LINK_ALREADY_OWNED"
    wakeup_ = wakeup
    observed-generation_ = -1
    state.set-callback:: wakeup.signal

  detach-wakeup wakeup/ReactorWakeup_ -> none:
    if not wakeup_ or not identical wakeup_ wakeup: return
    wakeup_ = null
    state := state_
    if state: state.set-callback:: null

  next-deadline -> int?:
    if not watchdog-armed_: return retry-deadline-us_
    watchdog := last-frame-us_ + WATCHDOG-US_
    retry := retry-deadline-us_
    return (retry and retry < watchdog) ? retry : watchdog

  watchdog-armed_ -> bool:
    return connected_ and not ap and transmits-since-frame_ >= WATCHDOG-TRANSMITS_

  /** Whether the station is associated or the access point has a client. */
  is-connected -> bool:
    resource := resource_
    if not resource: return false
    return (raw-wifi-status_ resource)[0]

  /**
  Returns the next frame or link event, or null when nothing is pending.

  A link-state event is produced whenever the driver's association
    generation changed since the last poll; the first poll after attaching
    always reports the current state.
  */
  poll-event -> LinkEvent?:
    resource := resource_
    state := state_
    if not resource or not state: return null
    // The scan task owns the scan bit, even while the reactor is running.
    bits := state.state & (RAW-WIFI-DATA_ | RAW-WIFI-LINK_ | RAW-WIFI-ERROR_)
    if bits != 0: state.clear-state bits
    if observed-generation_ < 0 or (bits & (RAW-WIFI-LINK_ | RAW-WIFI-ERROR_)) != 0:
      status := raw-wifi-status_ resource
      connected_ = status[0]
      generation := status[1]
      if generation != observed-generation_:
        // The driver associates on its own at start; only a later
        // disconnect schedules a retry.
        if observed-generation_ >= 0 or connected_: update-retry_ connected_
        observed-generation_ = generation
        transmits-since-frame_ = 0
        last-frame-us_ = Time.monotonic-us
        return LinkEvent LinkEvent.LINK-STATE null 0 connected_ generation status[2]
    if retry-deadline-us_:
      now := Time.monotonic-us
      if now >= retry-deadline-us_:
        retry-deadline-us_ = null
        if not connected_ and not ap and not scan-only:
          // A rejected request (for example during a scan) is retried later.
          catch: raw-wifi-connect_ resource
          schedule-retry_ now
    now := Time.monotonic-us
    frame := raw-wifi-read_ resource observed-generation_
    if not frame:
      if watchdog-armed_ and now - last-frame-us_ >= WATCHDOG-US_:
        transmits-since-frame_ = 0
        last-frame-us_ = now
        catch: raw-wifi-reconnect_ resource
      return null
    last-frame-us_ = now
    transmits-since-frame_ = 0
    // Both the frame event and the native byte-array view are reused.
    event := frame-event_
    event.frame = frame
    event.length = frame.size
    event.connected = connected_
    event.generation = observed-generation_
    return event

  release-frame -> none:
    resource := resource_
    if resource: raw-wifi-release_ resource

  /**
  Sets the receive queue's admission limit to $count frames.

  The limit must be positive and at most the link's configured receive queue
    size. Frames already queued are retained.
  */
  set-receive-limit count/int -> none:
    resource := resource_
    if not resource: throw "LINK_CLOSED"
    raw-wifi-set-receive-limit_ resource count

  update-retry_ connected/bool -> none:
    if connected:
      retry-deadline-us_ = null
      retry-ms_ = RETRY-MINIMUM-MS_
    else if not ap and not scan-only:
      schedule-retry_ Time.monotonic-us

  schedule-retry_ now/int -> none:
    jitter := random (retry-ms_ / 4 + 1)
    retry-deadline-us_ = now + (retry-ms_ + jitter) * 1000
    retry-ms_ = min RETRY-MAXIMUM-MS_ (retry-ms_ * 2)

  try-transmit frame/ByteArray --length/int=frame.size --generation/int?=null -> bool:
    resource := resource_
    if not resource: throw "LINK_CLOSED"
    if generation == null: generation = observed-generation_
    sent := raw-wifi-write_ resource frame 0 length generation TRANSMIT-WAIT-MS_
    if sent and not ap and transmits-since-frame_ < WATCHDOG-TRANSMITS_:
      transmits-since-frame_++
    return sent

  ipv4-ready --generation/int -> none:
    if ap or scan-only: return
    resource := resource_
    if not resource: return
    if ipv4-ready-generation_ == generation: return
    if raw-wifi-ipv4-ready_ resource generation: ipv4-ready-generation_ = generation

  /** Native counters. */
  statistics -> RawWifiStatistics:
    resource := resource_
    if not resource: throw "LINK_CLOSED"
    return RawWifiStatistics (raw-wifi-stats_ resource)

  /** The associated access point as `[ssid, bssid, rssi, authmode, channel]`. */
  ap-info -> List:
    resource := resource_
    if not resource: throw "LINK_CLOSED"
    return raw-wifi-ap-info_ resource

  /**
  Scans $channels and returns a flat list of five-field records, matching the
    Wi-Fi service's scan format.
  */
  scan channels/ByteArray --passive/bool=false --period-ms/int=1000 -> List:
    if channels.is-empty or not 1 <= period-ms <= 1500: throw "INVALID_ARGUMENT"
    channels.do: if not 1 <= it <= 14: throw "INVALID_ARGUMENT"
    return scan-lock_.do:
      result := []
      channels.do: | channel/int |
        resource := resource_
        state := state_
        if not resource or not state: throw "LINK_CLOSED"
        token/int? := null
        try:
          with-timeout --ms=(period-ms + 3000):
            while not token:
              state.clear-state RAW-WIFI-SCAN_
              token = raw-wifi-scan-start_ resource channel passive period-ms
              if not token: state.wait-for-state RAW-WIFI-SCAN_
            while (raw-wifi-scan-state_ resource token) != 2:
              state.clear-state RAW-WIFI-SCAN_
              if (raw-wifi-scan-state_ resource token) == 2: break
              state.wait-for-state RAW-WIFI-SCAN_
            while record := raw-wifi-scan-read_ resource token:
              result.add-all record
        finally:
          if token: critical-do: raw-wifi-scan-cancel_ resource token
      result

raw-wifi-resource-group_ ::= raw-wifi-init_

raw-wifi-init_:
  #primitive.raw-wifi.init

raw-wifi-open_ group ap ssid password channel frame-capacity queue-size broadcast power-save:
  #primitive.raw-wifi.open

raw-wifi-close_ group resource:
  #primitive.raw-wifi.close

raw-wifi-read_ resource generation/int -> ByteArray?:
  #primitive.raw-wifi.read

raw-wifi-release_ resource -> none:
  #primitive.raw-wifi.release

raw-wifi-set-receive-limit_ resource count/int -> none:
  #primitive.raw-wifi.set-receive-limit

raw-wifi-write_ resource data from to generation wait-ms -> bool:
  #primitive.raw-wifi.write

raw-wifi-status_ resource -> List:
  #primitive.raw-wifi.status

raw-wifi-connect_ resource:
  #primitive.raw-wifi.connect

raw-wifi-ipv4-ready_ resource generation -> bool:
  #primitive.raw-wifi.ipv4-ready

raw-wifi-reconnect_ resource:
  #primitive.raw-wifi.reconnect

raw-wifi-stats_ resource -> List:
  #primitive.raw-wifi.stats

raw-wifi-ap-info_ resource -> List:
  #primitive.raw-wifi.ap-info

raw-wifi-scan-start_ resource channel passive period -> int?:
  #primitive.raw-wifi.scan-start

raw-wifi-scan-state_ resource token -> int:
  #primitive.raw-wifi.scan-state

raw-wifi-scan-read_ resource token -> List?:
  #primitive.raw-wifi.scan-read

raw-wifi-scan-cancel_ resource token:
  #primitive.raw-wifi.scan-cancel
