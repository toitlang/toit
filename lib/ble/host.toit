// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io
import log
import monitor

import .adapter
import .advertisement
import .uuid
import .local
import .remote
import .v2 as v2

/**
The `ble` package on `ble.v2`.

$Adapter, $Central, $Peripheral and the remote and local attribute classes
  are implemented here on the $v2.Adapter of the same device: the BLE
  provider built into the firmware, or one installed in the process on
  Linux. Applications keep using the `ble` package's classes and never
  import this library. Differences from what the package once did on
  NimBLE: the peripheral serves as many centrals at once as the provider
  allows (two on the built-in provider) and keeps advertising while
  connected; pairing policy belongs to the provider, so the `--bonding`
  and `--secure-connections` flags are advisory; `bonded-peers` lists what
  the provider chooses to list (none by default).
*/

/**
Opens the adapter through `ble.v2`: the device's BLE provider, or one
  installed in this process (`ble.v2.linux`, `ble.v2.darwin`). Throws
  "Unsupported platform" when there is none.
*/
host-adapter_ -> Adapter:
  adapter/v2.Adapter? := null
  error := catch: adapter = v2.Adapter
  if error: throw "Unsupported platform"
  return HostAdapter_ adapter

class HostAdapter_ extends Adapter:
  adapter_/v2.Adapter
  preferred-mtu_/int := 256
  closed_/bool := false

  constructor .adapter_:
    capabilities := adapter_.capabilities
    super.host_ (AdapterMetadata.private_ "toit-host" #[] capabilities.central capabilities.peripheral null)

  is-closed -> bool: return closed_

  close -> none:
    if closed_: return
    super
    closed_ = true
    adapter_.close

  create-central_ -> Central:
    return HostCentral_ this

  create-peripheral_ bonding/bool secure-connections/bool name/string? -> Peripheral:
    return HostPeripheral_ this name

  set-preferred-mtu mtu/int:
    if not 23 <= mtu <= 517: throw "INVALID_ARGUMENT"
    preferred-mtu_ = mtu

/** The identifier of a peer: its address type, then its address (the native ESP32 shape). */
identifier_ address/v2.Address -> ByteArray:
  identifier := ByteArray 7
  identifier[0] = address.type
  identifier.replace 1 address.bytes
  return identifier

// ---------------------------------------------------------------------------
// Central role.

class HostCentral_ extends Central:
  host-adapter_/HostAdapter_
  closed_/bool := false

  constructor .host-adapter_:
    super.host_ host-adapter_

  is-closed -> bool: return closed_

  close:
    if closed_: return
    super
    closed_ = true

  connect_ identifier/any secure/bool -> RemoteDevice:
    if identifier is not ByteArray: throw "INVALID_ARGUMENT"
    bytes/ByteArray := identifier
    address/v2.Address := ?
    if bytes.size == 7:
      address = v2.Address bytes[1..] --type=bytes[0]
    else if bytes.size == 6:
      address = v2.Address bytes
    else:
      throw "INVALID_ARGUMENT"
    connection := host-adapter_.adapter_.connect address
        --mtu=host-adapter_.preferred-mtu_
        --security=(secure ? v2.SECURITY-ENCRYPTED : v2.SECURITY-NONE)
    return HostRemoteDevice_ this identifier connection

  scan_ -> none
      --interval/int
      --window/int
      --duration/Duration?
      --limited-only/bool
      --active/bool
      [block]:
    scan-interval := interval == 0 ? null : (Duration --us=interval * 625)
    scan-window := window == 0 ? null : (Duration --us=window * 625)
    host-adapter_.adapter_.scan --duration=duration --active=active --duplicates --limited=limited-only --interval=scan-interval --window=scan-window: | report/v2.ScanReport |
      address := report.address
      if not address: continue.scan true
      connectable := report.is-connectable == true
      identifier/any := identifier_ address
      block.call (RemoteScannedDevice identifier (report.rssi or 0)
          --is-connectable=connectable
          --is-scan-response=report.is-scan-response
          --address-bytes=address.bytes
          --address-type=address.type
          (AdvertisementData.raw_ report.bytes --connectable=connectable))  // @no-warn
      true

  /** The bonded peers the provider lists, as identifiers for $connect. */
  bonded-peers -> List:
    return host-adapter_.adapter_.bonded-peers.map: | peer/v2.Peer | identifier_ peer.address

class HostRemoteDevice_ extends RemoteDevice:
  connection_/v2.Connection
  closed_/bool := false

  constructor manager/HostCentral_ identifier/Object .connection_:
    super.host_ manager identifier

  is-closed -> bool: return closed_

  discover-services_ service-uuids/List -> List:
    services := connection_.discover-services (service-uuids.is-empty ? null : service-uuids)
    return services.map: | service/v2.RemoteService | HostRemoteService_ this service

  disconnect_ --force/bool -> none:
    if closed_: return
    closed_ = true
    if not force: catch: connection_.disconnect
    connection_.close

  mtu -> int: return connection_.mtu

class HostRemoteService_ extends RemoteService:
  remote_/v2.RemoteService

  constructor device/HostRemoteDevice_ .remote_:
    super.host_ device remote_.uuid

  is-closed -> bool: return device.is-closed

  discover-characteristics_ characteristic-uuids/List -> List:
    characteristics := remote_.discover-characteristics (characteristic-uuids.is-empty ? null : characteristic-uuids)
    return characteristics.map: | characteristic/v2.RemoteCharacteristic |
      HostRemoteCharacteristic_ this characteristic

class HostRemoteCharacteristic_ extends RemoteCharacteristic:
  remote_/v2.RemoteCharacteristic
  subscription_/v2.Subscription? := null
  subscription-failed_/bool := false

  constructor service/HostRemoteService_ .remote_:
    super.host_ service remote_.uuid remote_.properties

  is-closed -> bool: return service.is-closed

  close_ -> none:
    catch: set-subscription_ false
    super

  write_ value/io.Data --expects-response/bool:
    remote_.write (ByteArray.from value) --response=expects-response

  request-read_ -> ByteArray: return remote_.read

  wait-for-notification_ -> ByteArray?:
    subscription := subscription_
    if not subscription: throw "Characteristic is not subscribed"
    try:
      return subscription.receive
    finally: | is-exception exception |
      // Any other error is final for the subscription, for example an overflow.
      if is-exception and exception.value != DEADLINE-EXCEEDED-ERROR and exception.value != CANCELED-ERROR:
        subscription-failed_ = true

  set-subscription_ subscribe/bool -> none:
    if subscribe:
      if subscription_:
        if not subscription-failed_: return
        // The caller subscribes again to recover.
        set-subscription_ false
      subscription-failed_ = false
      // Notifications when the characteristic offers them, indications otherwise.
      indications := properties & CHARACTERISTIC-PROPERTY-NOTIFY == 0
      subscription_ = remote_.subscribe --queue-limit=32 --indications=indications
    else:
      subscription := subscription_
      subscription_ = null
      if subscription: subscription.close

  discover-descriptors_ -> List:
    return remote_.discover-descriptors.map: | descriptor/v2.RemoteDescriptor |
      HostRemoteDescriptor_ this descriptor

  mtu -> int: return service.device.mtu

  handle -> int: return remote_.handle

class HostRemoteDescriptor_ extends RemoteDescriptor:
  remote_/v2.RemoteDescriptor

  constructor characteristic/HostRemoteCharacteristic_ .remote_:
    super.host_ characteristic remote_.uuid

  is-closed -> bool: return characteristic.is-closed

  write_ value/io.Data --expects-response/bool:
    remote_.write (ByteArray.from value)

  request-read_ -> ByteArray: return remote_.read

  handle -> int: return remote_.handle

// ---------------------------------------------------------------------------
// Peripheral role.

class HostPeripheral_ extends Peripheral:
  host-adapter_/HostAdapter_
  name_/string?
  server_/v2.GattServer ::= v2.GattServer
  peripheral_/v2.Peripheral? := null
  broadcast_/v2.Broadcast? := null
  accepting_/Task? := null
  closed_/bool := false

  constructor .host-adapter_ .name_:
    super.host_ host-adapter_

  is-closed -> bool: return closed_

  close:
    if closed_: return
    super
    closed_ = true
    stop-advertise
    if peripheral_:
      peripheral_.close
      peripheral_ = null

  create-service_ uuid/BleUuid -> LocalService:
    return HostLocalService_ this (server_.add-service uuid)

  deploy_ -> none:
    // The provider builds the database for every central that connects;
    // nothing happens before advertising starts.

  start-advertise
      data/Advertisement
      --scan-response/Advertisement?=null
      --interval/Duration=Peripheral.DEFAULT-INTERVAL
      --connection-mode/int=BLE-CONNECT-MODE-NONE:
    if closed_: throw "BLE_CLOSED"
    if broadcast_ or accepting_: throw "Already advertising"
    if connection-mode == BLE-CONNECT-MODE-NONE:
      broadcast_ = host-adapter_.adapter_.advertise data --scan-response=scan-response --interval=interval
      return
    if connection-mode != BLE-CONNECT-MODE-UNDIRECTIONAL: throw "UNSUPPORTED"
    if not peripheral_:
      services_.do: | service/HostLocalService_ | service.build-v2_
      timeout := Duration --ms=LocalService.DEFAULT-WRITE-TIMEOUT-MS
      peripheral_ = host-adapter_.adapter_.peripheral server_ --advertisement=data --scan-response=scan-response --interval=interval --mtu=host-adapter_.preferred-mtu_ --handler-timeout=timeout
          --name=(name_ or "Toit")
    else:
      peripheral_.set-advertisement data --scan-response=scan-response
    // Report a failure to start here, where the application can see it.
    started := monitor.Latch
    // Like all of the peripheral's tasks in the background, so that
    // advertising alone does not keep the container running.
    accepting_ = task --background:: accept-connections_ started
    advertising := false
    try:
      started.get
      advertising = true
    finally:
      if not advertising: critical-do --no-respect-deadline: stop-advertise

  stop-advertise:
    if broadcast_:
      broadcast_.stop
      broadcast_ = null
    // Ending the wait for the next central stops advertising; connected
    // centrals stay connected.
    accepting := accepting_
    accepting_ = null
    if accepting and accepting != Task.current: accepting.cancel

  /**
  Accepts centrals while advertising is on; each one is served until it leaves.

  Sets $started once advertising works, or to the reason why it doesn't.
  */
  accept-connections_ started/monitor.Latch -> none:
    peripheral := peripheral_
    logged := null
    try:
      while peripheral_ == peripheral and not closed_:
        connection/v2.Connection? := null
        error := catch:
          connection = peripheral.accept_:
            if not started.has-value: started.set true
            logged = null
        if not connection:
          if error == "BLE_CLOSED": return
          if not started.has-value:
            started.set error --exception
            return
          // Advertising worked before, so try again at a gentle pace.
          if error != logged: log.warn "BLE advertising failed" --tags={"error": error}
          logged = error
          sleep --ms=250
          continue
        task --background:: watch-connection_ connection
    finally:
      critical-do --no-respect-deadline:
        if not started.has-value: started.set "BLE_ADVERTISING_STOPPED" --exception

  watch-connection_ connection/v2.Connection -> none:
    catch: connection.wait-closed
    connection.close
    services_.do: | service/HostLocalService_ | service.disconnected_ connection

  /** The handle of a server element on the first connected central, or 0. */
  handle-of_ element -> int:
    if not element: return 0
    peripheral := peripheral_
    if not peripheral: return 0
    peripheral.links_.do: | link/v2.PeripheralLink_ |
      handle := link.handle-of element
      if handle: return handle
    return 0

class HostLocalService_ extends LocalService:
  service_/v2.Service

  constructor peripheral/HostPeripheral_ .service_:
    super.host_ peripheral service_.uuid

  is-closed -> bool: return peripheral-manager.is-closed

  create-characteristic_ uuid/BleUuid properties/int permissions/int value/io.Data? read-timeout-ms/int -> LocalCharacteristic:
    return HostLocalCharacteristic_ this uuid properties permissions value read-timeout-ms

  build-v2_ -> none:
    characteristics_.do: | characteristic/HostLocalCharacteristic_ | characteristic.build-v2_ service_

  disconnected_ connection/v2.Connection -> none:
    characteristics_.do: | characteristic/HostLocalCharacteristic_ | characteristic.disconnected_ connection

/** A read or write that a handler block answers; see $HostLocalCharacteristic_.handle-request_. */
class Request_:
  /** The proposed value of a write; null for a read. */
  value/ByteArray?
  is-skipped/bool := false
  answer_/monitor.Latch ::= monitor.Latch

  constructor .value:

  /**
  Waits for the answer: the value for a read, null for an accepted write.

  Gives up after $timeout-ms, since the request blocks all others of its central.
  */
  wait --timeout-ms/int -> ByteArray?:
    try:
      return with-timeout --ms=timeout-ms: answer_.get
    finally: | is-exception _ |
      if is-exception: critical-do --no-respect-deadline: fail "BLE_REQUEST_EXPIRED"

  /** Whether the request got its answer, or nobody waits for one anymore. */
  is-done -> bool: return answer_.has-value

  reply value/ByteArray? -> none:
    if not answer_.has-value: answer_.set value

  /** Accepts a write that no handler saw. */
  skip -> none:
    is-skipped = true
    reply null

  fail error -> none:
    if not answer_.has-value: answer_.set error --exception

class HostLocalCharacteristic_ extends LocalCharacteristic:
  peripheral_/HostPeripheral_
  characteristic_/v2.Characteristic? := null
  value_/ByteArray := #[]
  initial-has-value_/bool := false
  read-handler-used_/bool := false
  written_/Values_ ::= Values_
  requests_/Values_? := null
  handling-writes_/bool := false
  // The connections whose current write a handler already saw.
  handled_/List ::= []
  request-timeout-ms_/int := LocalService.DEFAULT-WRITE-TIMEOUT-MS

  constructor service/HostLocalService_ uuid/BleUuid properties/int permissions/int value/io.Data? read-timeout-ms/int:
    peripheral_ = service.peripheral-manager as HostPeripheral_
    super.host_ service uuid properties permissions read-timeout-ms
    value_ = value ? (ByteArray.from value) : #[]
    initial-has-value_ = not value_.is-empty

  build-v2_ v2-service/v2.Service -> none:
    if characteristic_: return
    readable := properties & CHARACTERISTIC-PROPERTY-READ != 0
    writable := properties & CHARACTERISTIC-PROPERTY-WRITE != 0
    command := properties & CHARACTERISTIC-PROPERTY-WRITE-WITHOUT-RESPONSE != 0
    encrypted := permissions & (CHARACTERISTIC-PERMISSION-READ-ENCRYPTED | CHARACTERISTIC-PERMISSION-WRITE-ENCRYPTED) != 0
    // Static characteristics initialized with a non-empty value and no
    // handle-read-request serve reads directly in the provider without IPC
    // round trips; empty/null initial values support callback reads per LocalService.
    dynamic-read := readable and (not initial-has-value_ or read-handler-used_)
    on-read := dynamic-read ? (:: | connection/v2.Connection | serve-read_) : null
    validate := writable ? (:: | connection/v2.Connection value/ByteArray | serve-validate_ connection value) : null
    on-write := (writable or command) ? (:: | connection/v2.Connection value/ByteArray | serve-written_ connection value) : null
    characteristic_ = v2-service.add-characteristic uuid --read=readable --write=writable --write-without-response=command --on-read=on-read --validate=validate --on-write=on-write
        --notify=(properties & CHARACTERISTIC-PROPERTY-NOTIFY != 0)
        --indicate=(properties & CHARACTERISTIC-PROPERTY-INDICATE != 0)
        --value=value_
        --security=(encrypted ? v2.SECURITY-ENCRYPTED : v2.SECURITY-NONE)
    descriptors_.do: | descriptor/HostLocalDescriptor_ |
      descriptor.build-v2_ characteristic_

  is-closed -> bool: return service.is-closed

  close_ -> none:
    written_.fail "BLE_CLOSED"
    requests := requests_
    if requests: requests.fail "BLE_CLOSED"
    super

  disconnected_ connection/v2.Connection -> none:
    handled_.remove connection

  set-value value/io.Data?:
    value_ = value ? (ByteArray.from value) : #[]
    if characteristic_: characteristic_.value = value_

  write_ value/io.Data --set-value/bool:
    bytes := ByteArray.from value
    previous := value_
    if set-value: value_ = bytes
    characteristic := characteristic_
    if not characteristic: return
    notifies := properties & CHARACTERISTIC-PROPERTY-NOTIFY != 0
    indicates := properties & CHARACTERISTIC-PROPERTY-INDICATE != 0
    if not notifies and not indicates:
      if set-value: characteristic.value = bytes
      return
    if notifies:
      characteristic.notify bytes
    else:
      peripheral := peripheral_.peripheral_
      if peripheral:
        peripheral.connections.do: | connection/v2.Connection |
          // A central that leaves meanwhile is left to its own cleanup.
          catch: characteristic.indicate bytes --to=connection
    if not set-value: characteristic.value = previous

  read_ -> ByteArray: return written_.take

  handle-request_ --for-read/bool --timeout-ms/int [block]:
    if requests_: throw "Handler already active"
    if for-read: read-handler-used_ = true
    requests := Values_
    requests_ = requests
    handling-writes_ = not for-read
    // The provider answers for us after its own timeout, which is this default.
    request-timeout-ms_ = min timeout-ms LocalService.DEFAULT-WRITE-TIMEOUT-MS
    request := null
    try:
      if not for-read:
        // Deliver any values accumulated before the write handler attached.
        written_.drain.do: | queued/ByteArray | block.call queued
      while true:
        request = null
        error := catch: request = requests.take
        if error:
          // Only closing ends the handler. It keeps waiting for the next
          // central when one leaves.
          if error == "BLE_CLOSED": return
          throw error
        if request is Request_ and request.is-done: continue
        if for-read:
          value := block.call
          request.reply (ByteArray.from value)
        else if request is ByteArray:
          // A committed write command: the block sees it, nothing to answer.
          block.call request
        else:
          block.call request.value
          request.reply null
    finally: | is-exception _ |
      critical-do --no-respect-deadline:
        requests_ = null
        handling-writes_ = false
        // Answer what this handler still owes, or the centrals wait in vain.
        // For answered requests this does nothing.
        if request is Request_:
          // A block that saw a write and left the loop accepted the write.
          if for-read or is-exception: request.fail (v2.AttError v2.AttError.UNLIKELY-ERROR)
          else: request.reply null
        requests.drain.do: | queued |
          if queued is ByteArray: catch: written_.add queued
          else if for-read: queued.fail (v2.AttError v2.AttError.UNLIKELY-ERROR)
          else: queued.skip

  serve-read_ -> ByteArray:
    requests := requests_
    if requests and not handling-writes_:
      request := Request_ null
      requests.add request
      return request.wait --timeout-ms=request-timeout-ms_
    return characteristic_ ? characteristic_.value : value_.copy

  serve-validate_ connection/v2.Connection value/ByteArray -> none:
    handled_.remove connection
    requests := requests_
    if requests and handling-writes_:
      request := Request_ value
      requests.add request
      request.wait --timeout-ms=request-timeout-ms_
      if not request.is-skipped: handled_.add connection

  serve-written_ connection/v2.Connection value/ByteArray -> none:
    // A handler that validated the write saw its value already.
    if handled_.contains connection:
      handled_.remove connection
      return
    requests := requests_
    if requests and handling-writes_:
      requests.add value
      return
    written_.add value

  create-descriptor_ uuid/BleUuid properties/int permissions/int value/io.Data? -> LocalDescriptor:
    return HostLocalDescriptor_ this uuid properties permissions value

  handle -> int: return peripheral_.handle-of_ characteristic_

class HostLocalDescriptor_ extends LocalDescriptor:
  descriptor_/v2.Descriptor? := null
  value_/ByteArray := ?

  constructor characteristic/HostLocalCharacteristic_ uuid/BleUuid properties/int permissions/int value/io.Data?:
    value_ = value ? (ByteArray.from value) : #[]
    super.host_ characteristic uuid properties permissions

  build-v2_ v2-characteristic/v2.Characteristic -> none:
    if descriptor_: return
    encrypted := permissions & (CHARACTERISTIC-PERMISSION-READ-ENCRYPTED | CHARACTERISTIC-PERMISSION-WRITE-ENCRYPTED) != 0
    descriptor_ = v2-characteristic.add-descriptor uuid --value=value_
        --read=(properties & CHARACTERISTIC-PROPERTY-READ != 0)
        --write=(properties & CHARACTERISTIC-PROPERTY-WRITE != 0)
        --security=(encrypted ? v2.SECURITY-ENCRYPTED : v2.SECURITY-NONE)

  is-closed -> bool: return characteristic.is-closed

  set-value_ value/io.Data:
    value_ = ByteArray.from value
    if descriptor_: descriptor_.value = value_

  read_ -> ByteArray: return descriptor_ ? descriptor_.value : value_.copy

  handle -> int:
    peripheral := characteristic.service.peripheral-manager as HostPeripheral_
    return peripheral.handle-of_ descriptor_

/** A bounded queue that fails its takers when its source ends. */
monitor Values_:
  queue_/List := []
  error_ := null

  add value -> none:
    if error_: throw error_
    if queue_.size >= 32: throw "Queue overflow"
    queue_.add value

  take -> any:
    await: error_ or not queue_.is-empty
    if queue_.is-empty: throw error_
    return queue_.remove --at=0

  drain -> List:
    if queue_.is-empty: return []
    items := queue_
    queue_ = []
    return items

  fail error -> none:
    if error_: return
    error_ = error
