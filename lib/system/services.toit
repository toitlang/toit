// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
User-space side of the RPC API for defining and using services.
*/

import rpc
import rpc.broker
import monitor

import system.api.service-discovery
  show
    ServiceDiscoveryService
    ServiceDiscoveryServiceClient

// RPC procedure numbers used for using services from clients.
RPC-SERVICES-OPEN_           /int ::= 300
RPC-SERVICES-CLOSE_          /int ::= 301
RPC-SERVICES-INVOKE_         /int ::= 302
RPC-SERVICES-CLOSE-RESOURCE_ /int ::= 303

// Internal limits.
RANDOM-ID-LIMIT_       /int ::= 0x3fff_ffff
RESOURCE-HANDLE-LIMIT_ /int ::= 0x1fff_ffff  // Will be shifted up by one.

_client_ /ServiceDiscoveryService ::= (ServiceDiscoveryServiceClient).open

/**
A service selector is used to identify and discover services. It
  has a unique id that never changes and major and minor versions
  numbers that support evolving APIs over time.

On the $ServiceProvider side, the selector is used when providing
  a service so that clients can discover it later.

On the $ServiceClient side, the selector is used when discovering
  services, and in this context it can also be restricted to help
  disambiguate between multiple variants of a service provided
  by multiple providers.
*/
class ServiceSelector:
  uuid/string
  major/int
  minor/int
  constructor --.uuid --.major --.minor:

  /**
  Returns a restricted variant of this $ServiceSelector that can
    be used in the service discovery process to allow and deny
    discovered services.
  */
  restrict -> ServiceSelectorRestricted:
    return ServiceSelectorRestricted.internal_ this

  /**
  Whether this $ServiceSelector matches $selector and thus
    identifies the same version of a specific service API.
  */
  matches selector/ServiceSelector -> bool:
    return uuid == selector.uuid and
        major == selector.major and
        minor == selector.minor

  is-allowed_ --name/string --major/int --minor/int --tags/List? -> bool:
    return true

class ServiceSelectorRestricted extends ServiceSelector:
  tags_ := {:}    // Map<string, bool>
  names_ ::= {:}  // Map<string, List<ServiceSelectorRestriction_>>

  tags-include-allowed_/bool := false
  names-include-allowed_/bool := false

  constructor.internal_ selector/ServiceSelector:
    super --uuid=selector.uuid --major=selector.major --minor=selector.minor

  restrict -> ServiceSelectorRestricted:
    throw "Already restricted"

  allow --name/string --major/int?=null --minor/int?=null -> ServiceSelectorRestricted:
    return add-name_ --name=name --major=major --minor=minor --allow
  deny --name/string --major/int?=null --minor/int?=null -> ServiceSelectorRestricted:
    return add-name_ --name=name --major=major --minor=minor --no-allow

  allow --tag/string -> ServiceSelectorRestricted:
    return allow --tags=[tag]
  allow --tags/List -> ServiceSelectorRestricted:
    return add-tags_ --tags=tags --allow
  deny --tag/string -> ServiceSelectorRestricted:
    return deny --tags=[tag]
  deny --tags/List -> ServiceSelectorRestricted:
    return add-tags_ --tags=tags --no-allow

  add-name_ --name/string --major/int? --minor/int? --allow/bool -> ServiceSelectorRestricted:
    if minor and not major: throw "Must have major version to match on minor"
    restrictions := names_.get name --init=: []
    // Check that the new restriction doesn't conflict with an existing one.
    restrictions.do: | restriction/ServiceSelectorRestriction_ |
      match := true
      if major: match = (not restriction.major) or restriction.major == major
      if match and minor: match = (not restriction.minor) or restriction.minor == minor
      if match: throw "Cannot have multiple entries for the same named version"
    if allow: names-include-allowed_ = true
    restrictions.add (ServiceSelectorRestriction_ allow major minor)
    return this

  add-tags_ --tags/List --allow/bool -> ServiceSelectorRestricted:
    tags.do: | tag/string |
      if (tags_.get tag) == (not allow): throw "Cannot allow and deny the same tag"
      if allow: tags-include-allowed_ = true
      tags_[tag] = allow
    return this

  is-allowed_ --name/string --major/int --minor/int --tags/List? -> bool:
    // Check that the name and versions are allowed.
    restrictions := names_.get name
    name-allowed := not names-include-allowed_
    if restrictions: restrictions.do: | restriction/ServiceSelectorRestriction_? |
      match := (not restriction.major) or restriction.major == major
      if match: match = (not restriction.minor) or restriction.minor == minor
      if not match: continue.do
      if not restriction.allow: return false
      // We found named version that was explicitly allowed. Continue through
      // the restrictions so we can find any explicitly denied named versions.
      name-allowed = true
    if not name-allowed: return false

    // Check that the tag is allowed. If no tag is registered as allowed,
    // we allow all non-denied tags.
    tags-allowed := not tags-include-allowed_
    if tags: tags.do: | tag/string |
      tags_.get tag --if-present=: | allowed/bool |
        if not allowed: return false
        // We found a tag that was explicitly allowed. Continue through
        // the tags so we can find any explicitly denied tags.
        tags-allowed = true
    return tags-allowed

// Discovery notifications invalidate a snapshot. Coalescing them avoids
// blocking the system-message task when several providers register together.
monitor DiscoveryChanges_:
  changed_/bool := false

  notify -> none:
    changed_ = true

  wait -> none:
    await: changed_
    changed_ = false

class DiscoveryProxy_ extends ServiceResourceProxy:
  changes_/DiscoveryChanges_

  constructor client/ServiceClient .changes_ handle/int:
    super client handle

  on-notified_ notification/any -> none:
    changes_.notify

/**
Base class for clients that connect to and use provided services
  (see $ServiceProvider).

Typically, users call the $open method on a subclass of the client. This then
  discovers the corresponding provider and connects to it.

Subclasses implement service-specific methods to provide convenient APIs.
*/
class ServiceClient:
  // The least time that a task with a deadline waits for a provider when it closes
  // a client or a resource.
  static CLOSE-TIMEOUT_ ::= Duration --s=5

  selector/ServiceSelector
  provider-pid_/int?

  _id_/int? := null
  _pid_/int? := null

  _name_/string? := null
  _major_/int := 0
  _minor_/int := 0
  _patch_/int := 0
  _tags_/List? := null

  static DEFAULT-OPEN-TIMEOUT /Duration ::= Duration --ms=100

  /**
  Creates a client, optionally restricted to a trusted provider process.

  Obtain $provider-pid from trusted launch/configuration code, not from provider
    names, tags or untrusted messages. The restriction never falls back to
    another process. A restarted provider process requires a new client with
    its new ID.
  */
  constructor .selector --provider-pid/int?=null:
    if provider-pid != null and not 0 <= provider-pid <= 0x7fff_ffff:
      throw "INVALID_ARGUMENT"
    provider-pid_ = provider-pid

  open --timeout/Duration? -> ServiceClient:
    return open --timeout=timeout --if-absent=: throw "Cannot find service"

  open -> ServiceClient:
    return open --timeout=DEFAULT-OPEN-TIMEOUT --if-absent=: throw "Cannot find service"

  open --timeout/Duration?=null [--if-absent] -> any:
    discovered/List? := null
    proxy/DiscoveryProxy_? := null
    changes/DiscoveryChanges_? := null
    if timeout:
      // Install notification dispatch before requesting a notifiable resource.
      ServiceResourceProxyManager_.instance
      // Get a pair with a list of current services, and a resource that will
      // notify us of new services as they are registered.
      result := _client_.discover selector.uuid --wait
      if result:
        discovered = result[0]
        resource := result[1]
        changes = DiscoveryChanges_
        proxy = DiscoveryProxy_ (_client_ as ServiceDiscoveryServiceClient) changes resource
    else:
      // Get a list of current services, but don't wait for new ones.
      result := _client_.discover selector.uuid --no-wait
      if result: discovered = result[0]

    try:
      if proxy:
        // A registration notification can arrive after discover takes its
        // snapshot but before the proxy is registered. Re-read once after
        // registration; subsequent changes are covered by the proxy.
        current := _client_.discover selector.uuid --no-wait
        discovered = current ? current[0] : null
      if discovered:
        result := find-service_ discovered
        if result: return result

      if timeout:
        // We got back a proxy for a resource, which will notify us when the
        // service we want has started up.
        catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
          with-timeout timeout:
            while true:
              changes.wait
              current := _client_.discover selector.uuid --no-wait
              discovered = current ? current[0] : null
              if discovered:
                result := find-service_ discovered
                if result: return result
      return if-absent.call
    finally:
      if proxy: proxy.close
    unreachable

  find-service_ discovered/List -> ServiceClient?:
    candidate-index := null
    candidate-priority := null
    for i := 0; i < discovered.size; i += 7:
      if provider-pid_ != null and discovered[i] != provider-pid_: continue
      tags := discovered[i + 6]
      allowed := selector.is-allowed_
          --name=discovered[i + 2]
          --major=discovered[i + 3]
          --minor=discovered[i + 4]
          --tags=tags
      if not allowed: continue
      priority := discovered[i + 5]
      if not candidate-index:
        candidate-index = i
        candidate-priority = priority
      else if priority < candidate-priority:
        // The remaining entries have lower priorities and
        // we already found a suitable candidate.
        break
      else:
        // Found multiple candidates with the same priority.
        throw "Cannot disambiguate"

    if not candidate-index: return null

    pid := discovered[candidate-index]
    id := discovered[candidate-index + 1]
    return _open_ selector --pid=pid --id=id

  _open_ selector/ServiceSelector --pid/int --id/int -> ServiceClient:
    if provider-pid_ != null and pid != provider-pid_: throw "SERVICE_PROVIDER_NOT_ALLOWED"
    if _id_: throw "Already opened"
    // Watch before submitting the opening RPC, so process death also wakes
    // calls already awaiting a reply. The system service bootstraps this watch.
    if pid >= 0 and pid != Process.current.id:
      TerminationObserver_.instance.watch-provider pid
    // Open the client by doing a RPC-call to the discovered process.
    // This returns the client id necessary for invoking service methods.
    definition ::= rpc.invoke pid RPC-SERVICES-OPEN_ [
      id, selector.uuid, selector.major, selector.minor
    ]
    _pid_ = pid
    _id_ = definition[0]
    _name_ = definition[1]
    _major_ = definition[2]
    _minor_ = definition[3]
    _patch_ = definition[4]
    _tags_ = definition[5]
    // Close the client if the reference goes away, so the service
    // process can clean things up.
    add-finalizer this:: close
    return this

  id -> int?:
    return _id_

  name -> string:
    return _name_

  major -> int:
    return _major_

  minor -> int:
    return _minor_

  patch -> int:
    return _patch_

  close -> none:
    id := _id_
    if not id: return
    pid := _pid_
    _id_ = _name_ = _pid_ = null
    remove-finalizer this
    ServiceResourceProxyManager_.unregister-all id
    // Local resources are already closed. A vanished provider has nothing
    // left to release, so closing this client remains idempotent.
    catch --unwind=(: it != "NO_SUCH_PROCESS"):
      invoke-close_ pid RPC-SERVICES-CLOSE_ id

  stringify -> string:
    return "service:$_name_@$(_major_).$(_minor_).$(_patch_)"

  invoke_ index/int arguments/any -> any:
    id := _id_
    if not id: throw "Client closed"
    return rpc.invoke _pid_ RPC-SERVICES-INVOKE_ [id, index, arguments]

  _close-resource_ handle/int -> none:
    // If this client is closed, we've already closed all its resources.
    id := _id_
    if not id: return
    catch --unwind=(: it != "NO_SUCH_PROCESS"):
      invoke-close_ _pid_ RPC-SERVICES-CLOSE-RESOURCE_ [id, handle]

  /**
  Asks the provider to close something.

  This often happens in a finally clause after a timeout. The deadline of the task
    has then already passed, and the provider must be told nevertheless. A task
    with a deadline doesn't want to wait forever, though, so such a call
    gets at least $CLOSE-TIMEOUT_.

  If the provider is busy for longer, then the exception of the timeout is thrown. The
    provider still handles the request later.

  Tries again if the provider refuses the request because it has too many of them.
    Nobody else would do that, and the resource would stay open.
  */
  static invoke-close_ pid/int name/int arguments/any -> none:
    close-do_: invoke-until-accepted_ pid name arguments

  /**
  Calls the $block, which asks another process to release something.

  The task can't be canceled in the $block. If the task has a deadline, then the
    $block gets at least $CLOSE-TIMEOUT_, even if the deadline has passed.
  */
  static close-do_ [block] -> none:
    deadline := Task.current.deadline
    critical-do --no-respect-deadline:
      if deadline:
        // Not a duration, since that would overflow if the deadline is very far away.
        remaining-us := max (deadline - Time.monotonic-us) CLOSE-TIMEOUT_.in-us
        with-timeout --us=remaining-us block
      else:
        block.call

  static invoke-until-accepted_ pid/int name/int arguments/any -> none:
    while true:
      catch --unwind=(: it != broker.RpcBroker.TOO-MANY-REQUESTS-ERROR):
        rpc.invoke-release pid name arguments
        return
      sleep --ms=50

/**
A handler for requests from clients.

A $ServiceProvider may provide multiple services, each of which comes with a
  handler. That handler is then called for the corresponding request from the
  client.
*/
interface ServiceHandler:
  handle index/int arguments/any --gid/int --client/int -> any

/**
A service provider.

Service providers are classes that expose APIs through remote
  procedure calls (RPCs).

# Inheritance
Typically, subclasses implement the $ServiceHandler interface, and
  call the $provides method in their constructor, using 'this' as handler.

If the subclass implements multiple independent service APIs, it is
  useful to split the handling out into multiple implementations of
  $ServiceHandler to avoid running into issues with overlapping
  method indexes.
*/
class ServiceProvider:
  name/string
  major/int
  minor/int
  patch/int
  tags/List?

  static PRIORITY-UNPREFERRED-STRONGLY /int ::= 0x10
  static PRIORITY-UNPREFERRED          /int ::= 0x30
  static PRIORITY-UNPREFERRED-WEAKLY   /int ::= 0x50
  static PRIORITY-NORMAL               /int ::= 0x80
  static PRIORITY-PREFERRED-WEAKLY     /int ::= 0xb0
  static PRIORITY-PREFERRED            /int ::= 0xd0
  static PRIORITY-PREFERRED-STRONGLY   /int ::= 0xf0

  _services_/List ::= []
  _manager_/ServiceManager_? := null
  _ids_/List? := null
  // Whether new clients are refused.
  _is-uninstalling_/bool := false

  _clients_/Set ::= {}  // Set<int>
  _clients-closed_/int := 0
  _clients-closed-signal_ ::= monitor.Signal

  _resources_/Map ::= {:}  // Map<int, Map<int, Object>>
  _resource-handle-next_/int := ?

  constructor .name --.major --.minor --.patch=0 --.tags=null:
    _resource-handle-next_ = random RESOURCE-HANDLE-LIMIT_

  on-opened client/int -> none:
    // Override in subclasses.

  on-closed client/int -> none:
    // Override in subclasses.

  stringify -> string:
    return "service:$name@$(major).$(minor).$(patch)"

  /**
  Registers a handler for the given $selector.

  This function should only be called from subclasses (typically in their constructor).
  */
  provides selector/ServiceSelector --handler/ServiceHandler -> none
      --id/int?=null
      --priority/int=PRIORITY-NORMAL
      --tags/List?=null:
    provider-tags := this.tags
    if provider-tags: tags = tags ? (provider-tags + tags) : provider-tags
    service := Service_
        --selector=selector
        --handler=handler
        --id=id
        --priority=priority
        --tags=tags
    _services_.add service

  install -> none:
    if _manager_: throw "Already installed"
    _manager_ = ServiceManager_.instance
    _clients-closed_ = 0
    _ids_ = []
    try:
      _services_.do: _ids_.add (_manager_.listen it this)
    finally: | is-exception _ |
      // Without this, some of the services stay registered, and nobody
      // can install or uninstall the provider anymore.
      if is-exception: critical-do: catch --trace: uninstall

  uninstall --wait/bool=false -> none:
    if wait:
      _clients-closed-signal_.wait:
        _clients-closed_ > 0 and _clients_.is-empty
    if not _manager_: return
    // The methods that are called when a client is closed can uninstall this provider, too,
    // or even install it again. So only use the state of this installation.
    manager := _manager_
    ids := _ids_
    // Unregister the services first. Closing the clients can take a while, and nobody would
    // close those that were opened in the meantime.
    _is-uninstalling_ = true
    is-unregistered := false
    // This often happens in a canceled task, or after a timeout. If the services stay
    // registered, then others still find them, and this process doesn't terminate.
    try:
      ServiceClient.close-do_: ids.do: _client_.unlisten it
      is-unregistered = true
    finally:
      // Unregistering might have used up the time.
      try:
        if identical ids _ids_:
          ServiceClient.close-do_:
            _clients_.to-list.do: manager.close it  // A copy: $_close_ removes from the set.
      finally:
        // The process can only terminate once all clients are closed.
        ids.do: manager.providers_.remove it
        // If not all services could be unregistered, then this method can be called again.
        if is-unregistered and identical ids _ids_:
          _ids_ = null
          _manager_ = null
          _is-uninstalling_ = false

  pid --client/int -> int?:
    if not _manager_: return null
    return _manager_.clients_.get client

  resource client/int handle/int -> ServiceResource:
    return _find-resource_ client handle

  resources-do [block] -> none:
    // Collect the resources into an array, so we can
    // deal nicely with modifications to the resource
    // set that occur while we iterate over it.
    size := 0
    _resources_.do: | _ map/Map | size += map.size
    resources := Array_ size
    index := 0
    _resources_.do: | _ map/Map |
      map.do: | _ resource |
        resources[index++] = resource
    // Call the block on each of the resources. The
    // resource passed to the block can have been
    // closed already, so it is up to the callee to
    // handle that correctly.
    resources.do block

  _open_ client/int -> List:
    _clients_.add client
    catch --trace: on-opened client
    return [ client, name, major, minor, patch, tags ]

  _close_ client/int -> none:
    resources ::= _resources_.get client
    if resources:
      // Iterate over a copy of the values, so we can remove
      // entries from the map when closing resources.
      resources.values.do: | resource/ServiceResource |
        catch --trace: resource.close
    // Unregister the client and notify all waiters that we've
    // closed a client. This unblocks any tasks waiting to uninstall
    // this service.
    _clients_.remove client
    _clients-closed_++
    _clients-closed-signal_.raise
    // Finally, let the service know that the client is now closed.
    catch --trace: on-closed client

  _register-resource_ client/int resource/ServiceResource notifiable/bool -> int:
    handle ::= _new-resource-handle_ notifiable
    // Remember which request created the resource. If the client doesn't wait for
    // the reply, then nobody else can close the resource.
    request := _manager_ ? _manager_.broker_.current-request_ : null
    if request:
      owner := _manager_.clients_.get client
      if owner == null or owner == request.pid:
        request.add-resource resource
        resource._request-id_ = request.id
    // Register the resource last. If one of the steps fails, then the resource isn't
    // constructed, and nobody could remove it from the map.
    resources ::= _resources_.get client --init=(: {:})
    resources[handle] = resource
    return handle

  _find-resource_ client/int handle/int -> ServiceResource?:
    resources ::= _resources_.get client --if-absent=(: return null)
    return resources.get handle

  _unregister-resource_ client/int handle/int -> none:
    resources ::= _resources_.get client
    if not resources: return
    result ::= resources.get handle
    if not result: return
    // Remove only one entry: the client entry if this is its final resource.
    // Map removal can fail while initializing deletion state, or after deletion
    // when shrinking storage. Only a resource that remains registered needs retry.
    if resources.size == 1:
      catch --unwind=(: _resources_.contains client):
        _resources_.remove client
    else:
      catch --unwind=(: resources.contains handle):
        resources.remove handle

  _new-resource-handle_ notifiable/bool -> int:
    handle ::= _resource-handle-next_
    next ::= handle + 1
    _resource-handle-next_ = (next >= RESOURCE-HANDLE-LIMIT_) ? 0 : next
    return (handle << 1) + (notifiable ? 1 : 0)

  _validate_ uuid/string major/int minor/int -> Service_:
    service/Service_? := _lookup_ uuid
    if not service: throw "$this does not provide service:$uuid"
    if major != service.selector.major:
      throw "$this does not provide service:$uuid@$(major).x"
    if minor > service.selector.minor:
      throw "$this does not provide service:$uuid@$(major).$(minor).x"
    return service

  _lookup_ uuid/string -> Service_?:
    _services_.do: | service/Service_ |
      if service.selector.uuid == uuid: return service
    return null

abstract class ServiceResource implements rpc.RpcSerializable:
  _provider_/ServiceProvider? := ?
  _client_/int ::= ?
  _handle_/int? := null
  // The id of the RPC request that created this resource.
  _request-id_/int? := null

  constructor ._provider_ ._client_ --notifiable/bool=false:
    _handle_ = _provider_._register-resource_ _client_ this notifiable

  abstract on-closed -> none

  is-closed -> bool:
    return _handle_ == null

  /**
  The $notify_ method is used for sending notifications to remote clients'
    resource proxies. The notifications are delivered asynchronously and
    the method returns immediately.

  If $close is true, the resource is automatically closed before
    sending the notification.
  */
  notify_ notification/any --close/bool=false -> none:
    handle := _handle_
    if not handle: throw "ALREADY_CLOSED"
    if handle & 1 == 0: throw "Resource not notifiable"
    // Closing this resource clears the provider, and can take so long that the
    // provider is uninstalled in the meantime. So get the manager first.
    manager := _provider_._manager_
    if close: catch --trace: this.close
    // Without a manager the provider is uninstalled, and the client is closed.
    if manager: manager.notify _client_ handle notification

  close -> none:
    handle := _handle_
    if not handle: return
    provider := _provider_
    provider._unregister-resource_ _client_ handle
    // Keep the handle retryable if unregistering fails before removal. Once it
    // succeeds, close callbacks observe closure and cannot run more than once.
    _handle_ = _provider_ = null
    on-closed

  serialize-for-rpc -> int:
    return _handle_

abstract class ServiceResourceProxy:
  client_/ServiceClient ::= ?
  _handle_/int? := ?

  constructor .client_ ._handle_:
    add-finalizer this:: close
    if _handle_ & 1 == 1:
      ServiceResourceProxyManager_.instance.register client_.id _handle_ this

  is-closed -> bool:
    return _handle_ == null

  handle_ -> int:
    return _handle_

  /**
  The $on-notified_ method is called asynchronously when the remote resource
    has been notified through a call to $ServiceResource.notify_.

  Each notification is handled in its own task. If this method waits for something
    that doesn't happen, like a free slot in a full channel, then the tasks of
    later notifications pile up and use more and more memory.
  */
  on-notified_ notification/any -> none:
    // Override in subclasses.

  /**
  The $on-provider-stopped_ method is called asynchronously when the process of
    the provider has stopped. The remote resource doesn't exist anymore.

  Calls to the provider throw in that case, so proxies only need to override this
    method if they tell their users about changes of the remote resource. It is only
    called for proxies of notifiable resources.

  If the provider stopped before the proxy was created, then the constructor of
    $ServiceResourceProxy calls this method.
  */
  on-provider-stopped_ -> none:
    // Override in subclasses.

  close -> none:
    handle/int? := close-handle_
    if handle: catch --trace: client_._close-resource_ handle

  close-handle_ -> int?:
    handle := _handle_
    if not handle: return null
    _handle_ = null
    remove-finalizer this
    // A closed client has already unregistered all its proxies.
    client-id := client_.id
    if client-id and handle & 1 == 1:
      ServiceResourceProxyManager_.instance.unregister client-id handle
    return handle

class Service_:
  selector/ServiceSelector
  handler/ServiceHandler
  id/int?
  priority/int
  tags/List?
  constructor --.selector --.handler --.id --.priority --.tags:

class ServiceSelectorRestriction_:
  allow/bool
  major/int?
  minor/int?
  constructor .allow .major .minor:

class ServiceResourceProxyManager_ implements SystemMessageHandler_:
  static instance ::= ServiceResourceProxyManager_
  static proxies_/Map? := null

  constructor:
    proxies_ = {:}
    set-system-message-handler_ SYSTEM-RPC-NOTIFY-RESOURCE_ this

  register client/int handle/int proxy/ServiceResourceProxy -> none:
    // The provider can stop while the client is still processing the reply with the handle
    // of the resource. In that case nobody would tell the proxy later.
    provider/int? := proxy.client_._pid_
    if provider and provider >= 0 and (catch: process-get-priority_ provider) == "INVALID_ARGUMENT":
      proxy.on-provider-stopped_
      return
    proxies := proxies_.get client --init=(: Map.weak)
    proxies[handle] = proxy

  unregister client/int handle/int -> none:
    proxies := proxies_.get client
    if not proxies: return
    proxies.remove handle
    if proxies.is-empty: proxies_.remove client

  // This method is static to avoid creating an instance of the
  // proxy manager when it isn't needed.
  static provider-stopped pid/int -> none:
    if not proxies_: return
    // Collect the proxies first, as they may unregister when they are told.
    affected := []
    proxies_.do --values: | proxies/Map |
      proxies.do --values: | proxy/ServiceResourceProxy? |
        // The values of weak maps can be null.
        if proxy and proxy.client_._pid_ == pid: affected.add proxy
    affected.size.repeat: | index/int |
      proxy/ServiceResourceProxy := affected[index]
      tell := ::
        // The proxies that were told before can have closed this one.
        catch --trace: if not proxy.is-closed: proxy.on-provider-stopped_
      // The method can run code of the user that waits, and must not delay the other proxies.
      if index == affected.size - 1 or (catch: task tell): tell.call

  // This method is static to avoid creating an instance of the
  // proxy manager when it isn't needed.
  static unregister-all client/int -> none:
    proxies := proxies_
    if not proxies: return
    proxies.remove client

  on-message type/int gid/int pid/int message/any -> none:
    assert: type == SYSTEM-RPC-NOTIFY-RESOURCE_
    if message is not List or message.size != 3: return
    if message[0] is not int or message[1] is not int: return
    client ::= message[0]
    handle ::= message[1]
    proxies ::= proxies_.get client
    if not proxies: return
    proxy ::= proxies.get handle
    if not proxy: return
    provider/int? := proxy.client_._pid_
    if provider == null: return
    if pid != (provider < 0 ? SYSTEM-PROCESS-ID_ : provider): return
    proxy.on-notified_ message[2]

// Client-only processes need termination notifications without installing a
// service provider's RPC broker over their existing request handler.
class TerminationObserver_ implements SystemMessageHandler_:
  static instance ::= TerminationObserver_

  manager/ServiceManager_? := null

  constructor:
    set-system-message-handler_ SYSTEM-RPC-NOTIFY-TERMINATED_ this

  watch-provider pid/int -> none:
    _client_.watch pid

  on-message type/int gid/int pid/int message/any -> none:
    assert: type == SYSTEM-RPC-NOTIFY-TERMINATED_
    if pid != SYSTEM-PROCESS-ID_ or message is not int: return
    rpc.Rpc.instance.peer-terminated message
    if manager: manager.on-message type gid pid message
    // At the end, since the proxies can run code of the user that waits.
    ServiceResourceProxyManager_.provider-stopped message

/** A client that was opened by an RPC request. */
class OpenedClient_:
  manager_/ServiceManager_
  client_/int

  constructor .manager_ .client_:

  close -> none:
    manager_.close client_

class ServiceManager_ implements SystemMessageHandler_:
  static instance := ServiceManager_
  static uninitialized/bool := true

  broker_/broker.RpcBroker ::= broker.RpcBroker

  clients_/Map ::= {:}              // Map<int, int>
  clients-by-pid_/Map ::= {:}       // Map<int, Set<int>>

  providers_/Map ::= {:}            // Map<int, ServiceProvider>
  providers-by-client_/Map ::= {:}  // Map<int, ServiceProvider>
  handlers-by-client_/Map ::= {:}   // Map<int, ServiceHandler>
  // The ids of the RPC requests that opened the clients.
  open-requests_/Map ::= {:}        // Map<int, int>

  constructor:
    TerminationObserver_.instance.manager = this
    broker_.register-procedure RPC-SERVICES-OPEN_:: | arguments _ pid |
      open pid arguments[0] arguments[1] arguments[2] arguments[3]
    // The broker cancels the requests of a process that ends. Closing must finish
    // nevertheless: the client or resource is already unregistered, so nobody
    // else would close it.
    broker_.register-procedure RPC-SERVICES-CLOSE_:: | arguments _ pid |
      check-client-owner_ arguments pid
      critical-do: close arguments
    broker_.register-procedure RPC-SERVICES-INVOKE_:: | arguments gid pid |
      client/int ::= arguments[0]
      check-client-owner_ client pid
      handler/ServiceHandler ::= handlers-by-client_.get client --if-absent=(: throw "HANDLER_NOT_FOUND")
      result := handler.handle arguments[1] arguments[2] --gid=gid --client=client
      if not clients_.contains client:
        // The client was closed in the meantime. That closed its resources, but
        // not those that the handler created afterwards.
        request := broker_.current-request_
        if request.has-resources:
          request.close-resources
          throw "Client closed"
      result
    broker_.register-procedure RPC-SERVICES-CLOSE-RESOURCE_:: | arguments _ pid |
      client/int ::= arguments[0]
      check-client-owner_ client pid
      providers-by-client_.get client --if-present=: | provider/ServiceProvider |
        resource/ServiceResource? := provider._find-resource_ client arguments[1]
        if resource: critical-do: resource.close
    broker_.on-late-cancel_ = :: | pid id | close-abandoned-resources_ pid id
    broker_.install
    uninitialized = false

  /**
  Closes the clients and resources that were created by the RPC request $id from
    $pid.

  The client gave up on the request while the reply was on its way, so it doesn't
    know the handles of the resources.
  */
  close-abandoned-resources_ pid/int id/int -> none:
    abandoned := []
    clients-by-pid_.get pid --if-present=: | clients/Set |
      clients.do: | client/int |
        if (open-requests_.get client) == id:
          abandoned.add (OpenedClient_ this client)
          continue.do
        provider/ServiceProvider := providers-by-client_[client]
        provider._resources_.get client --if-present=: | resources/Map |
          resources.do: | _ resource/ServiceResource |
            if resource._request-id_ == id: abandoned.add resource
    if abandoned.is-empty: return
    // Closing can block, and we are processing messages here.
    task --name="Close abandoned resources" --background::
      abandoned.do: | resource | catch --trace: resource.close

  check-client-owner_ client/int pid/int -> none:
    owner/int? := clients_.get client
    // Unknown clients retain existing invocation errors and idempotent close
    // behavior. A live handle belongs exclusively to its opening process.
    if owner != null and owner != pid: throw "SERVICE_CLIENT_NOT_OWNED"

  static is-empty -> bool:
    return uninitialized or instance.providers_.is-empty

  listen service/Service_ provider/ServiceProvider -> int:
    id := assign-id_ service.id providers_ provider
    try:
      _client_.listen id service.selector.uuid
          --name=provider.name
          --major=provider.major
          --minor=provider.minor
          --priority=service.priority
          --tags=service.tags
    finally: | is-exception _ |
      // The service might be registered nevertheless, for example if the task has
      // been canceled before the reply arrived.
      if is-exception: ServiceClient.close-do_: unlisten id
    return id

  unlisten id/int -> none:
    try:
      _client_.unlisten id
    finally:
      providers_.remove id

  open pid/int id/int uuid/string major/int minor/int -> List:
    provider/ServiceProvider? ::= providers_.get id
    if not provider or provider._is-uninstalling_: throw "Unknown service:$id"
    service := provider._validate_ uuid major minor

    if pid != Process.current.id and not clients-by-pid_.contains pid:
      // From this point forward, we need to be told if the client
      // process goes away so we can clean up.
      _client_.watch pid
      // The provider might have been uninstalled while we waited.
      if provider._is-uninstalling_ or not providers_.contains id: throw "Unknown service:$id"
    // Other requests of the client process may have been handled while we waited.
    // They can have added the set, or removed it again, so only look it up now.
    clients/Set ::= clients-by-pid_.get pid --init=(: {})

    client ::= assign-id_ null clients_ pid
    // Remember which request opened the client. If the other process doesn't get the
    // id of the client, then it can't close it.
    request := broker_.current-request_
    if request:
      request.add-resource (OpenedClient_ this client)
      open-requests_[client] = request.id
    clients.add client
    providers-by-client_[client] = provider
    handlers-by-client_[client] = service.handler
    return provider._open_ client

  notify client/int handle/int notification/any -> none:
    pid/int? := clients_.get client
    if not pid: return  // Already closed.
    process-send_ pid SYSTEM-RPC-NOTIFY-RESOURCE_ [client, handle, notification]
    if Task_.current.critical-count_ == 0: yield

  close client/int -> none:
    pid/int? := clients_.get client
    if not pid: return  // Already closed.
    clients_.remove client
    // Unregister the client in the client sets.
    provider/ServiceProvider := providers-by-client_[client]
    providers-by-client_.remove client
    handlers-by-client_.remove client
    open-requests_.remove client
    // Only unregister the client from the clients set
    // for the pid if we haven't already done so as part
    // of a call to $close-all.
    clients/Set? ::= clients-by-pid_.get pid
    if clients:
      clients.remove client
      if clients.is-empty: clients-by-pid_.remove pid
    provider._close_ client

  close-all pid/int -> none:
    clients/Set? ::= clients-by-pid_.get pid
    if not clients: return
    // We avoid manipulating the clients set in the $close
    // method by taking ownership of it here.
    clients-by-pid_.remove pid
    clients.do: close it

  on-message type/int gid/int pid/int message/any -> none:
    assert: type == SYSTEM-RPC-NOTIFY-TERMINATED_
    // The other process isn't necessarily the sender of the
    // notifications. They almost always come from the system
    // process and are sent as part of the discovery handshake.
    other/int ::= message
    broker_.cancel-requests other
    close-all other

  assign-id_ id/int? map/Map value/any -> int:
    if not id:
      id = random-id_ map
    else if map.contains id:
      throw "Already registered"
    map[id] = value
    return id

  random-id_ map/Map -> int:
    while true:
      guess := random RANDOM-ID-LIMIT_
      if not map.contains guess: return guess
