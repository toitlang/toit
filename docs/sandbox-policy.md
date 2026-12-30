# Sandbox policy

Every process group (container) in the VM runs with a `PrimitivePolicy`
(`src/primitive_policy.h`). The policy decides which primitives the group
can call, which quotas apply to it, and whether its messaging is
restricted. It is immutable, owned by the `ProcessGroup`, and cached by
every `Process` of the group. Processes spawned from inside a group are
in the same group, so they inherit the policy.

There are three kinds of policies:

| Kind | Value | Used for | Primitives | Quotas | Messaging |
|---|---|---|---|---|---|
| system | 0 | the boot process | all, including `PRIVILEGED` ones | none | unrestricted |
| trusted | 1 | regular containers (default) | all except `PRIVILEGED` ones | none by default | unrestricted |
| untrusted | 2 | sandboxed containers | the allowed set below | the defaults below | restricted |

`Process::is_privileged()` is a policy query (`policy()->is_system()`);
the old per-process privilege bit is gone. Only the system process gets the
system policy. Launching programs (`snapshot.launch`), starting and
killing flash containers (`programs_registry.spawn`, `kill`,
`next_group_id`), issuing messaging grants (`core.process_grant_send`),
the flash registry's primitives (`flash.*`, except the `region_*` ones, which
need a grant the system process issued, `flash.grant_access`, for a
storage region's content or a partition) and writing images
(`image.writer_create`, `writer_write`, `writer_commit`, `writer_close`,
since 2026-12-30: they erase registry pages and commit images, flag bit 3
included) are `PRIVILEGED`, among others.

## Primitive gating

The `PRIMITIVE` bytecode looks up the primitive in the tables of the
process' policy (`PrimitivePolicy::at`), with bounds checks on both the
module and the index. For the untrusted policy:

- Modules that are denied as a whole have no table. Calling one of their
  primitives takes the existing lookup-failure path and throws
  `PRIMITIVE_LOOKUP_FAILED` in Toit.
- Modules that are partially allowed (core, bitmap) have a policy-owned
  table. Denied entries keep the arity of the real primitive (so the
  interpreter finds the arguments) and fail with `PERMISSION_DENIED`.

For format-2 programs (since 2026-11-26) the same decision is made from the
policy's verifier table (`PrimitivePolicy::verifier_arities`: the arity of
every allowed primitive, `VERIFIER_DENIED` for the denied entries of core
and bitmap, `VERIFIER_ABSENT` for the modules denied as a whole), and it is
part of the proof:

- the install-time verifier checks every `PRIMITIVE` against that table
  (allowed with the method's arity, denied or absent; any other primitive
  or arity is rejected), and the certificate's header names the table it
  was made for (another policy's certificate is rejected up front);
- the verified core gets the same table and runs a primitive (its Rust
  port or the C++ entry) only where the table allows it; a denied one
  fails with `PERMISSION_DENIED` and an absent one throws
  `PRIMITIVE_LOOKUP_FAILED` without any call, as before. Verus proves that
  no other primitive runs (docs/sandbox-guarantee.md, clause 6);
- a verdict is used only for a process of the policy it was computed for
  (`V2MethodTable::runs_verified`), and the verification epoch hashes the
  policy tables (src/primitive_policy.*), so a firmware with another
  allowed set does not take old verdicts.

Programs do contain calls of denied primitives (the core library's `print`
tries `write_on_stdout` first), so they are accepted and completed with the
denial, not rejected: what is proven is that only allowed primitives run,
not that an accepted program contains no call of a denied one. A denied or
absent primitive is accepted with any arity (the core reads none of its
arguments); an index past the VM's primitive table names no primitive and
is rejected at install. Until 2026-11-26 the install-time check compared
arities with the full table, which rejected some crafted denied calls by
their arity (red-team batteries prim-denied, prim-spawn); they are now
accepted, and the batteries check at run time that the program sees
PERMISSION_DENIED and that nothing ran (review/red-team/round4/ATTEMPTS.txt).

### Allowed set (untrusted)

- core, measured set (what the core library needs): `add_finalizer`,
  `array_at`, `array_at_put`, `array_expand`, `array_length`, `array_new`,
  `array_replace`, `blob_equals`, `blob_hash_code`, `blob_index_of`,
  `byte_array_at`, `byte_array_at_put`, `byte_array_convert_to_string`,
  `byte_array_is_raw_bytes`, `byte_array_length`, `byte_array_new`,
  `byte_array_replace`, `compare_to`, `concat_strings`,
  `count_leading_zeros`, `encode_error`, all `float_*`, `int64_to_string`,
  all `large_integer_*`, `list_add`, `min_special_compare_to`,
  `number_to_float`, `number_to_integer`, `object_class_id`,
  `process_current_id`, `process_send` (gated, see below),
  `process_system_id`, `random`, `rebuild_hash_index`, `remove_finalizer`,
  all `smi_*`, `string_add`, `string_at`, `string_compare`,
  `string_hash_code`, `string_length`, `string_raw_at`, `string_slice`,
  `string_write_to_byte_array`, `string_rune_count`, `task_has_messages`,
  `task_new`, `task_receive_message`, `task_transfer`, `time`,
  `compare_simple_json_string`, `hash_simple_json_string`,
  `json_skip_whitespace`, `size_of_json_number`, `int_parse`,
  `float_parse`, `read_*_endian`, `put_*_endian`.
- core, read-only clock access (`Time.now`, `Time.local`,
  `Time.monotonic-us`): `get_real_time_clock`, `time_info`,
  `seconds_since_epoch_local`.
- core, remaining pure and process-local primitives: `raw_to_float`,
  `raw32_to_float`, `uint64_to_string`, `printf_style_int64_to_string`,
  `popcount`, `int_vector_equals`, `string_from_rune`, `string_to_utf_16`,
  `utf_16_to_string`, `byte_array_is_valid_string_content`, `crc`,
  `word_size`, `platform`, `architecture` (`system.BITS-PER-WORD`,
  `system.platform`, `system.LINE-TERMINATOR`, `system.architecture`:
  portable programs check them), `gc_count` (`system.gc-count`: waiting for
  a GC, for example to see finalizers run), `main_arguments`,
  `spawn_method`, `spawn_arguments`.
- timer: the whole module. events: the whole module.
- bitmap: `blit` and `byte_zap`.

That is 143 primitives of the core and bitmap modules (141 core, 2
bitmap), plus the 7 of timer and events. 106 of the core primitives run as
proven Rust ports for untrusted (format-2) programs (verified/core); the
other 35 core and the 2 bitmap primitives are C++
(docs/sandbox-primitive-audit.md).

Process-local primitives that no ordinary program needs are left out as
well (measured on the untrusted suite, docs/sandbox-primitive-audit.md, "A
smaller untrusted set"); their documented APIs throw `PERMISSION_DENIED`:

- `byte_array_new_external`, `create_off_heap_byte_array`
  (`ByteArray.external`, `create-off-heap-byte-array`): explicit external
  memory. `ByteArray n` works for every `n`: a byte array larger than the
  largest heap allocation (about a heap page) gets an external (malloced, cleared) backing store inside
  `byte_array_new`, charged to the process heap. The deprecated
  `bytes.Buffer`, which uses `ByteArray.external` for backing stores above
  128 bytes, falls back to an ordinary byte array.
- `get_generic_resource_group` (`resource-freeing-module_`): only used by
  modules that are denied anyway (crypto, zlib, flash, rmt, pulse counter,
  esp32); their library calls now fail with `PERMISSION_DENIED` before
  reaching the module's own primitive.
- `encode_object` (the object encoder; `encode_error` stays for uncaught
  exceptions), `literal_index` (debugging tools).
- `bytes_allocated_delta` (`system.bytes-allocated-delta`): heap
  statistics, like `process_stats`.
- `random_seed` (`set-random-seed`): `random` works, reseeding doesn't.
- `vm_sdk_version`, `vm_sdk_model`, `app_sdk_version`, `app_sdk_info`
  (`system.vm-sdk-version` and friends), like `vm_sdk_info`.

Everything else is denied, in particular: `spawn`, `write_on_stdout`,
`write_on_stderr`, `get_env`, `set_env`, `hostname`, `program_name`,
`program_path`, `vm_sdk_info`, `set_tz` and `set_real_time_clock` (the
clock and time zone can be read but not changed), `firmware_*`,
`rtc_user_bytes`, `process_signal_kill`, `process_get_priority`,
`process_set_priority`, `process_stats`, `pid_for_external_id`,
`process_policy`, `process_grant_send`, `add_entropy`, `profiler_*`,
`set_max_heap_size`, `tune_memory_use`, `debug_set_memory_limit`,
`dump_heap`, `serial_print_heap_report`, and all other modules (file,
networking, TLS, crypto, encoding, math, zlib, snapshot, image,
programs_registry, flash, device modules, ...).

`print` in an untrusted container goes through the system process: the
system process provides a print service (tagged `sandbox-only`) that is
only discovered by untrusted clients. `print_`/`debug` write to stdout
directly and therefore throw `PERMISSION_DENIED`. Uncaught exceptions are
reported to the system process with a trace message, as for every
container.

### Where format-2 results differ from format 1

Format-2 processes, sandboxed or not, run the verified core's Rust ports of
117 core primitives instead of the C++ primitives (format 1, and the
checked loop with `TOIT_TRUSTED_CHECKED_LOOP=1`, call the C++). On the
hosts the ports give the same results as the C++ on every input the
differential tests try, with two known exceptions, both kept on purpose:

- Floating point: after `+` or `*` on two NaNs the result is a NaN in both,
  but its payload (`float.bits`) can differ: on 32-bit hosts (i686) the C++
  keeps the receiver's payload, the port the argument's
  (verified/core/tests/prim_diff.sh, tests/sandbox/prim-reference-diff-test).
  On the devices the NaN payloads of the two were not compared.
- `list_add` on a list whose backing is neither an `Array_` nor a
  `LargeArray_` (only a program that sets the list's backing field itself
  makes one, for example to a byte array, a byte-array slice, a
  copy-on-write byte array whose mutability flag is not `false`, or another
  list): where the C++ primitive stores the element (for bytes its low
  byte) into that backing, which it does for an index below the backing's
  size and, for bytes, a small integer and a writable byte array, the port
  fails with `INVALID_ARGUMENT` and leaves the list unchanged. `List.add`
  then takes its failure path, which grows the list and stores through the
  backing's own `[]=`, so through `List.add` the result is the same; only a
  direct call of the primitive sees the difference
  (tests/sandbox/list-add-byte-array-backing-test).

One difference does not come from the ports but from the format-1
interpreter: `size` of a resource proxy (an external byte array whose tag is
neither the raw-bytes nor the mapped-file tag, such as the timer resource
group and a timer, which sandboxed programs obtain from the timer
primitives) is 0 in format 1, whose interpreter answers it from a fast path
that ignores the tag (`Interpreter::fast_size` answers the proxy's stored
length, 0), and throws `WRONG_OBJECT_TYPE` in format 2,
where `ByteArray_.size` calls `byte_array_length` (the C++ primitive and
its port alike).

## Messaging and capability grants

An untrusted process may send messages only to:

- the system process (`pid < 0` or its pid),
- processes in its own group,
- pids in its group's allowed-target set.

Sends to any other pid fail with `PERMISSION_DENIED`, whether the pid
exists or not. The message type must be one of `SYSTEM_TRACE` (only to the
system process), `SYSTEM_RPC_REQUEST`, `SYSTEM_RPC_REPLY`,
`SYSTEM_RPC_CANCEL`, `SYSTEM_RPC_NOTIFY_RESOURCE`, or a type
`>= RESERVED-MESSAGE-TYPES_` (64). The encoded size of a message
(including out-of-line byte arrays and strings; not the message's header
and table of blocks, 8 bytes and 8 to 12 bytes per block) is capped.

Grants to the allowed-target set are issued:

- by the system process when it answers service discovery: every provider
  pid returned to an untrusted client is granted to the client's group
  (`system/services.toit`, `SystemServiceManager.discover`, through the
  privileged primitive `core.process_grant_send`);
- by the scheduler when a process of an untrusted group receives an RPC
  request. Admission to the receiver's mailbox grants the requester's pid
  so the provider can reply. A rejected request leaves the grant set unchanged.

The set holds at most `max_send_grants` pids, and grants are never
evicted: evicting an older grant would silently break a capability the
container uses. The system process and processes of the own group don't
take up room. When the set is full, a discovery that would grant a new
provider fails with `QUOTA_EXCEEDED` (the client sees the exception), and
an RPC request from a new requester to a provider in the container is
refused like a request to a full mailbox (`process_send` returns false for
a trusted sender). Pids are never reused, so grants for dead processes are
inert, but they keep their room.

### Serving sandboxed clients is opt-in

Every service provider rejects untrusted clients unless it opts in
(`ServiceProvider.accepts-untrusted-clients`, false by default): opening
a client throws `PERMISSION_DENIED`. The choice is sent with the
registration, and discovery returns a provider outside the system process
to an untrusted client only if it opts in, so the client gets no grant for
a provider that doesn't serve it (and can't send it messages of any type).
Service discovery and the sandbox print service opt in; the container,
storage, network and other system services do not, so an untrusted
container can't start containers, use storage or open sockets. A trusted
container that wants to serve sandboxes overrides
`accepts-untrusted-clients` (the heat-pump driver of `heat-pump-test`).

Before, providers outside the system process accepted untrusted clients
unless they opted out; only system services were opt-in.

### The service list of a container

Opting in makes a provider reachable for sandboxes in general; which
sandbox may use which service is up to whoever starts it. The launch
policy lists the services a sandboxed container may use, as service uuids
(entry 10 of the policy list, `ContainerService.POLICY-SERVICES-INDEX`; at
most 16 uuids of at most 64 bytes, kept in the system process while the
container lives):

    containers.start image-id arguments --untrusted
        --services=[HeatPumpService.SELECTOR, "8c3f6d2e-..."]

The default is the empty list: the allow-list is strictness by default,
and one word away from the earlier behaviour: `--services="all"`
(`ContainerService.ALL-SERVICES`) lets the sandbox use every provider that
accepts sandboxed clients (for example the sandbox network provider, see
"Network access").
A sandbox discovers exactly the providers that accept sandboxed clients
and whose service it may use, plus the service discovery and sandbox print
services, which every sandbox may use
(`SystemServiceManager.ALWAYS-AVAILABLE`). The system process checks this
at discovery (`SystemServiceManager.discover`, also for discoveries that
wait for a provider that registers later), so a sandbox gets the send
grant only for providers it may use. A sandbox that sends the open request
to another provider's pid without discovery (as its own core library
could) is stopped by the VM, which has no grant for that pid. The
providers in the system process are reachable without a grant, so the
list can't protect them: the system process refuses to register a
provider of its own that serves sandboxes unless every sandbox may use it
(only discovery and printing do), so a check at open isn't needed (an
earlier version had one in every program's services library). System services that refuse sandboxes are no longer
discovered by them either (before, discovery returned them and opening
failed); opening them without discovery still fails with
`PERMISSION_DENIED`. The list doesn't restrict trusted containers. Tests:
`service-allow-list` (two sandboxes with different lists, no list, the
open without discovery, waiting discoveries, malformed lists),
`system-*-service`, `net/socket-echo` and `net/http-limits` (the network
services when they aren't on the list).

A start request with a malformed policy (a services list that is too long
or has entries that aren't strings) is
refused before the container runs (`INVALID_ARGUMENT`,
`WRONG_OBJECT_TYPE`). Before, a malformed policy left the container in
the container manager, so the system never ended.

### Providing services is a privilege

An untrusted container can't register service providers: the system
process' discovery service refuses `listen` from an untrusted process with
`SERVICE_REGISTRATION_DENIED`. Otherwise a sandbox could offer a service
under the uuid a trusted client expects, and the trusted client would use
it whenever no trusted provider is registered (during boot, or after the
trusted provider crashed).

The launch policy can grant it (default off):

    containers.start image-id arguments --untrusted --may-provide-services

The grant is entry 9 of the policy list (`ContainerService.POLICY-GRANTS-INDEX`,
bit `POLICY-GRANT-PROVIDE-SERVICES`); the VM ignores the entry, and the
system process looks it up by the group id of the registering process.
The providers of such a container live in their own namespace: they are
registered with the lowest priority and the tag `untrusted-provider`
(`TAG-UNTRUSTED-PROVIDER` in `system.services`), whatever the container
asks for, and discovery returns them only to trusted clients that opt in
by allowing the tag explicitly:

    selector := MyService.SELECTOR.restrict.allow --tag=TAG-UNTRUSTED-PROVIDER

Plain selectors (and restricted selectors that don't allow the tag) never
match them, not even when no trusted provider of the service runs; the
client library filters them as well. Untrusted clients never discover
them, so sandboxes can't reach each other through services. Trusted
containers can always provide services.

## Quotas

Quotas are installed by the launcher and can't be changed by the
program. A value of 0 means unlimited. Defaults of the untrusted policy:

| Quota | Host default | Device default | Enforced in |
|---|---|---|---|
| heap per process (`max_heap_bytes`) | 64 MB | 128 KB | `Process` constructor; `set_max_heap_size` is denied, and for trusted policies with a cap it can't raise the cap |
| messages a sender group may have queued in one mailbox, its share of that mailbox (`max_mailbox_messages`; at a receiver with its own quota at most that, see "Mailbox shares" below) | 256 | 64 | `Process::_append_message` |
| bytes a sender group may have queued in one mailbox (`max_mailbox_bytes`; likewise) | 1 MB | 16 KB | `Process::_append_message` |
| total mailbox of an untrusted process | 4 x the two above, and the sandbox heap floor | 4 x the two above, and the floor (ESP32, EC618; a Zephyr build has none) | `Process::_append_message` |
| message size (`max_message_bytes`) | 256 KB | 8 KB | `process_send` |
| live timers per process (`max_timers`) | 64 | 64 | `timer.create` |
| live processes per group (`max_processes`) | 1 | 1 | `Scheduler::spawn` |
| uninterrupted run time (`max_run_time_us`) | 2 s | 2 s | `Scheduler::tick` |
| total CPU time (`cpu_budget_us`) | unlimited | unlimited | `Scheduler::tick` |
| allowed-target set (`max_send_grants`) | 64 | 64 | `ProcessGroup::grant_send_to` |

An allocation that does not fit in the heap quota after the collections
fails where it is made: the program gets `OUT_OF_MEMORY` (from an
instruction, or when not even the exception object fits),
`ALLOCATION_FAILED` or `MALLOC_FAILED` (from a primitive; the latter for
example from `add_finalizer`), a catchable exception thrown at the
allocation. Two cases differ, both in the receive table below: a received
message that has no room fails in the task that processes the messages, or
is dropped if it can never fit, and a program whose arguments can never fit
does not start (`QUOTA_EXCEEDED`). Uncaught, the exception ends the program
like any uncaught exception (exit value 1;
tests/sandbox/quota-heap-uncaught-test.toit, on hosts). Other containers
are not affected; with a heap floor (the ESP32, the EC618) the program's own next
sandboxed start is delayed (`SandboxRestartDamper`, below).
A program at its quota must therefore not allocate outside a `catch` until
it has released memory: whether a small object still fits there depends on
the word size, the page layout and the fill (in try-finally-resource-test a
list literal after a fill to the quota failed on the 32-bit host build
only; a probe of the same fill failed at 9 of 400 heap limits on the 64-bit
host).

The heap quota counts the heap's pages and the external memory charged to
it: external strings and byte arrays, the finalizer nodes of `add_finalizer`
(since branch proofs/uncharged-memory: 32 bytes each on 32-bit targets,
admitted against the quota and the floor, refunded when the node goes),
and (since branch fix/receive-quota,
2026-12-01) the out-of-line blocks of every message the process receives,
charged when it receives them (`task_receive_message`, `main_arguments`,
`spawn_arguments` through `Process::adopt_external_allocations`). Before,
received blocks were charged without a check: a sandbox with a 2 MB quota
that sent itself large messages and received them with the receive
primitive alone held 31 MB (docs/sandbox-guarantee.md, section 7, item 14).
A receipt is admitted like an external allocation of the blocks' total
(a byte array's length, a string's length + 1: what is refunded when the
object dies), with three outcomes:

| The receiver's heap | Outcome |
|---|---|
| has room (or has no quota: trusted code without one, as before) | the message is received and its blocks are charged |
| has no room now | the receive fails with `ALLOCATION_FAILED` and changes nothing: the message stays queued and whole (the retry rule, proved); the interpreter collects and retries, and after the retries the program gets the error (from the library's message processing, `OUT_OF_MEMORY`-class, catchable): the receiver's own live data leaves no room, as for any allocation |
| can never hold the blocks: their total exceeds the quota less one page (the page a heap always holds; 4 KB on devices and on the 32-bit host build with `TOIT_HOST_SMALL_PAGES`, 32 KB on other hosts) | `task_receive_message` drops the message like a malformed one: the receive gives null, which the library skips as a canceled message, and the messages behind it are received (kept, it would block the mailbox for good). `main_arguments`/`spawn_arguments` free the arguments and fail with `QUOTA_EXCEEDED`: the process can't start, the uncaught error ends it before its main runs |

The sender is not told of a drop: like a malformed message, the message was
admitted to the mailbox and is lost at receipt. With the default quotas no
message is dropped (a sender's message is at most `max_mailbox_bytes` x 4
at a receiver: 4 MB against 64 MB on hosts, 128 KB against 128 KB on
devices, where a message must also leave the heap's 4 KB page: a trusted
sender's message above 124 KB to a sandbox with the default quota is
dropped); only a launcher's quotas below that make a drop possible.
A dropped RPC reply leaves its call waiting until its own timeout.
Tests: tests/sandbox/quota-heap-receive-test.toit,
quota-heap-receive-never-fits-test.toit, quota-heap-arguments-test.toit,
quota-heap-receive-trusted-test.toit, quota-heap-receive-inline-test.toit
(the inline part of a message, decoded into the heap by ordinary
allocation, is bounded by the quota as any allocation),
quota-heap-receive-retry-test.toit (after the error, the same message is
received once there is room, in order, none lost; only a message that
never fits is dropped).

The message stays queued for whoever receives next. A program that takes
its messages with the receive primitive (`task-receive-message_`) and,
after the error, yields or waits before it receives again (any call that
waits for a reply: `print` is an RPC to the print service) lets the
library's message loop (`process-messages_`) receive it: the message goes
to the system message handler of its type, and without one it is dropped
as an unhandled system message. That was the "lost" message of a
receive-quota check on a classic ESP32 (2026-12-02): its raw receiver
printed the error before receiving again and had no handler for the type.

On a device the heap quota alone does not keep memory for the system: the
128 KB default is more than a classic ESP32 has free with WiFi up (about 75
KB), so a sandbox could grow until the system had less than 1 KB free, and
an install's verification (in the system process) ran out of memory. The
sandboxes therefore leave memory of the system heap free, in levels of the
free system heap (`heap_caps_get_free_size`; classic ESP32 defaults), from
the top:

| Free system heap | What stops there | Kconfig (host flag) |
|---|---|---|
| floor + growth headroom + start (48 KB) | a sandboxed container doesn't start, after a collection of every process (`Process::sandbox_start_check`) | `CONFIG_TOIT_SANDBOX_START_KB` = 16 (`-Xsandbox_start_bytes`) |
| floor + growth headroom (32 KB, the growth mark) | the heaps of sandboxes stop growing: no new heap pages (`TwoSpaceHeap::max_external_allocation`), external byte arrays or strings (`AllocationManager::alloc`); the sandbox gets `OUT_OF_MEMORY` as at its quota, after the usual collections (`Process::sandbox_heap_room`) | `CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB` = 16 (`-Xsandbox_growth_headroom`) |
| floor (16 KB) | messages queued at sandboxes or sent by them are refused (`Process::message_floor_allows_locked`); nothing sandboxed takes the last 16 KB | `CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB` = 16, 0 turns all of this off (`-Xsandbox_heap_floor`) |

The order is the point: the heap growth of sandboxes alone never brings
the system heap into the range where their own messages are refused (the
headroom between the growth mark and the floor is kept for them), and a
sandbox starts only where it can still run: after the start, the growth
mark is free. A sandbox that has grown can keep another from starting,
but only with memory it holds live: the collection before the refusal
takes back its free pages. Before (floor-confirm round, 2026-11-26), the three
were one number, 32 KB, with the start 16 KB above it: a sandbox's heap
grew until the system heap was at the floor, after which the message
check (free >= floor after the message is allocated) refused most of its
own sends and no other sandbox could start. On a classic ESP32 with WiFi
one worker got 87 % of its RPC calls refused (-71 % throughput against the
round before the floor) and 52 of 55 installed programs were refused at
start. The growth mark stays at 32 KB, which the install-time verifier
needs (up to 26 KB for the programs measured; the commit also stops
sandboxes when it still runs out of memory, see below); the floor itself
is 16 KB. The start first needed only the floor plus a start (32 KB, the
growth mark): in a two-worker device run the collection freed just
enough, an installed program started at the growth mark, couldn't grow
past its first page and got stuck out of memory in its message
processing, and the trusted controller that waited for it stopped
reporting; hence the start above the growth mark. With these levels one
worker with WiFi ran at 0.97 of its RPC throughput before the floor (2 h),
325 of its 522,862 sends refused (one burst while WiFi came up) and 56 of
57 installed programs started and ran (numbers in
opentoit-sandbox-artifacts/floor-fix/README.md).

The levels are checked when a sandbox grows, sends or starts: memory it
already holds isn't taken back, so trusted code that later needs more
(WiFi coming up) can still find less free (see "When the system process
itself can't allocate" below for what happens then). The free-memory query
costs about 1.6 us on a classic ESP32 (`heap_caps_get_free_size` sums the
free counters of the registered heaps without a lock), once per message to
or from a sandbox and per growth of a sandbox's heap: under 0.2 % of an
RPC call (2.5 ms at best between sandbox and trusted provider); it is not
cached. On the host the levels work on a simulated system heap
(`-Xsandbox_heap_floor`, `-Xsandbox_system_heap`) that holds the heaps of
all sandboxed processes (each counts itself when it starts, when it grows
and after its collections, and is removed when it ends; before, a sandbox
whose heap neither grew nor was collected was never counted) and the
messages charged to the floor (tests/sandbox/heap-floor-test.toit).

In detail:

- **Starting a sandboxed container.** `programs_registry.spawn` (and
  `snapshot.launch` on the host) refuses a sandboxed start with
  `QUOTA_EXCEEDED`, before allocating anything, when the system heap has
  less free than the growth mark plus what a start needs
  (`CONFIG_TOIT_SANDBOX_START_KB`, default 16; host `-Xsandbox_start_bytes`)
  (`Process::sandbox_start_check`). Short of memory, the primitive first
  fails with `CROSS_PROCESS_GC`: every process is collected (the sandboxes
  give their free heap pages back) and the start is tried once more; only
  then is it refused. A start never stops another sandbox. Before, the
  initial heap page, method
  table, globals, process and group of a (re)started sandbox were taken
  however little was left: in a two-worker device run a worker that kept
  dying of `OUT_OF_MEMORY` was restarted 4 times in 5 seconds with the
  system heap at 1-5 KB. A program whose sandboxed runs keep dying after
  running out of memory (a run that ends with a nonzero exit value after an
  allocation of its group failed) is also restarted with a delay: its next
  sandboxed start is refused for 1 s after the end of such a run, doubling
  for each such run in a row up to 32 s, reset after 60 s without one
  (`SandboxRestartDamper` in `src/out_of_memory.h`, keyed by the program
  id). A run that handles its out-of-memory errors and ends normally doesn't
  count. Each refusal prints `[sandbox start refused: ...]` with the reason.
  Trusted containers are not affected. Test:
  tests/sandbox/sandbox-start-floor-test.toit.
- **Messages to and from sandboxes.** A message queued at a sandboxed
  process, or sent by one (a messaging-restricted sender), is refused when
  it would leave less than the floor free
  (`Process::message_floor_allows_locked`), except a message from a trusted
  sender to a sandbox whose mailbox is empty (so the sandbox runs and
  learns of what it lost, see "Replies that can't be sent"). The sender
  gets the outcome of a full mailbox: `QUOTA_EXCEEDED` for a sandboxed
  sender, a dropped message (`process_send` returns false) for a trusted
  one. Before, these messages were bounded only by the mailbox quotas
  above (on a device 4 x 32 KB from trusted senders per sandboxed
  receiver, more than the free heap with WiFi up); in the two-worker device
  runs 27-37 KB of message buffers (~220-byte "external byte array"
  allocations, the tag of message buffers) appeared and stayed just before
  the trusted controller ran out of memory, most likely its replies queued
  at a worker that kept a message it could not handle while it kept
  calling. Test: tests/sandbox/reply-to-full-sandbox-test.toit. Below the
  growth mark only memory the sandboxes don't hold (messages, the trusted
  side, a WiFi transient) keeps the system heap under the floor, and part
  of it can be garbage in the heap of a process that is idle and so never
  collects it. A send refused at the floor therefore collects, trying hard
  (their free heap pages go back), the processes that are idle and haven't
  run for a second, at most once a second (`Process::take_floor_refusal`,
  `Scheduler::collect_idle_for_floor`, called by `process_send`). Busy
  processes are left alone: a first version made the next collection after
  a refusal one of every process; it compacted the busy sandboxes and the
  system process every second while the floor refused (WiFi rounds), and
  their pages, given back and taken again, fragmented the system heap (the
  largest free block 8-12 KB instead of 20-24 KB): in two of three soaks
  replies were lost (22 and 20 exits with 244) and installs failed in the
  verifier, which stopped the workers (8 evictions). Before, a refused send
  triggered no collection, and a
  sandbox's own collections collected only its own heap (it needed no new
  pages): in a two-worker device soak (floor-stall round,
  opentoit-sandbox-artifacts/floor-stall/README.md) both workers made no
  progress for two minutes after a WiFi round, with 15,320 bytes free, 1 KB
  under the floor: they kept calling, and each of about 26,000 calls per
  worker was refused within microseconds, while the idle trusted
  controller held 28 KB of heap of which about 9 KB were garbage; the stall
  ended when the controller woke for its next install and collected (its
  heap shrank to 16 KB). Test: tests/sandbox/floor-collection-test.toit (an
  idle sandbox holds the garbage there: the host's simulated system heap
  holds only sandboxed heaps). On the device (one worker, 2 h), the
  worker's sends were refused only in one burst while WiFi came up (325 of
  522,862); shorter runs saw 0 to 5,829 at the first connect.

Still not covered: a sandbox's resources (bounded by the quotas above and
the resource-group limit).

An allocation that still fails after the collections prints a heap report
(`report_allocation_failure` in `src/out_of_memory.cc`; on a device
`OS::heap_summary_report` walks the whole heap and prints for about 100 ms;
on the host it is one `Out of memory process` line). A sandbox at its quota
or at the floor can fail allocations continuously, and each failure printed
a full report (397 in one device run, followed by a hang). The reports of
every process group but the system process's are therefore rate-limited:
the first failure is reported, then at most one report per group every 10
seconds; the failures in between are only counted, and the next report is
preceded by `[out of memory: N more failed allocations of process group G
since its last heap report]`. The system process is always reported
(tests/sandbox/oom-report-rate-test.toit, tests/ctest/out-of-memory-report-limiter-test.cc).
The report's walk of the processes copies what it prints (pid, program id)
under the scheduler lock: it used to print from process pointers after the
lock was released and read a process that had terminated meanwhile (a
LoadProhibited crash on a device; tests/ctest/process-chunk-walk-test.cc).

When the system process itself can't allocate after the collections, it
restarts the device (`Out of memory in system process`, `OS::out_of_memory`;
the host VM aborts). In the 8-hour device soaks that was the main cause of
restarts, every time in starting an installed container right after an
install (format 1: `out of memory in primitive 34:1`, programs-registry
`spawn`; format 2 likewise). The primitives the system process calls while
it serves a request for another process now fail instead: they mark their
call (`ObjectHeap::set_allocation_failure_recoverable`), and an allocation
failure of a marked call, after the usual collections and the last attempt,
throws an out-of-memory error into the system code
(`[out of memory in system process: the operation fails, no restart]`: the
failed attempt, printed for each one, also when a retry or the relief below
then succeeds; in a worker + hog soak the line came at the first WiFi
connect, the relief stopped the hog and WiFi connected 3 s later). The
system code fails the request after one more attempt 100 ms later
(`with-out-of-memory-retry_`, `system/out_of_memory.toit`):

| Request | Primitives | The requester gets | What is undone |
|---|---|---|---|
| start a container (`containers.start`) | `programs-registry.spawn` | `OUT_OF_MEMORY`: the container is refused (`Container.start`); a refused run-critical container still ends the system. Not at boot: a boot container that can't be started for lack of memory ends the system with exit value 1 (`system/boot.toit`, no retry), which restarts a device, so that a firmware that isn't validated yet is rolled back (tests/sandbox/boot-oom-test.toit; for a while it was refused like one the verifier rejects, and the device kept running without it) | nothing to undo: a failed spawn frees what it allocated |
| open an image writer | `flash.reserve-hole`, `image.writer-create` | `OUT_OF_MEMORY` | the registry's hole is adjusted only after the reservation exists; the reservation is closed if the writer can't be created |
| commit an image | `image.writer-commit` (tried 4 times, as for the verifier's `OUT_OF_MEMORY`, then with sandboxes stopped, see below), then `flash.get-header-page` | `OUT_OF_MEMORY` | a committed allocation whose header page can't be read back has its header page erased (`FlashAllocation.committed`): no valid allocation unknown to the registry is left in flash |
| storage regions and flash buckets | `flash.reserve-hole`, `flash.allocate`, `flash.get-header-page`, `flash.get-all-pages`, `flash.grant-access`, `flash.partition-find`, `flash-kv.init`, `flash-kv.read-bytes`, `flash-kv.write-bytes`, `flash-kv.delete` (the VM's allocations and NVS's `ESP_ERR_NO_MEM`; an allocation NVS does not check, toitware/toit#961, is not covered); `flash.region-open` and `flash.region-is-erased` are marked too, but they run in the requester's own process, where an allocation failure never restarts the device | the call throws (`OUT_OF_MEMORY`, `MALLOC_FAILED` or `ALLOCATION_FAILED`) | as above; a bucket's cached entries change only after the new allocation is written (before, a failed set left the new value in the cache) |
| WiFi connect, establish and scan (the network service) | `wifi.init`, `connect`, `establish`, `setup-ip`, `set-hostname`, `get-ip`, `init-scan`, `start-scan`, `read-scan`, `ap-info`, `disconnect-reason` (its caller reports "unknown (out of memory)" instead of the reason) (the driver's `ESP_ERR_NO_MEM` included) | `OUT_OF_MEMORY` (connect, establish) or `MALLOC_FAILED`/`ALLOCATION_FAILED` (scan): the connect fails, the device keeps running | a registered resource is unregistered, the driver and the netif are deinitialized by the failing primitive; `NetworkState.up` disconnects a module whose connect failed; a read scan whose records were taken has lost them |

The WiFi driver needs about 65 KB to come up (63 KB free with WiFi up on a
classic ESP32, 128 KB before). A fixed floor can't cover that transient:
when sandboxes have grown before WiFi connects, the driver's allocations
failed and the system process restarted the device at every boot's first
WiFi connect (device runs with three workers, or one worker and a
container allocating until refused: 6 and 12 restarts). A failed driver
initialization also keeps memory (ESP-IDF: `wifi_init: Failed to deinit
Wi-Fi driver (0x3001)`): with three workers, five failed attempts (the
first, the retry, one after each stopped sandbox) left about 70 KB with no
sandbox running, and WiFi failed for good. The WiFi connect then stopped
sandboxes already before its second attempt, until 64 KB were free
(`--relieve-until-free`, removed again, see below).
What a failed initialization keeps is the driver's static RX buffers
(`CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM`, 1,664 bytes each on a classic
ESP32): ESP-IDF prints `wifi:Expected to init 10 rx buffer, actual is N`,
and its error path can't deinitialize the half-initialized driver, so the
N buffers it got stay allocated until the next restart. That was all of
the run-to-run variation of the system memory the sandboxes could not use
(the "untagged" row of the heap report after the first WiFi round: 48.7 KB
in runs without a failed initialization, 1 to 12 buffers more in the
others, one run 38 buffers and no WiFi at all; wifi-memory round,
opentoit-sandbox-artifacts/wifi-memory/README.md). The first
start of the driver also must not run out of memory: it allocates the PHY
calibration data in the WiFi task, and ESP-IDF calls `abort()` if that
fails (`phy_init: failed to allocate memory for RF calibration data`;
seen twice, once right after an initialization that took the last of the
memory). The first initialization therefore first allocates and frees the
RX buffers and six 4 KB blocks, and the first start three 4 KB blocks
(`wifi_driver_init_memory_available`, `wifi_driver_start_memory_available`
in `src/resources/wifi_esp32.cc`); if that fails, the call fails with
`MALLOC_FAILED` before the driver has allocated anything, and the relief
below makes room before the next attempt. Once initialized, the driver is
never deinitialized: its resident memory (about 19 KB untagged plus 11 KB
tagged "wifi" with the 6 static RX buffers of the classic ESP32, 25 KB
untagged with ESP-IDF's default of 10) is held from the first connect on,
WiFi up or not.

Since a failed attempt keeps nothing, the WiFi connect uses the ordinary
relief below (one sandbox stopped, then another attempt) instead of
stopping sandboxes until 64 KB were free. The free-memory target stopped
sandboxes the connect didn't need: the memory a stopped sandbox frees is
above the growth mark, so the remaining sandboxes grow into it until the
system heap is back at the growth mark, and the target receded while it
was waited for. In a worker + hog soak on a classic ESP32 (diagnostic build
of the heap-growth-relief round) the free heap was 28 KB at the failed
first initialization, 77.6 KB 27 ms after the hog was stopped and 58.6 KB
after 135 ms, the worker having grown by about 19 KB; the loop then
stopped the worker as well (free 85 KB). Without the diagnostics the
worker was stopped with the hog in 11 of 24 boots (3 of 6 with the
firmware of 75d0072dc, 8 of 18 with builds of 0bc096254: an old defect,
also in earlier rounds), although the connect needed only the hog's
memory; with the ordinary relief in none of 20 (each time the hog alone;
WiFi came up in 18, the other two fell in a half hour in which one board
associated with no firmware). The
attempt after a stopped sandbox decides instead: the probe tells at once
whether the driver can come up, and a failed probe keeps nothing.

Where the first connect puts the driver's resident memory also decides the
largest free block of the system heap for the rest of the boot. In
one-worker soaks on a classic ESP32 (heap-growth-relief round, 46 boots of
nine builds whose first connect worked) the heartbeat's largest free block after the
first connect stayed either at 20-36 KB or at 8-16 KB for the run, with the same
free memory and the same heaps (the worker 16-36 KB, mean 23-25 KB, in
both outcomes; device-confirm-1130 had read its first heap report, taken
while the worker was still growing at start-up with 97 KB free, as a
48 KB worker). Which outcome a boot gets follows from the heap at the
moment of the first connect, a matter of start-up timing: in most
fragmented boots the worker had just collected (16-40 KB of heap, 64-93
KB free, often in one block), the driver's resident blocks and the
worker's regrowth then shared that block, and the connect's transient
took the heap below the floor (with 0bc096254 the floor collection counted
a refusal during the first connect in 6 of its 8 boots at 8-16 KB and in
3 of its 15 others, all three at 20 KB); where the worker held 45-57 KB at
that moment, the block it later gave back stayed whole. Builds of
identical sources gave 0 of 3 and 2 of 3 boots at 8-16 KB, the firmware of
75d0072dc built in this round 1 of 6, 0bc096254's 5 of 7, 75d0072dc's own
envelope (its SDK and images) 0 of 9: the commits between them don't
decide it, and neither does the Toit library (0bc096254's firmware with
the library of 75d0072dc: 1 of 4).

The heap allocator on these devices (cmpctmalloc) places Toit heap pages,
large mallocs and the pages of its small-allocation arenas alike first fit
from the lowest address; the diagnostic map of the heap's pages (Kconfig
`TOIT_HEAP_PAGE_MAP`, with the heartbeat and every heap report) shows the
driver's blocks landing in the holes the process heaps leave high in the
heap at the first connect and splitting its top for the rest of the boot.
Kconfig `TOIT_WIFI_INIT_AT_BOOT` makes the placement deterministic: with
"always" the driver is initialized at boot, before the first container
starts, and its memory lies with the boot allocations at the bottom of the
heap; with "configured" only when the firmware's configuration
(`toit tool firmware flash --config`) names a WiFi network (a non-empty
"wifi.ssid"; a network stored later at run time is not seen and the driver
then starts at the first connect as before). Measured on the classic ESP32
(page-placement round, two-worker soak, both rig boards, 240 s boots: the
heartbeat's largest free block after the first connect): with the default
collector 8 of 8 boots at 20-32 KB (medians 20, 24, 24, 24, 28, 28, 28, 32
KB, never below 20 KB) against 5 of 8 at 20 KB and 3 at 8-12 KB with the
driver started at the first connect; in 30-minute soaks 20-24 KB medians
(55 of 56 heartbeats at 20 KB or more), no "verifier: out of memory", no
relief eviction. With the proved collector for every process (lower free
memory, 20-26 KB) 12 KB in 8 of 8 boots against 8-12 KB, and in two
30-minute soaks 0 and 1 verifier out-of-memory lines and no eviction
against 4 and 15 lines and 1 and 3 evictions. Throughput, the WiFi
download and installs are unchanged once WiFi is up (the soaks' calls per
minute after the first three minutes equal; before the first connect the
base has the driver's memory free). The cost: the free memory is about 38
KB lower from boot (heartbeat at t=0: 81.8 against 120.2 KB) instead of
from the first connect, which a device that never connects pays for good;
flash +0.2 KB. The default is "configured": the driver starts at boot only
in a firmware that names a WiFi network (a firmware without one, or a chip
without WiFi, is unchanged); "never" (start at the first connect) and
"always" stay selectable. It is an ESP-IDF heap workaround, so it lives in
the ESP32 port only.

Sandboxed containers lose first: for requests of trusted code and the
system's own operations (the WiFi connect and establish, the start of a
trusted container, opening an image writer and committing it; never the
start of a sandbox),
`with-out-of-memory-retry_ --relieve` stops the running sandboxed
containers one at a time after the retry failed, the one reserving the
most memory first (`ContainerManager.evict-sandbox_`; a critical
container never), each followed by another attempt, and fails the request
only when none is left (`[out of memory in system process: stopping
sandboxed container G (N bytes)]`). The clients of a stopped sandbox see
the exit code 243 (`containers.EXIT-EVICTED`). A trusted controller that
restarts it is refused while the memory is short (the start floor above).
Asking the sandboxes to give memory back before stopping one needs no
request: each failed allocation was already tried again after a
collection of every process (which returns their free old-space pages).
Not done: restarting the stopped sandboxes when the operation is over
(left to their trusted owner, which the start floor and the restart delay
pace), stopping by an explicit priority (there is none; the largest goes
first), and relief for the system process's own Toit allocations (its
objects, the RPC broker, DNS lookups in the system process), which still
restart the device. Host test: tests/sandbox/system-oom-relief-test.toit
(with the container start failing twice, one of two running sandboxes is
stopped, the trusted start succeeds and the other sandbox keeps running;
before the relief, the start failed; with the commit failing in all four
tries, the same: commit:16). The commit relief came with the
floor-fix round: with three workers every install had failed in the
verifier at commit (7 of 7, `out of memory: not verified`), the opening of
the writer having relief but not the commit. The WiFi part is compiled
for the ESP32 only.

Every other allocation failure of the system process (its own objects, the
RPC broker's messages, the services' bookkeeping) still restarts the
device: there the system process can't continue in a known state. Host
test: tests/sandbox/system-oom-request-test.toit, with
`-Xinject_system_oom=SITE:N` (host only), which fails the next N
allocation attempts at a site of the system process; before, the VM
aborted.

Silence at the limit: two device runs at the limit ended without output
and without a dead-lock reboot. The only hang detector on the classic
ESP32 is the dead-lock check of the scheduler's tick (a process running
for 10 s without progress), which runs on the main task under the
scheduler lock; no watchdog is armed (`OS::feed_watchdog` does nothing
there, the task watchdog is not initialized, the interrupt watchdog is
off). So a silence is either a live device whose printing containers ended
(the trusted controller died of `OUT_OF_MEMORY`, and the memory it freed
ended the sandboxes' failures and their reports) or a hang that keeps the
tick from running (the scheduler lock held by a blocked thread, or the
main task's core starved by the higher-priority WiFi, lwIP or event-loop
tasks); a primitive of the system process that blocks forever (an ESP-IDF
WiFi call waiting for a WiFi task that failed to allocate, in
`wifi-close_` -> `WifiResourceGroup::tear_down` -> `esp_wifi_stop`)
would be caught by the tick, unless the tick itself is blocked.
`CONFIG_TOIT_HEARTBEAT_S=N` (default 0) prints a heartbeat line every N
seconds from the tick and every process end, so a device run can tell
these apart.

The heap report of an allocation that failed in a primitive names the
primitive (`out of memory in primitive M:I`, module and index of
`src/primitive.h`); format 2 printed `0:0` for every primitive before
(`v2_primitive_failed` didn't pass them on). On the host the one-line
report prints the marker too.

### Mailbox shares

The mailbox quotas of a messaging-restricted sender (a sandbox) protect
every receiver, including the system process and trusted providers, from
being flooded. They are counted per sender group and receiver: each
mailbox keeps, for each sandboxed group with messages in it, that group's
share (`SenderShare`, `Process::shares_`), and a message from the group is
admitted only if

- the share stays within the group's quotas (`max_mailbox_messages`,
  `max_mailbox_bytes`) and, at a receiver that has mailbox quotas of its
  own (a sandbox, or a trusted container launched with quotas), within the
  receiver's quotas: one group takes at most a quarter of a bounded
  mailbox, which holds 4 x the receiver's quotas (`RECEIVER_FACTOR`);
- at a receiver with mailbox quotas, all sandboxed groups' messages
  together stay within 3 x the receiver's quotas (`RECEIVER_FACTOR - 1`,
  `Process::restricted_count_`, `restricted_bytes_`): a quarter of the
  mailbox always remains for trusted senders, RPC replies to the receiver
  among them.

At a receiver without mailbox quotas (the system process, and every
trusted process launched without quotas) there is no bound on the
sandboxed messages of all groups together: each group is bounded by its
own quotas only, and on the ESP32 and the EC618 the sandbox heap floor
bounds them all (a Zephyr build has no floor; an aggregate there is
exactly the lockout described below). An untrusted sender gets
`QUOTA_EXCEEDED`; for a trusted sender a message to a full mailbox is
dropped (`process_send` returns false), so a sandbox can't make the system
process throw (an RPC reply to a sandbox is replaced by an error reply,
see below; a reply to a full trusted mailbox is lost and the caller waits
for its own timeout). On the ESP32 and the EC618 the sandbox heap floor
bounds these messages further (see "Quotas"; a Zephyr build has none).

What a message costs: its byte count is its encoded size and out-of-line
data plus a fixed overhead for the memory around it that the encoding
doesn't contain (`SYSTEM_MESSAGE_OVERHEAD`, src/messaging.h): the
`SystemMessage` object, the message header and the two heap blocks'
headers, 64 bytes on 32-bit targets and 120 on 64-bit hosts. So
`max_mailbox_bytes` bounds the memory the messages take, not only their
contents (before, 64 one-byte messages counted 64 bytes and took about
4.1 KB). Not counted: each out-of-line block's table entry and heap block
header (16 bytes on 32-bit targets, at most 8 blocks per message), and the
error replies the VM queues for refused replies (see below).

What this gives:

- One sandbox can't lock others out of a receiver: its messages fill only
  its own share (`mailbox-quota-scope`, `rpc-reply-full-mailbox`); at a
  receiver with quotas, three groups together can fill the sandboxes'
  three quarters (see below).
- Sandboxes can't lock trusted senders out of a receiver with quotas: a
  quarter of its mailbox stays for them (`mailbox-receiver-aggregate`).
- A receiver that doesn't process its messages holds only the shares in
  its own mailbox: the senders can still reach every other receiver, the
  system process included (printing, service discovery, RPC replies to
  other clients) (`mailbox-quota-scope`, `mailbox-stuck-client`). A client
  that doesn't process its replies fills only the provider's share of its
  own mailbox; a sandboxed provider's broker retries each such reply for
  5 s in one of its processing tasks (at most `MAX-TASKS`, 16, in
  `lib/rpc/broker.toit`), so the stuck client delays the provider's other
  clients by up to 5 s only while it has `MAX-TASKS` replies pending
  (only trusted clients can be that client: sandboxes don't discover
  sandboxed providers).
- Memory: a sandbox group can have at most its quotas queued in each
  mailbox it may send to: the system process, its own group (one process)
  and the live processes it holds grants for (at most `max_send_grants`,
  64). Sandboxes can't send to each other (see "Providing services is a
  privilege"). On a device with T trusted processes (the system process
  included) the sandboxes' messages take at most G x (T + 1) x
  `max_mailbox_bytes` (and as many times `max_mailbox_messages` messages),
  where G counts the sandbox groups that still have messages queued
  anywhere, alive or exited: a group's queued messages stay in the
  receivers' mailboxes after it ends, and a restarted container is a new
  group, so a container restarted k times while a receiver is stuck counts
  k times. At a receiver with quotas the sandboxes together take at most
  3 x its quotas, whatever G is. Add a 16-byte share (24 with its heap
  block header) per group and receiver with queued messages, freed with
  the last of them. The messages trusted senders queue at sandboxes take
  at most N x (4 x `max_mailbox_bytes` + 8 error replies) for N live
  sandboxes. With the device defaults (16 KB, 64 messages) G = 2, T = 3
  gives 128 KB of sandboxed messages, more than a classic ESP32 has free:
  there the sandbox heap floor is the bound that holds, nothing sandboxed
  takes the last 16 KB (the ESP32 and the EC618 have the floor; a Zephyr
  build has none, so there only the quotas bound these messages).

What a hostile sandbox can still do:

- Queue its quota in every receiver it may send to that doesn't keep up
  (with one budget per sandbox over all receivers it was one quota in
  all; that budget let any receiver that doesn't process its messages
  take away everything the sandbox could send, see below). On an ESP32
  or an EC618 that reaches the floor first (a Zephyr build has no floor): below it every message to or from a
  sandbox is refused, the other sandboxes' messages (and prints) too,
  until memory comes back (the refused send collects the idle processes,
  see "Quotas"). The floor is one pool for all sandboxes.
- At a receiver with mailbox quotas of its own, three sandboxed groups
  together fill the sandboxes' three quarters; a fourth group (alive, or
  exited with messages still queued there) is then refused at that
  receiver until the receiver processes messages. Trusted senders keep
  their quarter. One group alone takes a quarter.
- At a receiver without mailbox quotas (the system process, or a trusted
  provider launched without quotas) that doesn't keep up, every group
  queues its full quota: nothing bounds the groups together there but the
  floor, on the ESP32 and the EC618 (on a Zephyr build nothing).
- Leave its messages behind (accepted and documented, not fixed: review of
  fix/hardening-dec26, O2): when a group ends, its messages stay queued in
  the mailboxes of receivers that haven't processed them, with their
  shares, and count toward the receivers' totals. A container that its
  owner restarts while a trusted receiver is stuck adds a group each time
  (G above). If a restarting sandbox next to a stuck trusted process
  becomes a product case, the plan is one of: drop a group's still-queued
  messages from the other mailboxes when the group ends (one walk over the
  processes at group end), or key the shares by the container's image id
  (the service identity) so that a restarted container reuses its shares.

The rule has changed three times. Before 2026-12-26 the quotas were
counted per receiver over all sandboxed senders together: one sandbox that
filled a slow receiver's mailbox locked every other sandbox out of it (the
owner's recorded position was to keep that bound until per-sender
accounting was investigated). Commit 8d4f22061 (T2.4) replaced it by one
budget per sender group over all receivers (`MailboxBudget`): a receiver
that didn't process its messages then held the sender's whole budget,
after which the sender could send nothing to anyone (its `print` and its
service discovery threw `QUOTA_EXCEEDED`), and a client that didn't
process its replies used up a sandboxed provider's budget so that it
served no one (review of 2026-12-29,
opentoit-sandbox-artifacts/review-2026-12-26-commits). The shares
(fix/hardening-dec26) keep the per-sender part; the first version of them
removed the aggregate per-receiver bound over all sandboxed senders, so
that four groups (exited ones included) filled a bounded receiver and its
trusted senders' messages were dropped (review of 2026-12-30,
opentoit-sandbox-artifacts/review-hardening-dec26, O1). The aggregate is
back at receivers with quotas, at three quarters of the mailbox instead of
one sender quota; at receivers without quotas it is gone. The cost on a
classic ESP32 is in opentoit-sandbox-artifacts/fix-hardening-dec26/README.md.

### Replies that can't be sent

An RPC reply is an ordinary message: it counts against the quotas, and
sending it can fail. The broker (`RpcBroker.send-reply_` in
`lib/rpc/broker.toit`) never lets that failure escape: before, the
exception escaped the RPC processing task and terminated the provider
process. What a client whose reply can't be sent observes:

| Provider | Why the reply can't be sent | What the provider does | What the client observes |
|---|---|---|---|
| any | it can't be serialized, or it exceeds the provider's `max_message_bytes` (trusted containers can have that quota too) | sends a short exception reply with the error | the call fails (`QUOTA_EXCEEDED`, `SERIALIZATION_FAILED`, ...) |
| trusted | the client is a sandbox and its mailbox refuses the reply (full, or the sandbox heap floor) | nothing: the send returns false, the provider is never blocked; the VM queues an error reply `[id, true, "QUOTA_EXCEEDED", null]` in its place (`Process::queue_reply_notice_locked`, the id read from the refused reply); these may exceed the quotas by 8 and the floor by 1 KB (all sandboxes together); beyond that the sandbox is ended with exit code 244 (`containers.EXIT-REPLY-LOST`, `Process::lose_reply_locked`; before: the reply was dropped) | the call fails with `QUOTA_EXCEEDED` once the client processes its messages (before: no reply, the call waited until its own timeout); beyond the allowance the sandbox ends (244) and its trusted owner sees the exit code (before: the call waited forever; a device worker waited 98 minutes); tests/sandbox/reply-lost-test.toit |
| sandboxed (granted to provide services) | the provider's share of the client's mailbox is full (its own messages: replies or other messages the client hasn't processed), or, if the client has mailbox quotas, the sandboxes' three quarters of its mailbox or the whole mailbox (see "Mailbox shares") | retries with an exponential backoff (1 ms to 100 ms) for 5 s, then sends the exception reply, then drops it | the real reply, once the client processes its messages; after 5 s the call fails with `QUOTA_EXCEEDED`, or, if the share is still full, waits until its own timeout |
| sandboxed | the reply exceeds the provider's quotas | the same: a sandbox can't tell a reply that is too large from one to a full mailbox (both `QUOTA_EXCEEDED`) | the call fails with `QUOTA_EXCEEDED` after 5 s |

A trusted provider never retries: a sandboxed client that doesn't process
its messages must not hold the provider's processing tasks. The retries
of a sandboxed provider slow down only the sandbox (each one holds one of
its processing tasks); they stop early when the client cancels the call
(its timeout sends a cancel) or goes away. The traffic between trusted
processes is unchanged, except that a reply that can't be serialized or
exceeds a quota fails the call instead of terminating the provider.

A request or reply can also be lost to memory exhaustion at the receiver:
the task that processes the messages takes the decoded message from the
mailbox and then runs its handler (`Rpc.on-message` for a reply,
`RpcBroker.on-message` for a request), which needs stack and may need to
grow it or allocate. Before, a handler that ran out of memory lost the
message (the exception was swallowed with the other handler exceptions), and
the caller waited forever (the soak workers on a small device; since
1a19d3df only the caller itself got the error, not when another task
processed the reply, and lost requests stayed lost). Now
(`process-messages_` in `lib/core/message_.toit`):

| Where | Out of memory in | What happens | What the caller observes |
|---|---|---|---|
| client | the reply handler | the reply is kept (`deferred-message_`) and handled again, first, by the next message processing; a task of the process gets `OUT_OF_MEMORY` (below) | its reply, once memory is back; if it gets the error itself (it processes messages while it waits; which task gets the error: below), the call fails with `OUT_OF_MEMORY` |
| provider | the request handler, before the request is enqueued | an `OUT_OF_MEMORY` error reply, sent from a preallocated reply list (`RpcBroker.on-out-of-memory`); if even that message can't be allocated, the request is kept and handled again as above | the call fails with `OUT_OF_MEMORY` (or gets its reply) |
| provider | the request handler, after the request was enqueued | nothing more: the request is processed (the broker records the last enqueued request, so a kept request is not enqueued twice) | its reply |
| provider | building or sending the reply (processing task) | the full reply is retried with the backoff of a full mailbox for 5 s, then an `OUT_OF_MEMORY` error reply is retried (at most 1 s apart) for 10 s (`RpcBroker.send-out-of-memory-reply_`) | its reply, or `OUT_OF_MEMORY`; no reply only if the provider can't allocate a short message for 15 s |
| provider | taking the next request from the queue (processing task) | marks the request as being processed before it unlinks it; on the error it yields and tries again | its reply |
| either | the processing itself, before the handler ran (decode, the handler's first frame) | a message that can't be decoded stays in the mailbox (VM, unchanged); one that was taken is kept as above | as above |

While a message is kept, the other messages stay in the mailbox (as behind
one that can't be decoded), also the ones of timers. A message processing
that ends with a kept message is an out-of-memory error for the process. Which
of its tasks gets it:

- A task that processes the messages when no other task of the process runs
  gets the error. So a process with a kept message can't go to sleep.
- A task that yields or suspends while other tasks of its process run
  leaves the error to them: a task that caught the error and waited again
  would otherwise spin without letting the tasks run that may free memory.
- A suspending task that the kept message itself resumes takes the error
  after all. (A reply handler that leaves the monitor in which the callers
  wait resumes them all, so the callers could leave the error to each other
  forever.) It lets the other running tasks run first. If it has to wait
  again after that and the message is still kept, its wait fails with
  `OUT_OF_MEMORY`, also when another running task would free memory later
  (`Task_.suspend_`, `__Monitor__.try-await_`;
  tests/rpc-reply-oom-tasks-test.toit, tests/rpc-oom-liveness-test.toit,
  tests/kept-message-wait-test.toit).
  This concerns a wait for a condition in a monitor that no other task
  holds. A wait to enter a monitor, or in one that a suspended task holds,
  goes on without the error; the message handlers of the RPC library only
  enter monitors that are never held by a suspended task.
- A task that makes a call lets the other running tasks run, and gets the
  error if a message is still kept after that (`Rpc.invoke`, below).

The first, second and last of these rules also hold for a message that can't
be decoded for lack of memory.

No task gets the error while two or more tasks of the process run without
ever waiting (they only yield) and none of the others calls or is resumed by
the message. The message is then handled again at every yield, but until that
succeeds the process receives nothing: its sleeps and timeouts don't end
either. Other processes notice it only as they notice any process that is
busy and at its heap quota (its CPU time and its collections).

A task that ends while other tasks of its process run doesn't end the
process with the error (`Task_.evaluate_`). A task that ends while all the others
are suspended processes the messages for them until one of them runs
again; if a message is kept there, the error ends the process as an
uncaught exception does (exit value 1, the trace names
`process-messages_` in `Task_.evaluate_`): there is no frame of the program
on that task to catch it, and waiting instead could wait forever, invisibly.
That is how sandboxed soak workers ended at WiFi connects (floor-stall
round, opentoit-sandbox-artifacts/floor-stall/README.md): a short task of
the worker ended while the main task waited for a reply, and the short
task's stack couldn't grow to run the reply handler (the worker's heap at
the growth mark). Where the waiting task processes its own reply, the call
fails with `OUT_OF_MEMORY` and the program catches it (each of those
workers caught about five such errors a second).
A call made while a message is kept can't take its reply either: the reply
would wait in the mailbox behind the kept message, in the system's memory
(not in the process's heap, so the growth mark doesn't stop it). Before,
such a call sent its request anyway and failed with `OUT_OF_MEMORY` while it
waited, so a program that caught the error and called again piled up one
reply per call. That made scenario b of the device soaks (two sandboxed
workers calling a trusted controller on a classic ESP32) unstable from run
to run (two-worker-stability round,
opentoit-sandbox-artifacts/two-worker-stability/README.md): during a WiFi
connect (or right after its restart) a worker whose stack couldn't grow
piled up 10 to 18 KB of replies (13 to 29 replies of 0.5 to 1 KB) within
one to four seconds; that took the system heap
from the growth mark to the floor, so neither worker could grow to handle
its messages and both workers' sends were refused; then the controller's
replies were refused, the error replies used up the 1 KB reserve below the
floor and the worker was ended with 244. Its restart started in the same
shortage (the other worker had grown into the freed memory) and did the
same within seconds: 11 to 25 deaths with 244 in 45 minutes in 5 of 18
soaks, from the first such death to the end of the run. Now a call
processes the pending messages first, lets the other running tasks run if
that runs out of memory, and, while it still does after that, fails with
`OUT_OF_MEMORY` before its request is sent (`Rpc.invoke` in
`lib/rpc/rpc.toit`; tests/sandbox/kept-message-call-test.toit): the
error is the same and retryable, but nothing piles up. In 12 soaks of 30
minutes (the two boards alternating), without the change 27 workers were
ended with 244 in 3 of 6 soaks, at 5,109 to 5,527 calls a minute; with it
none in 6 soaks, at 5,637 to 5,710 calls a minute, and no worker went more
than 17 s without progress. A sandbox that sends
anyway (without the library) is still bounded by its quotas and the floor,
and ended with 244 as described above.
The exception of a handler that fails for another reason is traced as
before, but the trace now goes to the system process directly while the
process processes its messages (`send-trace-message` in
`lib/system/trace.toit`): its lookup of the trace service was an RPC call,
whose reply only the message processing it was part of could have taken
from the mailbox, so the process stopped processing messages for good
(tests/trace-in-message-handler-test.toit).

None of these paths can be driven by a sandboxed client: the handlers drop
malformed messages without throwing, so they only fail when the receiver
is out of memory (which one small message of a sandbox can cause in any
trusted receiver, whatever memory is free: "Known gaps", the item on
maps in one page); a kept message is handled again with bounded work; the
provider's retries hold one processing task (of the 8 a sandboxed client
may use) for at most 15 s; and the system process never gets there, since
it restarts the device when it is out of memory (except in the primitives
of the requests it serves for others, whose failure fails the request: see
"When the system process itself can't allocate" above). Exempting replies from the
quotas was rejected for the reasons below; a reply that a trusted provider
can't deliver to a sandbox's full mailbox is replaced by a small error
reply within a fixed allowance (the table above), so the sandbox's call
fails instead of waiting, and the trusted side's replies can't pile up
behind a sandbox that doesn't process its messages (the quotas and the
floor bound them; the provider's send never blocks).

What is left: a process can still run out of memory so thoroughly that none
of its tasks can make a call (a task's stack can't grow, and the memory is
held by a task that can't run). Its RPC processing task then ends with the
error (and the process with it, as before), or the process stays stuck
until memory comes back from elsewhere. A stress program (a provider at a
100 KB heap limit that is out of memory about 900 times per 1000 calls,
opentoit-sandbox-artifacts/liveness/progs/host/rpc-provider-oom-stress.toit)
lost a call in every run before (26 of 26); now no call is lost, 84 of 100
runs complete, in 9 the provider process ends and in 7 it stays stuck for
more than 20 s. Ending the process is visible to service clients
(`NO_SUCH_PROCESS`); being stuck is not.

On the verified core a `try` can fail before its finally code exists: the
TRY instruction checks the room for the call of the try's block first, and
when the stack can't grow (out of memory at the quota, or a stack
overflow) it raises the error without running the finally code (format 1
links the try first, so its finally code runs). Code that changes some
state right before a `try` and restores it in the finally code keeps the
change then. A monitor's locked method took its lock that way: an RPC
worker at its heap quota kept the lock of its pending calls, the reply
handler waited for it inside the message processing, whose flag was set
the same way and stayed set, and the worker yielded forever with the reply
in its mailbox (three scheduler threads at 100 % CPU, no
`OUT_OF_MEMORY`). The lock, the message processing flag, `critical-do`'s
critical count and deadline and `with-deadline_`'s deadline are now
changed inside their `try`
(tests/sandbox/try-entry-overflow-test.toit; opentoit-sandbox-artifacts/quota-livelock).
SDK code that changes state for the duration of a `try` must do the same.

Exempting replies from the quotas was rejected: the VM can't tell a reply
from a forged `SYSTEM_RPC_REPLY` (`forge-rpc-reply`), so an exemption
would let a sandbox queue unbounded memory in any receiver it may send
to. Charging replies to per-request credits in the VM would bound that,
but forged replies would use up the credits, so the broker would still
have to handle the failure.

Service providers bound what a sandboxed client can make them hold. These
limits live in the Toit libraries and apply to sandboxed clients only:

| Limit | Value | Enforced in |
|---|---|---|
| unprocessed RPC requests of one sandboxed process in a provider's broker | 8 (half the processing tasks); the same for a process that is gone, whose requests may still be in the mailbox (it has no policy any more; before, they counted as a trusted client's: tests/rpc-gone-client-limit-test.toit) | `RpcBroker` (`lib/rpc/broker.toit`) |
| open clients of one sandboxed process at one provider process | 32 | `ServiceManager_.open` (`lib/system/services.toit`) |
| services registered by one sandboxed process (only with the grant, see above) | 16 | `SystemServiceManager.listen` (`system/services.toit`) |
| pending discoveries (`discover --wait`) of one sandboxed process | 16 | `SystemServiceManager.discover` |
| size of a registered uuid, name or tag; number of tags | 128 bytes; 8 | `SystemServiceManager.listen` |

Exceeding a count throws `QUOTA_EXCEEDED` in the sandbox (a full broker
replies "Cannot enqueue more requests"), a size `INVALID_ARGUMENT`.
Registrations with values of the wrong type are refused for every
provider, and every receiver drops RPC and trace messages with a
malformed payload instead of throwing.

A process that is unknown or gone (the VM reports no policy for it, as
for the requests it sent just before it ended) is treated as untrusted
everywhere (`RpcBroker.is-untrusted_`, `SystemServiceManager.is-untrusted_`),
and the service manager registers no provider or pending discovery for it
(`SystemServiceManager.check-running_`; tests/rpc-gone-client-limit-test.toit,
tests/service-manager-gone-process-test.toit).

A process with a run-time limit is preempted after half the limit; if it
is still running at the next scheduler tick after the full limit (for
example because it is stuck in a primitive), it is killed with exit code
241. The same exit code is used when the CPU budget is exhausted. This
replaces the `PROCESS_MAX_RUN_TIME` dead-lock `FATAL` for such processes.
A kill takes effect when the running primitive returns.

`HALT 2` (deep sleep) and `HALT 3` (reset) are rejected by the verifier
in untrusted programs (see below), so such a program never starts. As a
second line of defense, an untrusted process that reaches them anyway is
terminated with exit code 242 instead of acting on the device.

A container explicitly started as untrusted through the container API is
never critical: its failure doesn't terminate the system, even if its
image has the run-critical flag.

## Firmware without sandboxes

Sandboxed containers are opt-in, and a firmware that runs only
first-party code should not pay for them. The build option `TOIT_SANDBOX`
decides whether a VM has them:

| build | option | default |
|---|---|---|
| ESP-IDF firmware | Kconfig `TOIT_SANDBOX` (menu Toit; needs `TOIT_VERIFIED_CORE`) | **off** |
| hosts (`make sdk`, CMake) | CMake `-DTOIT_SANDBOX=ON\|OFF` | on (the SDK makes the certificates of untrusted programs and runs the sandbox tests) |
| EC618 | `make ec618 EC618_BYTECODE_FORMAT=2 EC618_SANDBOX=ON` | off |

A firmware that installs or runs untrusted containers needs, besides
the format-2 lines of docs/format2-migration.md ("Devices"):

    CONFIG_TOIT_SANDBOX=y

Without the option (`TOIT_NO_SANDBOX` in the C++; also every build
without the verified core):
- an untrusted start or launch (`containers.start --untrusted`, an image
  flagged untrusted, `snapshot.launch`, `toit.run --untrusted`) fails
  with `SANDBOX_NOT_SUPPORTED` (`PrimitivePolicy::from_description`),
  before the heap-floor check and before anything is allocated;
- an install of an image flagged untrusted (`ContainerImageWriter.commit
  --untrusted`, the flash registry's program installs) that reaches the
  VM fails with `SANDBOX_NOT_SUPPORTED` (`V2Verifier::install_verdict`)
  before the image is verified or its header written: the pages written
  while it streamed in hold no image without the header, the reservation
  is freed, and the certificate block is not kept (no flash cost). Two
  commits through `ContainerImageWriter.commit` do not reach the VM: an
  image whose id is not its content id fails before, with
  `INVALID_IMAGE_ID` (`system/flash/image_writer.toit`), and an image
  identical to an untrusted one that is already installed (by an earlier
  firmware with sandbox support), committed with the same flags and data,
  is not written again: the commit returns the installed image's id
  (`ContainerServiceProvider.image-writer-commit`, system/containers.toit)
  instead of refusing it. Nothing is written, and that image's containers
  cannot start (the item above). The flash registry's program installs
  make neither check and always reach the VM;
- the verifier is not linked, nor the untrusted policy, its primitive
  tables and its verifier arity table; `PrimitivePolicy::is_untrusted()`
  (and `restricts_messaging()`, `may_halt_device()`) is a constant false,
  so the compiler drops the code behind its checks: the messaging
  restrictions and grants of restricted senders, the heap floor and the
  restart damping of sandboxed runs, the reply notices to full sandboxes,
  the field-access checks of the C++ interpreter for sandboxed processes;
- trusted programs run exactly as with the option, on the same verified
  core, and quotas for trusted containers (`containers.start --quotas`)
  still work;
- an SDK (host build) without the option can't compile sandboxed
  programs: `toit compile --untrusted` needs the verifier to check the
  program and make its certificate, and fails with "This SDK is built
  without sandbox support: it can't check or certify sandboxed
  (--untrusted) programs" (`toit.run --certify` exits with 3);
  `-Xcertificate=false` still compiles the checked code without either
  (development, tests/sandbox-off);
- certificates: only snapshots compiled with `--untrusted` carry one
  (`toit compile --untrusted`; trusted and first-party snapshots, Jaguar
  and the system image have none), and a device never keeps one in flash
  (the install verifies with it and erases its pages). A trusted-only
  deployment pays nothing for certificates with or without the option.

What it saves (classic ESP32, format 2, f2 configuration of
artifacts measure-3; sandbox-optional/README.md has the per-item list):

| | sandbox on (as before) | sandbox off | |
|---|---:|---:|---:|
| toit.bin | 1,461,680 | 1,423,424 | -38,256 |
| Jaguar margin to the OTA partition | +53,840 | +92,096 | +38,256 |
| static DRAM (free heap at boot) | 57,708 | 54,908 | -2,800 |
| IRAM used (free) | 130,442 (630) | 130,378 (694) | -64 |

Of the flash, 34.8 KB is the verifier (Rust and its C++ glue, most of
it pinned flash code on the classic ESP32), 3.5 KB sandbox-only C++. On
the ESP32-C6 the option saves 31.5 KB of flash and 2.8 KB of static RAM;
the default format-1 firmware (no core, so no sandboxes either) 4.5 KB
of flash and 2.8 KB of static RAM. On
the host the trusted benchmarks run the same number of instructions
(richards, yield, task ping-pong; RPC within the GC's run-to-run
variation).

What stays in a firmware without the option, and why:
- the run loop's policy lookup in the verified core (a compare of the
  primitive's table entry, which the core loads anyway for the arity,
  against "denied"): it is proved code shared by both configurations,
  and the table of the trusted policy denies nothing;
- the quota code (heap, mailbox, message, timer, process, run-time and
  CPU quotas): trusted containers can have quotas too;
- the sandbox code of the system process (`system/`: the policy
  validation, the sandbox print service, the service limits for
  sandboxed clients and providers, the eviction of sandboxes when memory
  is short; about 0.5 KB of bytecode in the sandbox-only methods of the
  system image, no measurable heap at rest): Toit has no conditional
  compilation, and leaving it out needs a system source per
  configuration;
- the Kconfig options of the heap floor (`TOIT_SANDBOX_HEAP_FLOOR_KB`,
  `TOIT_SANDBOX_GROWTH_HEADROOM_KB`, `TOIT_SANDBOX_START_KB`): without
  sandboxes they have no effect (`Process::sandbox_heap_floor` is 0, so
  the floor's checks fold away).

The proofs are those of the configuration with sandboxes, which the
option does not change (no Rust feature differs; docs/sandbox-guarantee.md,
1.5). `verified/check.sh` section `sandbox-off` builds the host VM
without sandboxes next to the main build, checks that the verifier is
not linked and runs `tests/sandbox-off` (the refusals, and trusted
programs and quotas still working).

## Launching untrusted containers

Host:

    toit run --untrusted program.toit          # or a snapshot
    toit.run --untrusted program.toit          # or -Xuntrusted

A snapshot for an untrusted container must be compiled for it:

    toit compile --untrusted --snapshot -o program.snapshot program.toit

Format 2 is the compiler's default (docs/format2-migration.md), and by
default it compiles first-party code, with trusted-only opcodes that the
verifier rejects in untrusted programs. `--untrusted` emits only checked
opcodes and ships the certificate. `toit run --untrusted` compiles that way
by itself.

`--untrusted` is the only option a sandboxed program needs, and it is
checked: the compiler runs the sandbox verifier on its output as its last
step (`toit.run --certify`: the certificate, then the check a launch or
a device install makes with it), so a program the verifier rejects fails
to compile, with an error naming the rejected method's source, and no
snapshot is written. It works at every optimization level, -O0
included. A snapshot compiled without the switch
is refused at launch and install (FORMAT_2_REQUIRED for format 1,
VERIFICATION_FAILED for trusted format-2 code or a missing certificate);
docs/format2-migration.md, "Trusted and untrusted compilation", has the
details.

`toit.run` passes the flag to the boot program
(`system/extensions/host/toit.run.toit`) as a third entry of the spawn
arguments; the boot program marks the application image with
`FLAG-UNTRUSTED` and launches it through `snapshot.launch`, which takes
the policy as its last argument (a kind, or a list of a kind and quotas).

From a (trusted) Toit program, on host and device:

    import system.containers
    containers.start image-id arguments --untrusted
    containers.start image-id arguments --untrusted --quotas={"heap": 100_000, "cpu-ms": 500}

The quota keys are "heap", "mailbox-messages", "mailbox-bytes",
"message-bytes", "timers", "processes", "run-time-ms" and "cpu-ms".
Quotas can also be given for trusted containers. `--may-provide-services`
grants an untrusted container to register service providers (see
"Providing services is a privilege"), `--services` lists the services it
may use (see "The service list of a container"; "all" for every provider
that serves sandboxes, such as the experimental network provider, see
"Network access").

Device: containers are started by `system/containers.toit` through
`programs_registry.spawn`, which takes the policy as its last argument.
Without an explicit policy a container runs with the trusted policy.
`ContainerService.FLAG-UNTRUSTED` on an image (for example from
`ContainerImageWriter.commit --untrusted`, or set by `toit run
--untrusted`) is binding: a container from a flagged image always runs
with the untrusted policy, also when the start request asks for the
trusted policy (only its quotas are used). Running a container from an
unflagged image untrusted is up to the caller. Existing images are
unaffected.

Host firmware (run-image, `boot.sh`): the flash registry does not survive
a restart, so run-image backs up every installed image in
`installed-images/` and reinstalls it at the next start through the
containers service, like a fresh install. The backup keeps the flags and
the data the image was committed with and the image as it was written,
with its shipped certificate: an untrusted image is verified again and
flagged untrusted again. It keeps no verdict. Backups of older builds
have no flags; they are reinstalled untrusted (verified, and sandboxed or
not installed). A backup whose metadata doesn't match its image is not
reinstalled. Refused backups are reported on stderr and stay in place
(`containers.uninstall` deletes them); see `InstalledImageBackup` in
`system/extensions/host/run-image.toit` and
`tests/envelope/installed-flags-test.toit`.

## Verification at launch

Every program that is started with the untrusted policy is checked by the
structural bytecode verifier (`src/verifier.cc`) with the untrusted rules
before a process group is created for it: `snapshot.launch` (host) and
`programs_registry.spawn` (containers in flash) call
`Verifier::verify_for_policy`. This happens independent of `-Xverify` and
`TOIT_VERIFY`; trusted programs are still only verified when one of them
is set. A rejected program never runs: the verifier prints its errors to
stderr and the launch fails with the error `VERIFICATION_FAILED`. A
snapshot the reader rejects as malformed fails with `INVALID_ARGUMENT`.
The container manager forgets a container whose start failed; a refused
run-critical container ends the system with exit code 1 (so `toit run
--untrusted` exits with 1), and `boot` keeps booting the other images.

Builds without a verifier refuse all untrusted programs: on devices,
firmware without the verified core (`TOIT_VERIFIED_CORE`, off in the
default configuration).

Format-2 programs are verified by the Rust verifier (verified/vmverify),
which also checks the loader's contract (`loaded_ok`, proven check
`x_loaded_ok_stream`): among other things, every string literal of the
program heap must be well-formed UTF-8 (no overlong encodings, surrogates
or code points above U+10FFFF). A program with such a literal is rejected
with "a string literal isn't valid UTF-8". The check is one pass over the
string bytes: 436 bytes of device code, and no measurable time next to
the rest of the verification (the heap check of the toit CLI, 4024
objects, takes about 0.25 ms). Format-1 programs are never run untrusted
(every build refuses them with `FORMAT_2_REQUIRED`). Strings that
aren't valid UTF-8 can still arise at run time from string slices with
crafted bounds (crafted bytecode can store the fields of a `StringSlice_`);
the primitives and the message encoder cope with them (see "Threats
tested").

## Field accesses

Untrusted processes run format 2 on the verified core, whose field
accesses are proved in bounds for every program the verifier accepts
(docs/sandbox-guarantee.md). The rest of this section is about the C++
interpreter, which no longer runs untrusted processes (format 1 is refused
for them; the format-1 test, field-access-test.toit, was removed with the
flag `-Xuntrusted_format1` that allowed it).

The format-1 structural verifier did not prove the receivers of field
accesses, so the C++ interpreter checks every field access of an untrusted
process at run time, in every build. Such processes run with their own
dispatch table, which
sends the seven field bytecodes (`LOAD_FIELD`, `LOAD_FIELD_WIDE`,
`LOAD_FIELD_LOCAL`, `POP_LOAD_FIELD_LOCAL`, `STORE_FIELD`,
`STORE_FIELD_WIDE`, `STORE_FIELD_POP`) to entries that check that the
receiver is an instance (or task) with enough fields, and which calls field
accessors from `INVOKE_VIRTUAL_GET`/`INVOKE_VIRTUAL_SET` instead of
inlining them. A failing access throws `INVALID_PROGRAM`. Other processes
use the unchecked table and don't pay for the check. Builds configured with
`TOIT_CHECKED_FIELD_ACCESS` in the environment check the field accesses of
every process.

## Network access (experimental)

A sandbox can't call any socket, TLS or DNS primitive, and the network
service refuses sandboxed clients. Sandboxes get the network through the
**sandbox network provider**: an installable program
(`services/sandbox_network/main.toit`) that runs as an ordinary trusted
container, uses the trusted `net` and `tls` libraries itself, and offers
two services, as an experiment to compare
(opentoit-sandbox-artifacts/sandbox-network/README.md has the design and
the measurements; an earlier version ran the services in the system
process):

- **Variant S** (`SandboxSocketService`, library `net.sandbox`): TCP
  streams, `connect(host, port, tls)` then read, write, close-write. With
  `tls` the provider runs TLS and verifies the server for the host name
  with the root certificates the sandbox registered (below); the sandbox
  can't turn verification off. `net.sandbox` presents the streams as
  `tcp.Socket`s; the unchanged HTTP client of the http package runs on them
  (HTTPS: the provider does TLS, the http library HTTP).
- **Variant H** (`SandboxHttpService`, library `net.sandbox-http`):
  HTTP/1.1 requests made by the provider, bodies streamed in both
  directions. The provider writes the request line and the framing headers
  itself (Host, Connection, Content-Length, Transfer-Encoding; a client
  can't set them), parses the response head with bounds (32 headers, 4
  KB), limits the response body and the request time, and follows no
  redirects (the client gets the 3xx; a request to the location is checked
  like any other). A connection is kept alive after a complete response and
  reused for the next request of the same group to the same destination
  (and roots): at most 4 idle connections in the provider, each for at most
  15 s, holding a connection slot of its group until it is reused, expires,
  its client closes, or a new connection needs the slot.

**Opt-in, at no cost otherwise.** The provider is not part of the firmware:
it is installed like any container on devices whose sandboxes need the
network (the commands are in its main.toit; a container installed in the
envelope reads its policy from its asset "network", one started by a
trusted program from its arguments, `{"network": "public"}`). The system
process holds nothing for it: no network code, no policy. A device that
runs no sandbox pays only for the service list (same ESP32 system image
size as before it, 330 bytes of bytecode inside the last page; ordinary
programs unchanged; trusted discovery as fast as before;
opentoit-sandbox-artifacts/sandbox-network/README.md has the table).

**Access.** A sandbox uses the provider when it may use its services:
`containers.start id --untrusted --services="all"`, or the two service
selectors. Without them (the default) it doesn't discover the provider,
and the VM refuses its messages to the provider's pid (only discovery
issues that grant).

**Policies per image.** The provider's policy (its configuration) applies
to every client whose image has no policy of its own; the configuration
key "policies" maps image ids to policies. Every service call carries the
group id of its sender, filled in by the VM (`--gid` of
`ServiceHandler.handle`), which a sandbox can't choose and which is not
reused during a boot. A group id is a counter of the boot in load order,
so it can't name a container in a configuration: the provider asks the
system process for the image of the group (see "Who a service call comes
from" below). It keeps a grant (the parsed policy of the image and the
group's open connections) per group, at most 32 groups without
connections: the connection limit is per running container. The rates and
budgets (attempts per minute, bytes per second, bytes per day) are kept
per image (at most 32 images), shared by its containers: a restarted
container continues with them; a reboot starts them again. A
configuration keyed by group ids is refused.
A changed policy applies to new connections; open connections stay.

**Policies.** Without a policy the provider allows nothing. One word gives
the common cases:

| provider policy | destinations | limits | the owner gives up |
|---|---|---|---|
| `"all"` | every host and port, loopback and the local network included | none | the device's own networking when the sandbox saturates the link (only the provider's bounds remain); data volume and cost; reachability of local-network hosts and services on the device itself |
| `"public"` | every public address, any port | none | link saturation, data volume; local hosts stay unreachable |
| `["host:443", "*.example.com:8000-8099"]` | these | none | link saturation and volume towards these hosts |
| `{"allow": [...], "connections": 2, ...}` | these | per container: connections (default 2), attempts per minute (20), bytes per second (16 KB, both directions, one second of burst), bytes per day (10 MB), HTTP response size (1 MB) and time (30 s); 0 for none | little: the limits are the contract |

Without limits the provider skips the limiter (no bookkeeping per chunk).
What stays with every policy, "all" included, protects the provider
itself and the device: the bounds of the provider's profile (below), one
TLS handshake at a time, 32 headers and 4 KB of head per HTTP message, 4
roots of 8 KB per client session, and the services framework's bounds (8
unprocessed requests and 32 open clients per sandboxed process). These
bound neither the cost of one handshake nor the bytes of HTTP framing,
and the roots only per session (4 roots and 8 KB in all per session: up
to 128 roots, 256 KB, per sandboxed process); the byte limits above
count bodies and stream data, not chunk lines, chunk extensions or
trailers ("Known gaps", the network provider: reported by an audit,
planned on branch fix/network-provider-limits). Start the
provider with a heap quota (`containers.start ... --quotas={"heap": ...}`)
to bound its heap as a whole.

**Profiles (the provider's memory budget).** The provider's own bounds
come from a profile (`Profile` in `services/sandbox_network/core.toit`):

| | normal | small |
|---|---|---|
| connections of all clients together | 8 | 2 |
| chunk size (reads handed to the client) | 4 KB | 1 KB |
| read buffers per connection | 2 (reads ahead while the client hasn't acknowledged a chunk) | 1 (waits for the acknowledgment; the socket's receive window still buffers) |
| new connections refused (NETWORK_QUOTA_EXCEEDED) below this much free system memory | 32 KB (the growth mark) | 20 KB (the floor, a chunk buffer and a margin) |
| new TLS connections refused (NETWORK_QUOTA_EXCEEDED) below this much free system memory, at the open and again right before the handshake | 48 KB | 32 KB |
| heap quota the provider sets on itself | none | 24 KB |
| network opened before the services are offered | no | yes |
| network closed after this long without connections | 30 s | 30 s |

A client's writes are at most 4 KB in both (one chunk per connection
waits to be written). Small is the default when the system has less than
192 KB free at the provider's start (a classic ESP32 has about 117 KB free
then, before the WiFi starts; chips with SPIRAM have megabytes): the
provider can't read the device's total heap, only its free memory
(`system.process-stats`), and a configuration key would leave the
common small device with the default that doesn't fit it. The arguments'
key "profile" ("small" or "normal") overrides the choice, and the keys
"max-connections", "chunk-size", "read-buffers", "min-free",
"tls-min-free", "idle-close-ms", "heap" (a heap quota the provider sets on
itself, 0 for none) and "open-first" change single values; a container
installed in the
envelope takes them from its asset "provider". The provider prints its
profile at its start. Why these values, measured on a classic ESP32 (rig
board 1, opentoit-sandbox-artifacts/net-device-fixes): with the WiFi up,
the provider, one sandboxed client and a trusted controller, the system
had 23-28 KB free, so a minimum at the growth mark (32 KB) refused every
connection. The S client (16 KB bodies, 8 minutes each, the provider
with a 20 KB minimum) moved 0.9 KB/s with 4 KB chunks and two read buffers
(normal) against 4 KB/s with 2 KB chunks and one buffer (both while the
client waited 500 ms after a refused call), then, with the 10 ms backoff,
11 KB/s with 2 KB chunks and 28 KB/s with 1 KB chunks (the small profile), without a death of the client
in any of them; before the fixes it moved 36-43 KB/s while it lived and
died of `OUT_OF_MEMORY` every 2 minutes. The provider's heap is about 10
KB after a collection, 16 KB reserved (4 pages). The client stays at 2
pages: with the WiFi up, the provider, the client and a trusted controller
the system mostly has less than the growth mark (32 KB) free, so the
client's heap can't grow, and at moments less than the floor, when its
messages are refused (`QUOTA_EXCEEDED`, which the client libraries repeat).
Opening the network first made no measurable difference in throughput or
free memory there (28.1 against 28.7 KB/s); it keeps the WiFi's start
away from the sandboxes' starts. In 30-minute runs the client didn't die
(S: 3,072 requests, 28.7 KB/s; H read in chunks: 3,338, 31.3 KB/s); the
host-list policy refused every other destination; with a second
sandboxed workload (one soak worker) the memory doesn't suffice: the
system's relief stopped the network client 8 times and refused most
restarts, though the first boot no longer aborted in the WiFi's start.
One WiFi drop while the provider's socket held received data crashed the
device (`esp_pbuf_free` after the WiFi interface was destroyed, an
ESP-IDF buffer of the driver that a pbuf still referenced; not fixed: it
concerns every trusted program holding a socket, see
opentoit-sandbox-artifacts/net-device-fixes).

**TLS on a classic ESP32** (rig board 2, 2026-11-29,
opentoit-sandbox-artifacts/net-device-tls). In both variants the TLS state
lives in the provider: a sandbox has no TLS primitives, so the provider
runs the handshake and the record layer with the roots the client brought
(they cross the service boundary once per session, as DER, at most 4 of 8
KB). The sandbox pays nothing for mbedTLS; the device pays it in the
provider. It works in both variants: 256 KB and 1 MB downloads from a local
HTTPS server (the repository's RSA-2048 test certificate for "localhost")
arrived intact (CRC-16 and a pattern check), and a GET of a public site
(www.example.com, its ECDSA chain verified with the SSL.com root the
client brought) succeeded in both variants. Measured:

| | handshake (TCP + TLS, from the open to connected) | 256 KB | 1 MB | plain TCP, same path |
|---|---|---|---|---|
| S | 0.41-0.58 s (local), 1.84-1.87 s (public site) | 18.8-31.9 KB/s | 34.9-37.0 KB/s | 42-54 KB/s |
| H | 0.46-0.50 s (local), 1.85-1.86 s (public site) | 32.9-36.8 KB/s | 36.9-37.2 KB/s | 42-58 KB/s |

A whole TLS connection (open, handshake, GET of 5 bytes, close) took 0.51 s
(median of 50, both variants). Memory (heap reports): a handshake takes
about 25 KB for under a second: 12.7 KB of mbedTLS state ("tls/bignum"),
8.9 KB of record buffers (allocated by ESP-IDF's dynamic buffers outside
the tagged scope) and a page more of the provider's heap; the system's free
memory fell to 3-12 KB during handshakes (from 25-35 KB), below the
sandbox floor: the sandboxes' messages are refused for that moment and the
client libraries repeat them. During a transfer the provider holds 20-24 KB
of heap (its quota; without one it grew to 32 KB, which kept the system
under the floor until the client gave up), 2.1 KB of mbedTLS (the parsed
root) and lwIP 12 KB (6 KB idle). After the close everything is back:
50 connections per variant left the system's allocations within 50 bytes,
the provider's heap after a collection at 10.0-10.5 KB, mbedTLS and the
untagged memory unchanged, no connection open. In 20 device runs nothing
ended in a system out-of-memory, a reset or a panic.

The limit is the sandboxed client's heap. With the WiFi up, the provider
holding a TLS session and a small trusted controller, the system mostly has
less than the growth mark (32 KB) free, so the client stays at two heap
pages; its stack needs to grow to about 2.7 KB in the read path of either
variant, and that fails with `OUT_OF_MEMORY` (caught by the client, never a
system failure). On the branch's firmware most TLS downloads failed this
way (about one in four succeeded); with 6 instead of 10 WiFi static RX
buffers (`CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM`, 6.6 KB more free,
opentoit-sandbox-artifacts/wifi-memory) and a client whose stack had grown
before the connection, every download succeeded (6 of 6, 1 MB each). Two
sandboxes each holding a TLS session, or a TLS client next to a sandboxed
worker, don't fit: the second sandbox's start is refused at the start
level until memory frees, the clients' transfers end with `OUT_OF_MEMORY` or
`QUOTA_EXCEEDED`, the worker isn't affected. The policy holds for TLS as
for plain TCP on the device: a destination the host list doesn't name is
refused before anything is connected (the test server saw no connection),
"all" allows TLS and still verifies the name, a certificate that doesn't
chain to a root the client brought fails with `TLS_FAILED`, a client
without roots gets `TLS_NO_ROOTS`, and a sandbox can't use another
sandbox's roots (its ids are its own). One open finding: a server whose
certificate is signed by the repository's Toitware test CA (secp384r1)
fails on the device ("Unknown root certificate ... NOT_TRUSTED") with that
CA's root brought, while the same handshake works on the host and the
public site's ECDSA chain (a secp384r1 root) verifies on the device.

**Connections are given back early.** A connection gives its socket, its
buffers and its place in the limits back as soon as it has ended in both
directions (the client read the end and the provider wrote the client's
end of data) or failed, without waiting for the client's close; the
resource stays (a repeated read still gets the end or the error) until the
client closes it or its session ends. On the device the close of a
sandbox short of memory failed (`OUT_OF_MEMORY` in its message processing,
or `QUOTA_EXCEEDED` from the floor) and the services library only traced
it: the provider kept the connection, and the leaked connections filled
its limit until the sandbox died. The client libraries also repeat stream
calls and closes after `OUT_OF_MEMORY`, `QUOTA_EXCEEDED` and a full queue
at the provider ("Cannot enqueue more requests"); a close that still
fails is tried again before the session opens its next stream; a stream
open carries a token, so that a repeated open (its request or reply was
lost) gets the stream the first one opened; and the provider closes the
streams a client never used (it lost their handles) at the client's next
open after 2 s, or at once when that open would exceed a limit.

A rule is `HOST:PORTS`, `HOST:PORTS/PATH`, optionally `#PIN`: HOST an
exact name, `*.suffix` or an IPv4 address, PORTS a port or a range, PATH a
prefix for HTTP requests (rules with a PATH never allow sockets: the
provider can't see what a socket client sends), PIN the SHA-256 of a root
certificate's DER form. The provider resolves names itself and connects to
the address it resolved; the client never supplies an address unless an
address rule (or "all") lists it. Addresses that aren't public (loopback,
private, link-local, carrier-grade NAT, multicast, reserved) are only
reachable through a rule that names the address: an allowed name that
resolves to one is refused (the DNS rebinding case). The decision is
`services/sandbox_network/policy.toit`, without I/O, the one file to review
for the policy.

**Root certificates.** Root certificates take a lot of space, so Toit
programs bring their own. The provider has none and installs none in its
process. A client registers the roots it trusts with its session
(`add-root-certificate`, a `tls.RootCertificate` of the certificate-roots
package or DER/PEM bytes; uploaded in chunks; at most 4 roots of 8 KB per
session, freed when the session closes). They are passed to that client's
TLS connections only (`--root-certificates`), so one sandbox's roots never
decide another client's verification (a sandbox can't name another
session's roots: ids are per session, `INVALID_ARGUMENT`); a client that
registered (or selected) no root gets `TLS_NO_ROOTS` when it opens the
stream, before anything is connected; identical roots of several clients
are stored once (by SHA-256, counted) and parsed (by mbedTLS, in the
provider) when a connection first uses them. A policy rule can pin the
root (`#PIN`): the connection may then only verify with that root (the
certificate still comes from the sandbox), and `"require-pins": true`
refuses TLS to destinations whose rule has no pin. The trust argument:
client-chosen roots only decide whom the sandbox trusts for its own
traffic; the owner's guarantee (which destinations, how much) doesn't
depend on them, and with a pin the owner also fixes the server's identity.
The exposure: the provider parses certificate bytes the sandbox chose
(X.509 in mbedTLS, in the provider's process, not the system's), as it
parses the server's certificates anyway; the sizes are bounded.

**Errors.** Short strings: `NETWORK_DENIED` (the request itself isn't
allowed, decided before anything is resolved), `NETWORK_QUOTA_EXCEEDED`
(the policy's or the provider's limits), `CONNECT_FAILED` (whether the
name didn't resolve, resolved to an address the policy doesn't allow, or
the connection failed: the sandbox doesn't learn which internal names
exist), `TLS_FAILED` (the console gets the reason), `TLS_NO_ROOTS`,
`TIMEOUT`, `CONNECTION_FAILED`, `RESPONSE_TOO_LARGE`,
`HTTP_PROTOCOL_ERROR`, `INVALID_ARGUMENT`. Other failures are printed on
the console with the destination. A plain
`QUOTA_EXCEEDED` always means that the sandbox's own message quotas
refused a request or reply: the stream calls can be repeated (a read
acknowledges the bytes received, a write gives its offset), and the
client libraries repeat them.

**Data path.** No call of a sandbox waits for the network in one of the
provider's RPC tasks: tasks of the provider connect, read and write, and
the calls hand over one chunk (at most 4 KB, half the device's message
size quota; 1 KB in the small profile) or say that there is none yet; the
client is notified when that changes (and polls every 500 ms in case its
full mailbox refused the notification). The provider reads into a buffer
of the chunk size and refills it after the client's acknowledgment (it
used to append the socket's reads, 496 bytes each on an ESP32, by
concatenation: a 4 KB chunk cost about 18 KB of garbage).

**Bodies of variant H.** `response.body.read` streams the body a chunk at
a time. `read-all` is bounded by the client's read-all limit (8 KB by
default, `sandbox-http.open --read-all-limit=...`): a response that
announces a larger body (Content-Length) throws `BODY_TOO_LARGE` before
anything is read (the body can still be read in chunks), a body of
unknown length throws when it exceeds the limit (and the response is
closed); an announced body is read into one array of its size. On the
device a sandbox couldn't hold a 16 KB body read whole (`read-all` kept
the chunks and a copy, 32 KB, while the sandbox's heap couldn't grow past
two pages): no request completed in 10 minutes. One hop per call (sandbox to provider): the sockets are
primitives in the provider's process (on the host; on the ESP32 the WiFi
service proxies only addresses and DNS, so a name resolution is one more
call from the provider to the system process). The policy lookup is one
call from the provider to the system process per container, not per
connection.

**Lifecycle.** Without the provider, a sandbox's `open` fails with
"Sandbox network unavailable" after its timeout (100 ms by default;
`open --timeout` for sandboxes that start first, for example at boot). A
connection is a service resource of the provider: it is closed when the
client closes it or its session, or ends (stopped, killed, evicted, an
uncaught exception): the services framework watches the client process
across processes. When the provider ends (crash, restart), the sandbox's
calls fail (`NO_SUCH_PROCESS`) and it opens a new session (the client
libraries try again while discovery still returns the ended provider);
its roots must be registered again; the limiter state starts over. The
provider opens the network (`net.open`) for its first connection (or, in
the small profile, before it offers its services, so that the WiFi comes
up before the sandboxes that wait for the provider use memory), opens it
again when it was closed (the WiFi was lost: the network service closes
its clients), and closes it after 30 s without connections, so that the
WiFi can power down when nothing else uses it. It used to keep its first
network client forever: after `[wifi] closing` on the device every
request failed with `CONNECT_FAILED` for minutes. A sandbox can't
register a look-alike provider: providing services is a
privilege, and granted sandbox providers are never discovered by
sandboxes. A trusted container could register one; trusted containers are
trusted.

**Isolation.** The provider is trusted and not verified: it is in the
trusted base like every trusted container. It is isolated from the system
process as trusted processes are from each other: separate heaps and
messaging only, so a bug in its HTTP parser at the Toit level breaks or
corrupts only the provider (and the clients' streams), not the system
process or other containers. It runs on the C++ interpreter (or format 2
unverified) with all non-privileged primitives, so a bug in a C++
primitive it calls (sockets, TLS, X.509) is still the VM's; it can't use
privileged primitives (start containers, grant sends). Running first-party
containers like this one verified (format 2 with the untrusted rules, but
with the network primitives) would shrink that.

Tests (host, local servers only, `tests/sandbox/net/`, a separate project
with the http package; the tests start the provider container from their
own image with the policy each case needs and a heap quota): allowed and
denied destinations, the rebinding case, the service list and the VM's
grant for a provider outside the system process, every limit, the
one-word policies, limits kept per container under one policy, cleanup
when a
sandbox stops, ends or throws, 1 MB transfers, TLS with the sandbox's
roots (two sandboxes with different roots at the same server, dedup,
pins), the http package over variant S, HTTP requests with bodies of known
and unknown length, refused paths and headers, the response size limit
and the timeout, lost replies, the provider missing, starting late and
restarting mid-stream, a look-alike provider, and a flooding sandbox next
to a trusted client of the trusted network service; connections given
back without a close and repeated opens (socket-release), the read-all
limit (http-read-all), the network lost under the provider and closed
when idle (provider-reopen, with a network that is closed under the
provider), and the profiles and the free-memory minimum (provider-profile,
with a fake free-memory figure); TLS under the policy (tls-policy: the host
list refuses TLS to destinations it doesn't name before anything is
connected, "all", a certificate that must chain to a brought root, a CA's
root, `TLS_NO_ROOTS`, isolation of the clients' roots while another client
holds the right one, and the TLS memory minimum with a fake free-memory
figure). `tests/sandbox/net/measure/soak.toit`
runs the device test's client loop on the host with the device's memory
levels (a 32-bit build with 4 KB pages, `TOIT_HOST_SMALL_PAGES`, the floor
on a simulated system heap): there the leak reproduced (the provider's
connections climbed to its limit of 8 and every request failed with
`NETWORK_QUOTA_EXCEEDED`), and after the fixes 10,000 requests ran without
a leak or a death of the client (a client that can grow to 3 pages: about
7 % of the requests fail with `OUT_OF_MEMORY` and are counted, the
provider never holds more than one connection; to 4 pages: 1 % or none).

Open: UDP
and listening sockets as separate grants, connection reuse for variant H,
and bundling the provider (run-boot) and its heap quota on devices that
ship sandboxes. Both variants stay (owner's decision). For TLS on a classic
ESP32: room for the client's heap during a session (6 WiFi RX buffers, or
a lower growth headroom: system decisions), the Toitware test CA chain that
fails on the device, and a TLS record of 16 KB from a server that ignores
the maximum fragment length (the provider's record layer buffers a whole
record; with the 24 KB quota such a record fails the connection; the test
servers send 4 KB records, the public page was smaller than a record).

## Capability services (experimental)

Three more installable trusted providers offer hardware and storage to
sandboxes: `services/sandbox_storage` (key-value storage),
`services/sandbox_gpio` (pins) and `services/sandbox_i2c` (I2C devices).
Like the network provider they accept sandboxed clients, and a sandbox
reaches one only when its launch policy lists the service (or "all").
Their configuration comes from their arguments or from an asset ("storage",
"gpio", "i2c").

**Who a service call comes from.** Every call carries the group id of its
sender, filled in by the VM. A group id is a counter of the boot, handed
out in load order: after a reboot with another set or order of containers
it names another container, so nothing that outlives the boot (stored
data, grants in a configuration) may be keyed by it. The providers ask
the system process for the identity of the caller's container
(`containers.identity-of`, the container service's `container-identity`):
the id of its image and the image's install stamp. The system process
answers trusted callers only (sandboxes don't discover the container
service, and its handler refuses them too) and only for a running
container; group ids are not reused during a boot, so the providers cache
the answers (8 per provider).

**Image ids.** The image id is in the image's header. An image installed
untrusted must carry its content id: the first 16 bytes of the SHA-256
of the bytes given to the image writer (relocation bits, program, assets,
certificate) with the id's 16 bytes zeroed. The image writer in the
system process computes it while the image is written; the commit
refuses another id, or relocation bits on any header word, with
`INVALID_IMAGE_ID` before anything is verified or written. `toit tool
snapshot-to-image` writes that id into an image with a certificate (from
a snapshot compiled with `toit compile --untrusted`) and, with
`--untrusted`, into any image (it differs between word sizes, so the
UBJSON output gives every image its own "id"). Into other images it
writes the id it always wrote, derived from the snapshot; they can only
be installed trusted. The header
also holds the SDK's system uuid, so an image rebuilt for another SDK
has another content id.

At an untrusted commit the system process sets a header flag (bit 3 of
the first metadata byte: "content id checked") and clears it from the
flags of every other commit, so no installer can set it. An image counts
as checked only where the system established its id: on a device, an
image installed untrusted with the flag and the images in the VM's
embedded image list (the firmware's, built by its trusted build); on a
host envelope (`run-image`), only images installed untrusted with the
flag (its startup and bundled images are installed through the trusted
path, so they are unchecked: started sandboxed they get nothing by their
id); under `toit run`, the program it runs trusted (the user vouches for
it; the host's sandbox tests start their own program sandboxed) but not a
program run with `toit run --untrusted` (its id is the snapshot's uuid,
which the snapshot's author chose). Every other image (the system's own
images, any other kind) counts as unchecked. With the identity the
system reports this and whether the caller runs sandboxed, and the
providers serve a sandboxed container by its image id only if its image
counts as checked. So a
sandbox can't choose the id it is served by: a grant or a namespace
keyed by an id goes to a sandbox only from an image with those bytes. A
sandbox started from an image installed trusted (its id is what its
installer wrote), or installed untrusted by an earlier firmware (without
the flag), gets no grants, no storage and no network
(`PERMISSION_DENIED`, `NETWORK_DENIED`); such an image must be
uninstalled and installed again untrusted. A container run trusted is
served by its image's id whatever it is: it is trusted code.

The id is 128 bits of a SHA-256. A second image for a given id is out of
reach, but an author who writes both images can look for two with one id
(a chosen-prefix collision, for example in an asset or in padding):
about 2^64 to 2^65 SHA-256 computations, roughly $100k to $300k of rented
GPU time today. That matters for grants given to an image after it was
reviewed (the author installs the hostile twin under the reviewed id),
not for stored data (the twin has other bytes, so another stamp, and
finds the namespace deleted). The image writer gives a trusted installer
the whole SHA-256 (`ContainerImageWriter.content-digest`, after the last
byte is written and before the commit); an installer that compares it
with the digest computed the same way over the reviewed file commits only
the reviewed bytes.

The system process refuses to install an image with the id of an
installed one (`ALREADY_INSTALLED`), except the same untrusted image with
the same flags and data installed with the flag, which succeeds and
changes nothing. At boot, of two installed images with one id (left by
an earlier firmware, where ids were not checked), the last one in the
flash registry's order (by offset, not by the time of the install: the
registry reuses holes) is the image of the id, and the others are freed,
their data lost. The install stamp (the first 16 bytes of the SHA-256 of
the id, the allocation's offset, the program pages and the assets,
computed once per image and boot) tells two installations of one id
apart; it is all zeros for images in the firmware.

**Storage.** A namespace per image id, holding the stamp of the image that
wrote it: every container of the image uses it. It survives restarts of
the containers and reboots. When its image is uninstalled it is deleted
at the provider's next start (its first request) or when a limit is
reached, whichever comes first; until then it stays in flash, and if an
image with the same id (the same bytes, see above) is installed again
before that, at another offset, its first call deletes it (another
stamp). Every reinstall at another offset starts empty, including the
reinstall that an image without its certificate needs after an OTA that
changes the verification epoch. An update of an application is a new
image with a new id and starts empty: the provider only knows image ids,
not which images are versions of one application (whether data should
follow an update is an open decision). So does every application after
an SDK upgrade that needs its image rebuilt (see "Image ids"). Limits:
per namespace bytes (keys and values; 4 KB by default on small devices,
every FreeRTOS or Zephyr device such as an ESP32 or an EC618, 16 KB on
hosts), keys (64), key size (64 bytes) and value size (4 KB); for all
namespaces together 24 KB (plus 64 bytes per namespace) and 16
namespaces; flash writes 64 KB per hour for all namespaces and 32 KB per
hour per namespace (token buckets that hold at most an hour's bytes and
start with 6 KB when the provider starts; `STORAGE_RATE_EXCEEDED`; a
change is charged the size of the record it writes). Every change
rewrites the namespace's record. The backing is the flash bucket
"sandbox-storage" (on an ESP32 the NVS partition, 64 KB, shared with
every flash bucket of the device; the layout of other buckets is
unchanged); it stores the provider's encoding of a record as it is. The
provider handles one request at a time, keeps at most 4 KB of entries in
RAM, and keeps a change only after its write succeeded. At its first
request it removes the records of its first version, which were named by
group id ("gid-0" to "gid-255"), once.

**GPIO.** Pins per image id, each with its permissions: read, write,
pull-up, pull-down, open drain (mode strings such as `"rw,pull,open-drain"`),
and its release state. Opening, every configuration and every read or
write are checked against the current grant (direction, pulls and open
drain); a pin is owned by one client at a time. A pin is released when
its client closes it, closes its session or ends, when `set-policy` or
`clear-policy` takes away anything its configuration uses, and at its next
use when a policy lookup no longer grants its configuration. A released
pin is disabled without pulls (high impedance, on an ESP32
`gpio_pool_put`), unless its grant names another release state
(`release=low`, `high`, `pull-down` or `pull-up`): then the provider
configures it so and holds it until it is opened again. `low` and `high`
drive the pin (push-pull, also on a pin granted only open drain: the
configuration's choice). A held pin stays so after `clear-policy` too,
since nobody can open it any more, until the provider ends. Opening a
held pin releases it first: it floats (or keeps only its pull) for a
moment before the client's configuration applies.

**I2C.** Pairs of a bus and a 7-bit address (0x08 to 0x77) per image id;
the grants are not exclusive (two images may be granted one address).
Transfers are at most 256 bytes. A container (a group id) has at most 4
devices open through all its clients (a sandbox may open 32 clients to
one provider), the provider at most 16. A device is closed when its grant
is revoked (as for GPIO). Buses, their pins and frequency are the
provider's configuration.

**Gaps.**
- Images installed trusted keep the id their installer gave them: a
  trusted installer that installs an untrusted author's image without the
  untrusted flag gives that author the choice of the id. Run sandboxed,
  such an image gets nothing by that id (see "Image ids"); run trusted,
  it runs with every right of a trusted container.
- A 128-bit id can be shared by two images whose author looked for a
  collision (about 2^64 to 2^65 SHA-256 computations, see "Image ids"):
  grants given to a reviewed image go to its twin unless the installer
  compares `content-digest` with the reviewed file's.
- Every SDK upgrade that needs rebuilt images (the system uuid is in the
  header) gives every sandbox application a new id: its storage starts
  empty and its grants must be keyed by the new id.
- Grants stay in a provider's configuration when an image is
  uninstalled: an image installed later with the same id is the same
  bytes (content ids), so it gets them as intended; remove the grants of
  an application that should lose them.
- Denial of service between sandboxes through the shared limits: with the
  defaults one image may hold 16 KB of the 24 KB (on small devices 4 KB)
  and half of the device's write budget, so a few images can make the
  others' writes fail with `STORAGE_QUOTA_EXCEEDED` or
  `STORAGE_RATE_EXCEEDED`; the namespace count and the device's free
  bytes tell a sandbox how much the others store. The I2C provider's 16
  devices and the network provider's connection limit are shared the same
  way.
- The write budgets start with a 6 KB burst at every start of the
  provider: the writes are bounded by 64 KB per hour of uptime plus 6 KB
  per boot. The NVS partition (about 6 GB of writes, about 3 GB with NVS's
  overhead and the other buckets) lasts about 5 years at 64 KB per hour; a
  device that reboots every 30 s writes up to about 780 KB per hour (about
  5 months), one that reboots every 5 s about 4 MB per hour (about a
  month).
- The storage provider handles one request at a time with no time bound
  per request: a GET of an uncached full namespace reads and decodes it
  every time, and its rate is not limited, so one sandbox can keep the
  provider busy and delay the others.
- Raw I2C access to a granted address includes the device's own commands
  (changing its address, programming it).
- A changed network policy applies to new connections; open ones stay.
  A policy's connection limit is per running container; its rates and
  budgets (attempts per minute, bytes per second, bytes per day) are per
  image and kept while the provider runs: a reboot or a restart of the
  provider starts them again, and with more than 32 images the least
  recently used image's start again.
- The providers have no heap quota of their own when they are started at
  boot (a launcher can give one: `containers.start --quotas`). The storage
  provider's memory is its cache (4 KB), its bookkeeping (under 2 KB) and
  one namespace being changed: its entries, the request's value, the
  encoded record and the message to the system process, about three times
  the namespace quota plus a value: about 16 KB with the small devices'
  default quota of 4 KB, about 52 KB with 16 KB (hosts). The
  system process holds one more copy of every record it writes or reads
  for the provider while it handles the request.
- Records of the storage provider's first version from a boot with more
  than 256 containers ("gid-256" and up) stay.
- Not measured on a device: the time of the content id (one SHA-256 over
  every byte of an image at its install), of the stamp (one SHA-256 over
  the program pages and assets per image and boot) and the code size.

## Tests

`tests/sandbox/` contains the negative suite. Each `*-test.toit` is a
trusted driver that starts a trusted sibling container and an untrusted
container from its own image (`tests/sandbox/sandbox.toit`). The untrusted
container performs one attack, which must end in the expected Toit
exception (or in the VM killing the container with the expected exit
code); the driver then checks that the sibling still answers requests.
`heat-pump-test.toit` is the positive end-to-end test of the grant
mechanism. `tests/sandbox/cli/` holds programs run directly with
`toit.run --untrusted`, from source and from a snapshot.

## Format 1 on devices (history)

No build runs untrusted programs in format 1 any more (the host's
`-Xuntrusted_format1` was removed as well). Devices never could:

- The structural verifier (`src/verifier.cc`) is host-only. It uses the STL
  (`std::vector`, `std::unordered_map`, `std::string`) and allocates with
  throwing `new` (under `AllowThrowingNew`), and it is not compiled for
  FreeRTOS. Without it, `Verifier::verify_for_policy` refuses every
  untrusted program, so `programs_registry.spawn` with the untrusted policy
  (or an image with `FLAG-UNTRUSTED`) fails with `VERIFICATION_FAILED` on
  ESP32 and other FreeRTOS devices.
- Untrusted containers in flash are verified on every start: the result
  of the verification is not recorded with the image, so a device would
  pay for it at every boot.

The C++ verifier will not be ported to FreeRTOS. The plan is that untrusted
programs move to bytecode format 2, whose verifier is written in Rust
(`verified/`) and verified against the bytecode specification, for the
host and for install time on the device. The device verifies an image once,
when it is installed, and keeps the verdict in the flash allocation
metadata, with the verification epoch of the firmware that computed it
(verified/verification-epoch.cmake): a firmware with other install-time
checks does not take that verdict. It verifies the image again with the
certificate the installer kept with it, at the image's first start, and
records the new verdict in the certificate block's verdict log (one flash
write per image and epoch), so later boots take it from there; if the
record cannot be written, the verdict is kept in RAM for this boot only,
and a failed re-verification is remembered for the boot. An image
without a kept certificate (installed before d5a355134, 2026-12-26) is
refused until it is reinstalled, and one without a log (installed from
d5a355134 up to 2026-12-29, unless its installer set the log's flag bit,
which those firmwares did not mask: residual D4) is verified again at
every boot (verified/spec/format/18-shipped-certificate.md, step 5, and
"The verdict log's bytes" for the conditions a record is trusted under).
This is implemented:
untrusted installs in format 2 run on the ESP32-C6, the classic ESP32 and
the ESP32-S3 with firmware built with the verified core
(docs/format2-migration.md).

## Hardware profile tiers

Real-world deployments should match sandbox density and services to the
device's RAM budget rather than tuning collector heuristics to squeeze
TLS + WiFi + multiple sandboxes onto a no-PSRAM chip:

- **Tier A — Multi-sandbox + TLS** (ESP32-S3, ESP32-C6, or PSRAM-equipped
  boards with >= 256 KB free heap): run the network provider with
  `Profile.NORMAL` (8 connections; no heap quota on the provider) with
  multiple concurrent untrusted containers and trusted capability
  providers (`services/sandbox_network` with policies per image, shared
  default CA roots, and HTTP/1.1 keep-alive pooling;
  `services/sandbox_storage` for key-value persistence per image with
  per-image and device-wide limits; `services/sandbox_gpio` and
  `services/sandbox_i2c` for pin grants (a pin is used by one client at
  a time) and bus/address grants (not exclusive) per image; see
  "Capability services").
- **Tier B — Constrained no-PSRAM** (classic ESP32 without PSRAM, EC618):
  use `Profile.SMALL` (`heap=24 KB`, 1–2 connections) with a single
  untrusted worker or non-TLS HTTP/local IPC. Device Kconfig defaults
  `TOIT_CXX_INTERPRETER=n` whenever `TOIT_VERIFIED_CORE &&
  TOIT_BYTECODE_FORMAT_2` (saving 14.6–18.3 KB flash and 12.1–16.4 KB
  IRAM on ESP32 targets), and EC618 enforces a 16 KB free-heap floor,
  16 KB growth headroom, and 16 KB start check via
  `xPortGetFreeHeapSize()`.

## Known gaps

- Format 2 (the default for untrusted containers): the verifier is proven
  sound against the bytecode specification, and the interpreter is proven
  to follow it under the leaf contracts of the C++ it calls (allocation,
  stack growth, exception allocation, C++ primitives), the loader's and
  the scheduler's contracts and the collector's (verified/spec/SOUNDNESS.md,
  verified/core/TRUSTED.md section 6; the statement and its trusted base:
  docs/sandbox-guarantee.md). What remains unproven is the trusted list in
  verified/TRUSTED.toml and the C++ the sandbox can reach (primitives that
  stay in C++, the glue to the allocator, GC and scheduler, the program
  loader), and the policy itself (which primitives exist, the quotas): the
  spec does not model it.
- Untrusted containers in format 1 are refused by every build (install,
  spawn and launch fail with `FORMAT_2_REQUIRED`), so the C++ interpreter
  hardening and the unproven C++ verifier are not part of the sandbox. The
  host flag `-Xuntrusted_format1` / `TOIT_UNTRUSTED_FORMAT1=1` that ran
  them on the C++ interpreter was removed; a build without the verified
  core refuses every untrusted container.
- Untrusted images are verified once at install with the shipped
  certificate and the verdict is recorded with the verification epoch;
  after a firmware update that changes the install-time checks, an
  installed untrusted container is verified again with its kept
  certificate at its first start and the verdict is recorded in the
  certificate block's verdict log, or for the boot only if that write
  fails (images installed before d5a355134 kept no certificate and are
  refused until they are reinstalled; images installed from d5a355134 up
  to 2026-12-29 have no log, unless their installer set its flag bit,
  which those firmwares did not mask (format note 18, residual D4), and
  are verified again at every boot, 4.0-5.0 s per 55-63 KB image on a
  classic ESP32).
  The epoch says which checks ran, not that they are right: a bug in checks
  that did not change survives an update. Untrusted installs run on real
  hardware (see "Format 1 on devices (history)").
- Untrusted console output (`SandboxPrintServiceProvider.print` and
  `SYSTEM-TRACE_`) is now rate-limited per container group by
  `SandboxOutputBudget_` (16 KB burst, 4 KB/s refill, dropped-message
  summary; the budget counts the bytes written, prefixes included) and
  attributed: every line of a sandbox's print starts with
  `[sandbox <gid>] ` (an embedded newline starts a new, prefixed line), and
  every control character but tab (C0, DEL, C1 in its UTF-8 encoding
  U+0080..U+009F and as a raw byte), the line and paragraph separators
  U+2028 and U+2029, the bidirectional embeddings and overrides
  U+202A..U+202E and isolates U+2066..U+2069, and every byte of invalid
  UTF-8 is written as `?` (since 2026-12-29, review of the 2026-12-26
  commits; before, only `\r` and ESC were replaced and only a print
  starting with `[` was prefixed, so `print "ok\n[system] forged"` wrote an
  unattributed line; the separators and bidirectional controls since
  2026-12-30, review of fix/hardening-dec26). The system process copies
  each line into one buffer of the line's length plus the prefix; a print
  is at most 4096 bytes. Trusted containers' output is unchanged. Accepted
  residuals: a line longer than the terminal is wide wraps, and the
  wrapped part starts at column 0 without a prefix (`print ("w" + " " * 66
  + "[system] forged")` shows `[system] forged` at the start of the second
  row of an 80-column terminal): the system process does not know the
  terminal's width, and a reader who needs certainty reads lines, not
  rows. Other invisible format characters pass (for example U+200B,
  U+200D, U+FEFF, U+2060, and the marks U+200E, U+200F, U+061C): they
  neither break the line nor start an embedding, so the prefix stays the
  first text of the line (a mark only sets the direction of neutral
  characters around it, which in a left-to-right line does not move the
  prefix). Not attributed: a sandbox's traces (`SYSTEM-TRACE_`: the
  trace of an uncaught exception, or any byte array a sandbox sends with
  that type). The system process decodes a trace only from a sender it
  knows to be trusted: itself, or a process of a known container that is
  not sandboxed (the pid and the group come from the VM, not from the
  message; `ContainerManager.on-message`, system/containers.toit). Every
  other trace, on hosts and devices alike (a sandboxed container's, and
  one of a group without a container: a sandbox stopped while its traces
  were queued, or a trusted container removed meanwhile), is printed by
  `trace-using-print` without the prefix: four fixed lines and one line
  of `jag decode ` followed by the base64 encoding of the message, on
  stdout. The sender chooses no byte of these lines but the base64 text
  (letters, digits, `+`, `/`, `=`) and its length, so it cannot start a
  line, or a row of a wrapped line, with a prefix or a control
  character; what it chose (the exception text) appears only when the
  line is decoded off the console (`jag decode`, or a serial monitor
  that decodes such lines itself), unsanitized. The first trace of a
  sandboxed container is not charged; a later one is charged to the
  group what it writes, 111 + 4·⌈n/3⌉ bytes for n message bytes
  (`trace-print-size`; an empty message writes 99), so one over the
  16 KB burst is never printed; the traces of groups without a container
  are charged to one budget they all share. With the default
  `message-bytes` quota a trace writes at most 349,639 bytes on hosts
  and 11,035 on devices. A trace a sandbox sends is not decoded, because
  the decoder is not bounded on bytes the sender chose
  (`lib/encoding/ubjson.toit`, `decode-list_`: a 13-byte typed list of
  nulls with a huge count loops and allocates once per element; a count
  of 10^8 took 14.1 s on a host). The decision is by sender, not by the
  bytes: a sandboxed provider's exception reply carries a trace
  (`[id, true, value, trace]`) that a trusted client which opted in to
  sandboxed providers rethrows with that trace (`rethrow exception
  trace`, lib/rpc/rpc.toit) and, wherever the exception is printed (a
  `catch --trace`, an uncaught exception, the library's own `catch
  --trace` around a resource's close), sends as its own trace. The
  system process decodes it as a trusted sender's: on a host the
  unbounded decoder runs on the sandbox's bytes again (measured: the
  next RPC to the system process waited 17.4 s for a count of 10^8, and
  4·10^8 under a 4 GB limit ended the VM out of memory) and an exception
  text the sandbox chose reaches stderr unsanitized (a forged
  `[system]` line); on a device, where nothing is decoded, the bytes are
  printed as the trusted client's base64 trace, charged to no budget
  (expected, not run). Reported by an audit
  (opentoit-sandbox-artifacts/audit-trusted-decoders/, F2; code and
  logs checked by the review of 2026-12-30); a fix is planned (branch
  fix/trace-laundering). Until 3deffd961 and 109728893
  (2026-12-30, host only: devices never decoded a trace) the host's
  `toit.run` decoded a sandboxed container's trace
  (`ContainerImageFromSnapshot.trace`) and wrote it to stderr unsanitized
  (an exception text with newlines, `\r` and escape sequences started
  stderr lines with whatever the sandbox chose:
  opentoit-sandbox-artifacts/review-hardening-dec26/logs/
  p5-host-trace-forge.*), the system process ran that decoder on the
  sandbox's bytes, and a stopped sandbox's queued traces were decoded
  after its container had left the table
  (opentoit-sandbox-artifacts/fix-host-trace-console/)
  (`tests/sandbox/console-rate-limit-test.toit`). A general
  per-client budget for arbitrary service calls remains planned
  (docs/sandbox-service-limits.md).
- Native allocations made on behalf of a process are bounded but most are
  not charged to its heap (the inventory: docs/sandbox-guarantee.md, 1.2,
  heap jobs). Charged: the finalizer nodes of `add_finalizer` (Toit
  finalizers and weak maps, 32 bytes each on 32-bit targets, admitted
  against the quota and the floor; since branch proofs/uncharged-memory;
  before, a program that registered finalizers on objects it dropped held
  one node per call outside the quota, without bound: 300,000 nodes and
  8.8 MB against a 32 KB quota, tests/sandbox/
  finalizer-node-quota-test.toit) and `float_parse`'s transient copy
  (capped at 4096 bytes for untrusted containers and admitted against the
  external allocation quota and floor, tests/sandbox/
  float-parse-limits-test.toit). Bounded by a constant (device bytes):
  timers (64 x 56), resource groups (64 x 32), monitor notifiers with
  their messages (64 x 56): 9 KB, no floor check; the start structures
  (about 1 KB, the start check); messages (the shares of each mailbox, per sender group and
  receiver, and the floor at delivery; see "Mailbox shares"). Bounded
  by a fraction of the heap quota M: chunk descriptors (1%) and the VM
  finalizer nodes of external objects (up to 17%, for received blocks just
  above 128 bytes). In all, about 16 KB besides a 32 KB quota and 33 KB
  besides the default 128 KB.
- A sandbox can get stuck out of memory: its heap at the growth mark and
  a message it can't decode, with nothing that ends it (the run-time limit
  only ends a process that runs). The stall seen on a classic ESP32 with
  two sandboxed workers (one worker idle for 98 minutes, holding its
  memory) was a call whose reply had been dropped beyond the error-reply
  allowance: such a sandbox is now ended (exit code 244, see "Replies that
  can't be sent"). A trusted owner that waits for a sandbox without a
  timeout still waits as long as the sandbox lives. Not done: ending a
  sandbox whose allocations keep failing for a while (the stall seen was
  idle, without failing allocations, so that rule would not have caught
  it).
- A message whose out-of-line blocks the receiver's heap quota can never
  hold is dropped at receipt (see "Quotas"), silently for the sender; a
  dropped RPC reply leaves its call waiting until its own timeout. A rule
  of branch fix/receive-quota (2026-12-01), for the owner to confirm: the
  alternatives are refusing such a message at the send (the sender's
  mailbox outcome; the send would need the message's out-of-line total,
  which the mailbox does not record today, and the receiver's quota),
  replacing a dropped RPC reply by the error reply `[id, true,
  "QUOTA_EXCEEDED", null]` as for a refused one, or ending the receiver
  (which would let any sender end a sandbox with one large message).
  A message that fits the quota but not the receiver's live data stays
  queued: a receiver that keeps catching the error and never frees memory
  receives nothing more (as with a message whose decoded objects don't
  fit, before).
- A kill takes effect only after the running primitive returns. The C++
  primitives of the untrusted set are audited to be bounded by their
  quota-bounded arguments (docs/sandbox-primitive-audit.md); the Rust ports
  are proven safe, not bounded in time.
- A sandbox can hold up every RPC to the system process for as long as
  it keeps the system process' mailbox non-empty (availability). The
  system process' message loop (`process-messages_`,
  lib/core/message_.toit) takes messages while there are any, without
  yielding; it handles a system message such as a trace in the loop but
  only queues an RPC request (`RpcBroker.add`, lib/rpc/broker.toit),
  whose processing task runs once the loop has returned, when the
  mailbox is empty for a moment. A sender group's share bounds what it
  has queued at a time, not in total: the share is handed back as each
  message is taken (`Process::remove_first_message`, src/process.cc) and
  the sandbox, on another thread, refills it at once. So a sandbox that
  floods the system process with messages the loop handles (forged
  traces, malformed requests, types without a handler: below) keeps
  every request to it waiting: a manager's `Container.stop`, installs,
  the image list, discovery.
  Measured on a host (integrate/round-5 b1b8b1146; per mode min /
  median / max): `stop` returned after 25 / 175 / 28,630 ms and 33 /
  1,889 / 20,336 ms under two trace floods, 0 / 74 / 1,057 ms under
  malformed requests, 0 ms without a flood
  (opentoit-sandbox-artifacts/fix-host-trace-console/, "Measurement");
  nothing in the code bounds it. Once its handler runs, the stop kills
  at once. Not affected: the run-time limit (by default 2 s without
  yielding) and the CPU budget (none by default; the `cpu-ms` quota),
  which the VM's scheduler enforces by itself (`Process::kill_for_policy`
  from the scheduler's tick, src/scheduler.cc): the process is killed
  once its running primitive returns, whatever the system process does.
  A flood that yields between sends never meets the run-time limit, so
  without a CPU budget only a stop ends it, after the wait above. A
  bounded intake per call of the message loop is planned (branch
  fix/message-loop-fairness).
- One small message from a sandbox can end the system process, and with
  it the VM, or a trusted provider. A receiver decodes a message whole
  (`task_receive_message`, `MessageDecoder::decode_map`), and a map is
  an instance, which `ObjectHeap::allocate_instance` takes from the new
  space only (`allocate_new_space`; arrays fall back to the old space). A
  trusted process' new space is one page (`semi_space_size_ =
  TOIT_PAGE_SIZE`: 32 KB on hosts, 4 KB on devices) and an object shared
  in a message is encoded once per reference, so a message holding the
  same empty map K times needs K map instances in one page. Measured on a
  host: 500 maps (about 1 KB) are decoded; 1,000 (about 2 KB) to the
  system process end the VM ("Out of memory in system process;
  aborting": `report_allocation_failure` calls `OS::out_of_memory`, since
  receiving is not one of the recoverable primitives above), and 2,000
  to a trusted provider end the provider (`ALLOCATION_FAILED` escapes its
  RPC processing task). Expected on a device, not run: about 200 maps
  (about 420 bytes, within the 8 KB message quota) restart the device,
  at every boot if the sandbox is a boot container. Reported by an audit
  (opentoit-sandbox-artifacts/audit-trusted-decoders/, F1; code and
  logs checked by the review of 2026-12-30); a fix is planned (branch
  fix/decoder-instance-allocation).
- A message type that the receiver has no handler for makes it print
  `WARNING: unhandled system message <type>` itself
  (`MessageProcessor_.invoke-handler`, lib/core/message_.toit): in the
  system process and in a trusted provider that line has no prefix and is
  charged to no budget. A sandbox may send type 7
  (`SYSTEM_RPC_NOTIFY_RESOURCE`) and every type from 64 up
  (`PrimitivePolicy::may_send_type`), to the system process without a
  grant: measured on a host, 1,376,606 such lines (50.9 MB) in 5 s,
  against 105 KB through the print service in the same time. Reported by
  an audit (opentoit-sandbox-artifacts/audit-trusted-decoders/, F3;
  code and logs checked by the review of 2026-12-30); a fix is planned
  (branch fix/trace-laundering).
- The experimental sandbox network provider (reported by an audit,
  opentoit-sandbox-artifacts/audit-trusted-decoders/, N1-N5; code and
  logs checked by the review of 2026-12-30, measured on a host; a fix is
  planned on branch fix/network-provider-limits): (N1) a connect may name
  one of the session's roots many times (`ClientRoots.select` neither
  removes duplicates nor bounds the count), and every copy is a candidate
  the TLS verification tries; with a crafted root (an RSA key of 4096 or
  8192 bits with a huge exponent) and a server the sandbox may reach,
  the VM's single TLS thread, which runs every process' handshakes, was
  busy for about 30 s, and a trusted handshake beside it failed after
  30 s (expected worse on a device, not run); (N2) the HTTP client
  charges the body only: chunk-size lines, chunk extensions, the CRLFs
  and the trailer are read without being charged, and the trailer loop
  ends only at the request's deadline (1.6 GB read in 20 s against a
  policy of 100 KB a day); (N3) roots are bounded per client session (4
  roots, 8 KB in all), and a sandboxed process may open 32 sessions:
  128 roots of 256 KB in all, the provider's heap from 9.5 KB to 306 KB, charged to no
  one; (N4) the pool key of an HTTP request is built from the duplicated
  root ids, in the provider's heap before any connection; (N5) the framing
  of a chunked request body is not charged (one-byte writes send about
  eight times the charged bytes).
- Minor, reported by the same audit (opentoit-sandbox-artifacts/
  audit-trusted-decoders/; the code read by the review of 2026-12-30,
  not run by it; fixes planned on branch fix/trace-laundering): (F4)
  every sandboxed provider is registered at the same low priority, so a
  second granted sandbox providing the same service makes an opted-in
  trusted client's discovery fail with "Cannot disambiguate" (no trusted
  provider for the uuid; `--provider-pid` avoids it); (C1) a malformed
  snapshot bundle given to `toit run --untrusted` ends the host
  launcher's system process with exit 1 before anything runs (hosts
  only); the system process' RPC broker answers a handler's exception
  with the exception's trace (lib/rpc/broker.toit), so a sandboxed
  caller receives the system process' own trace bytes.
- The capability services (storage, GPIO, I2C, network policies per
  image) have the gaps listed in "Capability services": a collision of
  the 128-bit image id unless the installer compares the whole digest,
  new ids (empty storage, grants to re-key) after an SDK upgrade, denial
  of service between sandboxes through the shared limits, a write burst per boot, no time bound per
  storage request, raw I2C access, no heap quota on the providers started
  at boot.

## Resolved design questions (historical)

Previously open questions now closed in implementation and regression tests:

- **Mailbox quotas per receiver** (`mailbox-quota-scope`; until 2026-12-26
  an open question: "Owner's position: per-sender (per-group) accounting
  across receivers is to be investigated; until then the shared
  per-receiver bound stays"). Now a share per sender group and receiver
  (see "Mailbox shares"): no lockout, and a receiver that doesn't process
  its messages holds only the shares in its own mailbox. The shared
  per-receiver bound stays at receivers with mailbox quotas, at 3 x their
  quotas for all sandboxed groups together (a quarter of the mailbox for
  trusted senders); at receivers without quotas it is gone. The amplification
  across receivers remains (a quota per receiver a sandbox may send to);
  on the ESP32 and the EC618 the floor bounds it (a Zephyr build has no
  floor). The single budget per sender over all
  receivers of 8d4f22061 removed the amplification but let any stuck
  receiver take away all of a sandbox's messaging.
- **Discovery's `watch` is now grant-gated** (`watch-pid-probe`):
  untrusted `watch` calls verify send-grant authorization via a
  non-mutating grant query before observing target liveness, returning
  `PERMISSION_DENIED` for ungranted live or missing PIDs alike.

## Threats tested

Adversarial tests of the message gate and the quotas. Each test is in
`tests/sandbox/`; "holds" means the test asserts the expected outcome,
"fixed" that the test found a bug that was fixed with it, and "gap" that
the test asserts the current (unwanted) behavior of an open design gap
and must be updated when the gap is closed.

| Threat | Expected outcome | Test | Result | Open decision |
|---|---|---|---|---|
| Send to guessed or scanned pids | `PERMISSION_DENIED` for live and missing pids alike | `send-scan-pids`, `send-arbitrary-pid` | holds | |
| Send to a provider before its discovery returns (race the grant) | denied until the system process issues the grant, which it does before it replies | `grant-lifecycle` | holds | |
| Reuse the pid of a dead provider | the old grant is inert (send returns false); a new provider gets a new, larger pid that the old grant doesn't cover | `grant-lifecycle` | holds; pids are a 32-bit counter (`Scheduler::next_process_id`) that would only wrap after 2^31 process creations | |
| Send to an exited pid of the own group | | | not applicable: a sandbox can't spawn (`core-spawn`, `quota-processes`) | |
| Forge system message types (terminated, spawned, notify-terminated, external notifications, reserved types) | `PERMISSION_DENIED` | `forge-*` | holds | |
| Forge RPC replies and resource notifications for another process' pending requests; cancel them | no effect (replies and cancels are matched on id and sender pid) | `forge-rpc-reply` | holds; the test failed in about 15% of runs under load: the forged messages filled the driver's mailbox share, so the sandbox's own reply to the driver's `close` failed and terminated it (fixed with the next row) | |
| Make a provider's reply fail: ask a trusted provider with a message size quota for a large reply; fill a trusted client's mailbox (another sandbox's share, the provider's own share) so that a sandboxed provider's reply doesn't fit | the call fails or is delayed, the provider keeps serving its other clients | `rpc-reply-too-large`, `rpc-reply-full-mailbox` | fixed: `QUOTA_EXCEEDED` escaped the broker's processing task and terminated the provider (a sandbox could take a trusted provider with a `message-bytes` quota, or another sandbox's service, away from every client). See "Replies that can't be sent" | |
| Use, close, or close resources of another process' service clients (known client ids, guessed handles) | `SERVICE_CLIENT_NOT_OWNED` | `forge-client-id` | holds | |
| Malformed `SYSTEM_RPC_REQUEST`, `_CANCEL` or `SYSTEM_TRACE` payload (null, byte array, empty list, non-integer id or name) to the system process or a provider | dropped | `forge-rpc-request-malformed` | fixed: a single message killed the receiver (the system process and with it the VM, exit code 1); still open: a well-formed message holding about a thousand references to one empty map ends the system process (and the VM) or a trusted provider on a host, about 200 expected on a device (Known gaps; planned on branch fix/decoder-instance-allocation) | |
| Flood one mailbox | `QUOTA_EXCEEDED` at the sender group's share | `flood-system`, `mailbox-flood-provider`, `mailbox-*-flood-self`, `message-too-large` | holds for what is queued at a time; not for how long: a flood of the system process holds up its RPCs, a manager's stop included (Known gaps) | |
| Flood every receiver it may send to | memory bounded per sandbox | `mailbox-quota-scope` | gap: one share per receiver a sandbox may send to, so G sandbox groups and T trusted processes hold up to G x (T + 1) x `max_mailbox_bytes`, where G counts every group, alive or exited, that still has messages queued (a container restarted k times while a receiver is stuck counts k times; see "Mailbox shares"); on the ESP32 and the EC618 the floor stops it at 16 KB free, for all sandboxes alike (a Zephyr build has no floor). The single budget over all receivers (8d4f22061) bounded this at one quota per sandbox but let a stuck receiver take a sandbox's messaging away (next rows) | accepted: the floor bounds the ESP32 and the EC618 (not a Zephyr build); a per-sandbox total would bring back the next rows |
| Make a sandbox unable to reach the system process or other providers: a receiver (a stuck provider, a client) that doesn't process its messages | the sandbox still prints, discovers and serves its other clients | `mailbox-quota-scope`, `mailbox-stuck-client` | fixed: with one outbound budget per sandbox (8d4f22061) the stuck receiver held all of it (print and discovery threw `QUOTA_EXCEEDED`; a sandboxed provider replied to no one); now shares per receiver | |
| Lock other sandboxes out of a receiver | each sandbox has its own quota at a receiver | `mailbox-quota-scope`, `rpc-reply-full-mailbox` | fixed: before 8d4f22061 one count per receiver over all sandboxed senders (one sandbox locked the others out); now a share per sender group, at most a quarter of a receiver with its own mailbox quotas, and all groups together at most three quarters there (three groups can fill that part and refuse a fourth; trusted senders keep a quarter: `mailbox-receiver-aggregate`); no bound over all groups at a receiver without quotas | |
| Fill the system process' RPC queue (requests without waiting for replies) | other containers' requests to the system process succeed (they may wait while a sandbox keeps the system process' mailbox non-empty: Known gaps) | `rpc-queue-flood-system` | fixed: about 2% of a trusted client's requests failed with "Cannot enqueue more requests"; the test failed in 1 to 6% of runs on an idle machine: its sandbox processed its mailbox only when a send failed, so when the system process kept up with the flood, more than 1024 replies arrived unprocessed and the VM ended the sandbox (244, as specified; the sandbox now counts its unanswered requests). In one such run the driver's request failed with "Cannot enqueue more requests": the requests of the ended sandbox still in the system process' mailbox were taken without the per-process limit (fixed, see the limits of service providers above) | |
| Take all processing tasks of a provider with slow requests | other clients are served | `rpc-slow-requests` | fixed: a trusted ping waited 2.5 s | |
| Register many services, pending discoveries or clients, with large strings | bounded memory in the system process | `discovery-quota` | fixed: the VM grew by 1.5 GB in 6 s | |
| Register a malformed service (wrong value types) for a trusted service's uuid | refused | `listen-malformed` | fixed: a tag that wasn't a string made every client with a restricted selector (including `deny --tag="untrusted-provider"`) throw | |
| Malformed calls to discovery and the sandbox print service (wrong types and shapes, bad method indexes, deep nesting, large arguments) | exception reply, the system process keeps working | `system-service-malformed` | holds | |
| External byte arrays in messages | charged to the mailbox quota like copies (the message size includes externals) | `message-too-large` | holds (primitive audit) | |
| Uncharged native memory: resource groups from `timer.init` in a loop, adding and removing a finalizer in a loop, `remove_finalizer` on an external byte array | charged to the container or bounded | `resource-group-churn`, tests/`finalizer-churn-test`, tests/`remove-finalizer-external-test` | fixed: 64 bytes of VM memory per call; 200 MB per 5M finalizer toggles; the external memory leaked; `get_generic_resource_group` had the same problem and is no longer allowed (`core-get-generic-resource-group`) | |
| Uncharged finalizer nodes: `add_finalizer` on fresh objects that are dropped, in a loop that never yields (the collected objects' nodes wait for the finalizer task, holding no heap memory) | the nodes charged to the heap quota | `finalizer-node-quota` | fixed (branch proofs/uncharged-memory): 300,000 nodes, 8.8 MB of VM growth against a 32 KB quota (32-bit host, 4 KB pages; 14.3 MB on 64-bit hosts with 64 KB); now 896 nodes, then `MALLOC_FAILED` | |
| Keep a scheduler thread inside a primitive (a kill only takes effect when it returns): `process_send` of a shared object graph, `bitmap.blit` with zero strides | the primitive stops early | `message-shared-graph`, `blit-unbounded-work` | fixed: days and hours per call; the other C++ primitives of the untrusted set are linear in their quota-bounded arguments (docs/sandbox-primitive-audit.md) | |
| Read what other processes freed | a new byte array or string is zeroed before any payload write | tests/`off-heap-byte-array-cleared-test`, tests/ctest/`string-zero-init-test` | fixed: `create_off_heap_byte_array` is disallowed (`core-external-byte-array`), large `ByteArray`s are cleared (`cli/large-byte-array`), and both `ObjectHeap::allocate_internal_string` and `Process::allocate_string(word)` zero `[0..length)` (verified with ESBMC killed mutants) | |
| Send strings that aren't valid UTF-8 (crafted literals or string slices) to receivers that rely on valid ones; over-read with them | crafted literals rejected at launch; strings from crafted slices refused when sent, conversions stay inside the string | `invalid-utf-8-literal`, `cli/invalid-strings-snapshot` | fixed: delivered to the system process; `string-to-utf-16` read up to 7 bytes past the string. The literals of format-2 programs are now checked at launch (`loaded_ok`); the run-time checks make the strings with cut string slices (they used a format-1 program while untrusted format 1 could be allowed) | |
| Create processes or groups; write flash | denied | `core-spawn`, `quota-processes`, `system-container-service`, `system-storage-service`, `module-flash-registry` | holds; no other path found | |
| Starve the scheduler: tight loop, the longest primitives on 16 MB objects (15 ms on the host), recursion, 100 yielding tasks | the sibling and the system process answer within a few ms | `scheduler-starvation` | holds (also with the VM pinned to one core), for CPU; not while a sandbox floods the system process with messages, which holds up its RPCs (Known gaps); run-time limit and CPU budget: `quota-run-time`, `quota-cpu-budget` | |
| Raise the own priority | denied | `core-process-set-priority` | holds; no other path found | |
| Survive the own kill (services, used clients, queued messages, pending discovery, timers, tasks, finalizers) | all gone; clients of its services fail | `kill-cleanup` | holds | |
| Read process statistics | denied | `core-process-stats` | holds | |
| Probe pids and observe process lifetimes through the discovery service's `watch` | no information about processes it may not talk to | `watch-pid-probe` | fixed: untrusted `watch` checks send-grant authorization and returns `PERMISSION_DENIED` for ungranted live or missing pids alike | |
| Provide a service a trusted client expects before the trusted provider is up | trusted clients don't use sandbox providers | `provider-denied`, `service-squat`, `provider-grant` | fixed: without a trusted provider a plain selector opened the sandbox's. Registration is now refused unless the launch policy grants it, and granted providers are only discovered by trusted clients that opt in | |
| Reach a trusted container's service by its uuid | only services meant for sandboxes | `heat-pump` | fixed: providers outside the system process accepted sandboxed clients unless they opted out. Serving sandboxes is now opt-in for every provider, and discovery doesn't return (or grant) providers that don't opt in | |
| Use a service that accepts sandboxes but isn't on the container's service list: by discovery, by sending to the provider's pid directly, by opening a provider in the system process directly | not discovered; `PERMISSION_DENIED` from the VM (no grant) or from the system process | `service-allow-list`, `net/socket-echo`, `net/http-limits` | holds (new mechanism) | |
| Reach internal hosts through the sandbox network: an allowed name that resolves to a private or loopback address, an address instead of the allowed name, paths with dot segments or encoded dots, headers that change the framing; another sandbox's roots or policy | `CONNECT_FAILED`, `NETWORK_DENIED`, `INVALID_ARGUMENT`, `TLS_FAILED` | `net/socket-echo`, `net/http-limits`, `net/roots`, `net/policy-modes`, `net/tls-policy` (on a classic ESP32 too) | holds (experimental provider) | |
| Exhaust the sandbox network provider: many connections, attempts, bytes, roots, a flood of calls next to a trusted network client | `NETWORK_QUOTA_EXCEEDED`; the trusted client's round trips stay at a few ms | `net/socket-limits`, `net/roots`, `net/flood` | holds (experimental provider), for the limits it tests; not for one connect that names a crafted root hundreds of times (the TLS thread busy for about 30 s, trusted handshakes failing), HTTP framing and trailers read uncharged, or roots per session rather than per container (Known gaps, N1-N5; planned on branch fix/network-provider-limits) | |
| Flood or spoof the console through traces and prints | bounded, attributed output | `console-rate-limit` | fixed: for prints and a sandbox's own traces; not for a sandbox's trace laundered through a trusted client or for the receiver's "unhandled system message" lines (Known gaps; planned on branch fix/trace-laundering): per-group `SandboxOutputBudget_` (16 KB burst, 4 KB/s refill) and every line prefixed `[sandbox <gid>] `, control characters but tab, U+2028/U+2029, the bidirectional embeddings, overrides and isolates, and invalid UTF-8 written as `?` (2026-12-29/30); traces not prefixed and not decoded, on hosts and devices (fixed text and base64 only; until 3deffd961 and 109728893 the host decoded them, with an unbounded decoder, and wrote them to stderr unsanitized); accepted: a line wider than the terminal wraps unprefixed, invisible format characters pass | general per-client service call budget remains planned: docs/sandbox-service-limits.md |
| Read, overwrite or clear another container's stored data; take its pins, bus addresses or network policy (after a reboot with another set or order of containers, by a group id that named another container before) | data and grants go to the installed image they belong to | `sandbox-storage-identity`, `sandbox-grant-identity`, `sandbox-storage-service`, `sandbox-hardware-services`, `sandbox-network-upgrade` | fixed (branch fix/service-identity): the providers keyed namespaces and grants by group id (a per-boot counter in load order); a container started first after a reboot read the data of the one that had its group id before. Now keyed by image id, with the install stamp for stored data | see the next row for the image id itself |
| Fill or wear out the flash partition behind the sandbox storage provider; grow the provider's memory | bounded for all namespaces together; deleted with the image | `sandbox-storage-limits`, `sandbox-storage-identity` | fixed (branch fix/service-identity): only a per-namespace quota; 128 KB stored in 8 namespaces, 78 MB written in a loop, every namespace cached, a failed write still served. Now 24 KB and 16 namespaces in all, 64 KB of writes per hour (32 KB per namespace), 4 KB cache, namespaces of uninstalled images deleted | 6 KB more per boot (the budgets start with a burst); one image may hold 16 of the 24 KB (4 KB on small devices) and half the write budget; the providers have no heap quota when started at boot |
| Take the grants or stored data of another application by writing its image id into an image's header (claim a configured id before the application is installed, or between the uninstall of a version and the install of its update; then block the application's install with `ALREADY_INSTALLED`); same program with other assets under the victim's id | the id of an untrusted image is its content id; the stamp covers the assets | `sandbox-identity-claim` | fixed (branch fix/service-identity, after the reviews): the id was 16 bytes the author wrote, unchecked, and the stamp left out the assets; then an image installed trusted with the victim's id and run sandboxed got the victim's pin. Now the image writer refuses an untrusted image whose id is not the SHA-256 of its bytes (`INVALID_IMAGE_ID`) and marks the image checked; a sandbox from an unchecked image (installed trusted, or by an earlier firmware) gets no grants and no storage; the stamp covers the assets | a collision of the 128-bit id (about 2^64 SHA-256 computations) unless the installer compares `content-digest`; run trusted, an image is served by whatever id its installer wrote |
| Configure a granted GPIO pin beyond its grant (pulls, open drain); keep pins or devices after the grant is revoked; open many I2C devices | refused; closed (also when only a pull or open drain is taken away); bounded per container | `sandbox-grant-identity`, `sandbox-grant-revocation`, `sandbox-hardware-services` | fixed (branch fix/service-identity; a narrowed pull or open drain stayed in force and the I2C bound was per service client, 20 devices through 5 clients, until the review) | raw I2C writes to a granted address can reprogram the device |
| Timing and counting side channels | | | accepted: `Time.monotonic-us` shows the load of the machine; the own pid tells how many processes were created since boot | |
