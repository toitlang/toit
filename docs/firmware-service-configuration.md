# Configuring services in Toit firmware

Make an Artemis-style Pod specification available to all Toit users. It should
describe the base envelope, application containers, and selected service
providers. Keep the current envelope defaults for simple deployments. Let
projects select standalone providers for custom policy or independent updates,
and support application-owned stacks for single-application devices. Evaluate
shared code images separately from where services run.

## Starting point

- **Network.** ESP32 boot installs firmware, storage, and Wi-Fi providers in the
  system process. The Toit TCP/IP boot variant installs a provider that proxies
  socket operations over RPC. `boot_bundled.toit` omits that provider so one app
  can own Wi-Fi and run the stack directly. In the classic ESP32 benchmark the
  firmware binary was about 64 KiB smaller with the direct app and the system
  provider omitted. Keeping the idle provider added about 128 KiB to that build.
  These figures cover one app and one specific stack. [ESP32 boot](../system/extensions/esp32/boot.toit),
  [TCP/IP boot](../system/extensions/esp32/boot_tcpip.toit),
  [TCP/IP benchmark](toit-tcpip-status.md#application-owned-wi-fi-and-tcpip-classic-esp32-2026-12-16).
- **BLE.** The BLE host branch already generates a system entry point with
  selected provider imports. `CONFIG_TOIT_SYSTEM_BLE` controls the built-in
  provider separately from native controller-only HCI support. The default
  provider is low priority and serves BLE without pairing. A deployment can
  disable it and install a standalone provider with its own pairing policy.
  [BLE host branch docs](https://github.com/toitlang/toit/blob/a423cda4cee8c2c213a7f4eec6e52b62414d9a2e/docs/ble/README.md).
- **TLS certificates.** Christian's `toit-cert-service` is the IPC contract for
  retrieving and watching HTTPS certificates. `toit-cert-client` and `toit-acme`
  can each run embedded in an app or as a daemon implementing that contract.
  `toit-tls13` is a transport library the app can import. The current IPC
  contract transfers PEM private keys and exposes configuration and renewal
  operations. A daemon with consumers at different trust levels needs caller
  authorization for those operations and for certificate retrieval. [Certificate
  contract](https://github.com/close2/toit-cert-service/blob/main/src/cert-service.toit),
  [certificate client](https://github.com/close2/toit-cert-client),
  [ACME](https://github.com/close2/toit-acme),
  [TLS transport](https://github.com/close2/toit-tls13).

## Where services can run

| Placement | Developer workflow and resource use | Lifecycle, permissions, and updates |
| --- | --- | --- |
| **Selected system providers** | Choose a profile or generate the system entry point from selected installers. One snapshot can share reachable code across the system and its providers. Clients in other processes still use RPC. | Providers start before apps and run in the privileged boot process. They share its heap and failure domain. Changing provider code requires replacing the system image. Use this for trusted defaults and keep the number of published envelope variants small. |
| **Standalone provider containers** | Add providers alongside apps using the existing envelope install path and the same client selectors. Each provider has its own heap and snapshot, with potential library duplication and RPC overhead. | Separate process groups allow individual stop and replacement. A supervisor must handle readiness, retries and restart policy. Each provider needs access to its resources. Preserve a recovery path when replacing the provider used for OTA. |
| **Embedded in the main application** | Import a stack or manager and initialize it directly. Direct calls avoid socket RPC and provider process overhead. A single app can omit the duplicate system provider. | The provider shares the app's heap, lifetime, permissions and update. Other apps need a service endpoint to use it. Use this for a single owner of Wi-Fi, or an app that manages its own certificates. |

The system already supports adding a same-SDK snapshot or image with assets,
boot and critical flags. The core boot loop starts boot images asynchronously.
The boot process is privileged, and the critical flag can terminate the system
on a container error. A standalone provider's restart policy belongs in its
launcher or supervisor. [Envelope install](../tools/firmware.toit#L428),
[boot loop](../system/boot.toit), [container lifecycle](../system/containers.toit#L359),
[boot process](../src/scheduler.cc#L158).

## A Pod specification for local builds and Artemis

Start with the existing YAML/JSON model and reuse its parser and build logic.
Share `sdk-version`, `firmware-envelope`, `partitions`, `extends`, and named
`containers` with source or snapshot entries. Preserve Artemis v1 through a
compatibility adapter. Move `artemis-version`, `max-offline`, broker setup and
Artemis scheduling into the Artemis layer. Preserve the existing meaning of
its `connections` and triggers there. Today Artemis installs compiled apps
with the envelope trigger disabled and lets its own service schedule them.
For standalone builds, validate the lifecycle fields the target can honor.
[Public Pod schema](https://toit.io/schemas/artemis/pod-specification/v1.json),
[example specification](https://github.com/toitware/artemis-releases/blob/main/examples/specification.yaml),
[Artemis envelope builder](https://github.com/toitware/artemis/blob/01f467950d87cc557878ce905fd0de5f0a20978c/src/cli/broker.toit#L835).

For the first version, use `extends` for reusable profiles and `containers` for
explicit providers. Let the builder consume a pinned stock or custom envelope
as it does today. Add target capability metadata so a profile can require
controller-only HCI or a native network driver. Validate manifest references
and artifact versions and show the resolved containers, flags, and sizes in
one build summary. For example, a project can extend a Wi-Fi profile, list
`app` and `cert-daemon` as containers, then add a pairing BLE provider by
switching to a controller-only profile that omits the built-in BLE provider.
A profile that changes only Toit providers can eventually generate the system
snapshot against a compatible native VM. Native driver or controller changes
still require a matching native build.

For example, the following **proposed local build input** describes the
separate-provider Ethernet test. The base profile would pin the SDK and
select an envelope with the OpenETH driver and no system network provider.
These paths are relative to the repository root.

```yaml
extends: [profiles/esp32-openeth.yaml]
containers:
  provider:
    entrypoint: tests/qemu/ethernet-provider.toit
    triggers: [boot]
  app:
    entrypoint: tests/qemu/ethernet.toit
    triggers: [boot]
```

For the system layout, select a profile that installs Ethernet during
system boot and remove the `provider` entry. The app stays unchanged.
For the application layout, keep the original base profile, remove the
`provider` entry and use `tests/qemu/ethernet-local.toit` as the app.
That entry point installs the service locally. Bypassing RPC requires an
app that calls the library directly, as in the Wi-Fi benchmark. A manifest
cannot safely infer that transformation from arbitrary application code.

Add service dependencies when the first two providers need them. Artemis's
existing `connections[].requires` names supporting containers for cellular and
Ethernet. A general dependency should describe the required service selector,
including its version and the selected provider when several can match. Check
missing dependencies, boot-time cycles and exclusive hardware ownership at
build time. Let dependents wait with a bounded timeout for readiness at boot
and reconnect after a restart. Registration can precede usable Wi-Fi or an
issued certificate. Use trusted launch identity where a client must pin its
provider, and check caller identity for privileged operations. Store device
credentials through provisioning so builds can be reused across devices.
[Artemis connection requirements](https://github.com/toitware/artemis/blob/01f467950d87cc557878ce905fd0de5f0a20978c/src/cli/pod-specification.toit#L445),
[Toit service discovery and provider pinning](../lib/system/services.toit#L186).

## Share immutable code across containers

The existing VM can run a single program image as several containers.
Each launch gets a fresh process group, heap and copy of the initial globals.
The instances share bytecode and immutable literals in flash. They can be
scheduled independently and still use RPC. Each process incurs RAM costs.
The container manager can stop a single instance by its handle. Uninstall
and replacement operate on the whole image.
[Flash program launch and assets](../src/primitive_programs_registry.cc#L34),
[process entry and heap](../src/process.cc#L36),
[container lifecycle](../system/containers.toit#L48).

The [OpenETH experiment](../tests/qemu/ethernet-shared.toit) imports two
entry points into one program. A small launcher calls `containers.start`
on its own image with a role argument. On the emulated ESP32 one provider
served two successive client containers. Each client obtained a DHCP lease
and exchanged TCP and UDP payloads with the host. The test verified fresh
mutable globals, distinct group IDs, both client exits and an explicit
provider stop. It did not measure simultaneous execution on two cores.

### Flash cost on the emulated ESP32

The [QEMU runner](../tests/qemu/README.md#run-ethernet-with-the-toit-tcpip-stack)
built all four layouts with the same native firmware, no system Wi-Fi
provider and optimized snapshots. All clients used the service API.

| Ethernet layout | Bytes used before padding | Bytes left in the padded section |
| --- | ---: | ---: |
| Provider in the app | 200,800 | 61,344 |
| Provider in the system | 208,992 | 53,152 |
| Separate provider and app images | 249,988 | 12,156 |
| Separate containers from one shared program, including the launcher | 200,804 | 61,340 |

These are the `used-size` and `free-size` fields of the
[firmware extension](../tools/firmware.toit#L1842) in the output of
`firmware extract --format binary`. They include the system, the image
table and relocated programs. The free area also holds configuration.
The shared program recovered 49,184 bytes compared with two independent
images. The firmware tool rounds the section up to 64 KiB, so all four
app binaries occupied 1,610,304 bytes. The savings provide space for more
code in this build. They do not predict RAM usage or OTA transfer size.

### When to share

Generate that dispatcher for opt-in groups of mutually trusted apps with
compatible SDK and package versions. Keep the privileged system separate.
Today all roles share an image ID and assets, and the caller chooses the
role. A role argument cannot authorize access to BLE pairing, private keys
or other privileged operations. For different trust levels, keep separate
images until the launcher can bind each group to a trusted logical identity,
constrain its entry point and provide per-entry assets. Retain separate
images whenever one app must update independently.

## First experiments

1. **Build the same pair locally and with Artemis.** Use a host envelope and a
   provider/client pair. Compare resolved entry points and assets across both
   builders and verify delayed readiness, provider termination, and client
   reconnection. Keep an existing Artemis v1 spec as a compatibility fixture.
2. **Measure provider placement on ESP32.** Run the same workload with each
   layout using the existing TCP and BLE fixtures. Record extracted flash
   bytes, OTA slot headroom, idle and minimum free heap, largest free block,
   throughput and recovery after killing a provider. Check that the selected
   BLE provider can acquire the controller and that a failed network-provider
   update can recover. [TCP bench](../examples/tcpip/README.md),
   [BLE bench](https://github.com/toitlang/toit/blob/a423cda4cee8c2c213a7f4eec6e52b62414d9a2e/tests/ble-hardware/bench/README.md).
3. **Extend the shared-image test.** Generate the dispatcher from two Pod
   entries. Force a client failure and a provider restart, check attribution
   of logs and service permissions, then measure the OTA delta when only one
   component changes. Compare with two independently updated snapshots.
