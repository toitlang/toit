// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Restart hazards of I/O primitives.
//
// A primitive that fails for want of memory (MALLOC_FAILED,
// ALLOCATION_FAILED) is called again from the start after a garbage
// collection. An I/O primitive that has an effect before an allocation that
// can fail (an accepted connection, an opened descriptor, bytes written)
// repeats or loses that effect. The test makes every allocation of a call
// fail in turn (the k-th allocation and all after it, heap or malloc, see
// prim-retry-test.cc; the linker routes them through the wrappers below,
// CMakeLists.txt) and checks, for each failure reported as an
// out-of-memory error, that the call had no effect the second call cannot
// see: the connection is still there, no descriptor leaked, no byte was
// written. It also checks a few leaks of successful and failing calls.

#if defined(__linux__)

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <dirent.h>
#include <malloc.h>
#include <poll.h>

#include <functional>
#include <string>
#include <vector>

#include "../../src/top.h"

#define private public
#define protected public
#include "../../src/compiler/compiler.h"
#include "../../src/flags.h"
#include "../../src/flash_registry.h"
#include "../../src/heap.h"
#include "../../src/objects_inline.h"
#include "../../src/os.h"
#include "../../src/primitive.h"
#include "../../src/process.h"
#include "../../src/process_group.h"
#include "../../src/resource.h"
#include "../../src/scheduler.h"
#include "../../src/snapshot.h"
#include "../../src/vm.h"
#undef private
#undef protected

// ---------------------------------------------------------------------------
// Allocation failure injection (as in prim-retry-test.cc).

namespace {

bool armed = false;
int events = 0;
int fail_from = -1;
int live_count = 0;          // Blocks malloced by the call and not freed.

bool inject() {
  if (!armed) return false;
  int event = events++;
  return fail_from >= 0 && event >= fail_from;
}

}  // namespace

#if __SIZEOF_POINTER__ == 8
#define HEAP_ALLOCATE(prefix) prefix##_ZN4toit12TwoSpaceHeap8allocateEm
#else
#define HEAP_ALLOCATE(prefix) prefix##_ZN4toit12TwoSpaceHeap8allocateEj
#endif

extern "C" {
void* __real_malloc(size_t size);
void* __real_calloc(size_t count, size_t size);
void* __real_realloc(void* pointer, size_t size);
void __real_free(void* pointer);
void* HEAP_ALLOCATE(__real_)(void* self, uintptr_t size);

void* __wrap_malloc(size_t size) {
  if (inject()) return null;
  void* result = __real_malloc(size);
  if (armed && result != null) live_count++;
  return result;
}

void* __wrap_calloc(size_t count, size_t size) {
  if (inject()) return null;
  void* result = __real_calloc(count, size);
  if (armed && result != null) live_count++;
  return result;
}

void* __wrap_realloc(void* pointer, size_t size) {
  if (inject()) return null;
  void* result = __real_realloc(pointer, size);
  if (armed && result != null && pointer == null) live_count++;
  return result;
}

void __wrap_free(void* pointer) {
  if (armed && pointer != null) live_count--;
  __real_free(pointer);
}

void* HEAP_ALLOCATE(__wrap_)(void* self, uintptr_t size) {
  if (inject()) return null;
  return HEAP_ALLOCATE(__real_)(self, size);
}
}

namespace toit {

#define MODULE_INDEX(name, entry) MODULE_INDEX_##name,
enum { MODULES(MODULE_INDEX) };
#undef MODULE_INDEX

#define TCP_INDEX(name, arity) TCP_##name,
enum { MODULE_TCP(TCP_INDEX) };
#undef TCP_INDEX
#define UDP_INDEX(name, arity) UDP_##name,
enum { MODULE_UDP(UDP_INDEX) };
#undef UDP_INDEX
#define UART_INDEX(name, arity) UART_##name,
enum { MODULE_UART(UART_INDEX) };
#undef UART_INDEX
#define FILE_INDEX(name, arity) FILE_##name,
enum { MODULE_FILE(FILE_INDEX) };
#undef FILE_INDEX

typedef Object* (*PrimitiveFunction)(Process* process, Object** args);

static Program* program = null;
static ProcessGroup* group = null;
static int failures = 0;

static void fail(const char* name, int k, const std::string& what) {
  failures++;
  printf("FAIL %s, allocation %d fails: %s\n", name, k, what.c_str());
}

static Process* new_process() {
  InitialMemoryManager manager;
  if (!manager.allocate()) FATAL("no memory");
  manager.global_variables = program->global_variables.copy();
  Process* process = _new Process(program, group, null, &manager);
  // No allocation limit: only the injected failures fail.
  process->object_heap()->limit_ = process->object_heap()->max_heap_size_;
  return process;
}

static void delete_process(Process* process) {
  group->begin_process_teardown(process);
  delete process;
  group->finish_process_teardown();
}

static Object* call(Process* process, int module, int index, const std::vector<Object*>& args) {
  Object* slots[16];
  word n = args.size();
  for (word i = 0; i < n; i++) slots[n - 1 - i] = args[i];
  Object* dummy[1] = { null };
  Object** pointer = n == 0 ? &dummy[0] : &slots[n - 1];
  const PrimitiveEntry* entry = Primitive::at(module, index);
  if (entry == null || entry->function == null) FATAL("no primitive %d/%d", module, index);
  return reinterpret_cast<PrimitiveFunction>(entry->function)(process, pointer);
}

static Object* armed_call(Process* process, int module, int index, const std::vector<Object*>& args, int fail) {
  events = 0;
  fail_from = fail;
  live_count = 0;
  armed = true;
  Object* result = call(process, module, index, args);
  armed = false;
  return result;
}

static bool is_oom(Object* result) {
  if (!Primitive::is_error(result)) return false;
  Object* value = Primitive::unmark_from_error(program, result);
  return value == program->malloc_failed() || value == program->allocation_failed();
}

static std::string describe(Object* result) {
  if (result == program->null_object()) return "null";
  if (is_smi(result)) return "smi " + std::to_string(Smi::value(result));
  if (Primitive::is_error(result)) {
    Object* value = Primitive::unmark_from_error(program, result);
    if (is_string(value)) return std::string("error ") + String::cast(value)->as_cstr();
    return "error";
  }
  return "object";
}

static Object* checked(Object* object, const char* what) {
  if (object == null || Primitive::is_error(object)) FATAL("%s failed: %s", what, describe(object).c_str());
  return object;
}

static int open_descriptors() {
  int count = 0;
  DIR* dir = opendir("/proc/self/fd");
  if (dir == null) FATAL("no /proc/self/fd");
  while (struct dirent* entry = readdir(dir)) {
    if (entry->d_name[0] != '.') count++;
  }
  closedir(dir);
  return count - 1;  // The directory's own descriptor.
}

// Waits until the descriptor is readable (a listening socket: a
// connection is pending), for at most `ms` milliseconds.
static bool readable(int fd, int ms) {
  struct pollfd entry = { fd, POLLIN, 0 };
  return poll(&entry, 1, ms) == 1;
}

static int resource_fd(Object* proxy) {
  return static_cast<int>(ByteArray::cast(proxy)->as_external<IntResource>()->id());
}

static int local_port(int fd) {
  struct sockaddr_in address;
  socklen_t length = sizeof(address);
  if (getsockname(fd, reinterpret_cast<sockaddr*>(&address), &length) != 0) FATAL("getsockname");
  return ntohs(address.sin_port);
}

static ByteArray* localhost(Process* process) {
  ByteArray* result = process->allocate_byte_array(4);
  if (result == null) FATAL("no memory");
  uint8 bytes[4] = { 127, 0, 0, 1 };
  memcpy(ByteArray::Bytes(result).address(), bytes, 4);
  return result;
}

static String* string(Process* process, const char* content) {
  String* result = process->allocate_string(content);
  if (result == null) FATAL("no memory");
  return result;
}

// The event source closes the descriptors of a torn down process on its own
// thread: waits until they are closed.
static void settle(int descriptors) {
  for (int i = 0; i < 2000 && open_descriptors() > descriptors; i++) usleep(1000);
}

// Runs `attempt(k)` for k = 0, 1, ... until a call with the k-th
// allocation failing no longer fails for want of memory.
static void for_each_failure(const char* name, std::function<bool(int)> attempt) {
  int checked_failures = 0;
  int descriptors = open_descriptors();
  for (int k = 0; k < 64; k++) {
    bool oom = attempt(k);
    settle(descriptors);
    if (!oom) {
      printf("%-44s %2d out-of-memory failures checked\n", name, checked_failures);
      return;
    }
    checked_failures++;
  }
  fail(name, -1, "more than 64 allocations");
}

// ---------------------------------------------------------------------------
// The cases.

// tcp.accept: a pending connection must survive a failed accept.
static void test_tcp_accept() {
  for_each_failure("tcp.accept keeps the connection", [](int k) -> bool {
    Process* process = new_process();
    Object* group_proxy = checked(call(process, MODULE_INDEX_tcp, TCP_init, {}), "tcp.init");
    Object* listener = checked(call(process, MODULE_INDEX_tcp, TCP_listen,
        { group_proxy, string(process, "127.0.0.1"), Smi::from(0), Smi::from(4) }), "tcp.listen");
    int client = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons(local_port(resource_fd(listener)));
    if (connect(client, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0) FATAL("connect");
    if (!readable(resource_fd(listener), 5000)) FATAL("the connection did not arrive");
    Object* result = armed_call(process, MODULE_INDEX_tcp, TCP_accept, { group_proxy, listener }, k);
    bool oom = is_oom(result);
    if (oom) {
      Object* retry = call(process, MODULE_INDEX_tcp, TCP_accept, { group_proxy, listener });
      if (retry == process->null_object() || Primitive::is_error(retry)) {
        fail("tcp.accept", k, "the connection is gone after the failed call: the second accept gives " + describe(retry));
      }
    } else if (result == process->null_object() || Primitive::is_error(result)) {
      fail("tcp.accept", k, "no connection: " + describe(result));
    }
    close(client);
    delete_process(process);
    return oom;
  });
}

// tcp.connect: a failed connect must not have connected.
static void test_tcp_connect() {
  for_each_failure("tcp.connect makes no connection", [](int k) -> bool {
    int server = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    struct sockaddr_in address = {};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(server, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0) FATAL("bind");
    if (listen(server, 4) != 0) FATAL("listen");
    int port = local_port(server);
    Process* process = new_process();
    Object* group_proxy = checked(call(process, MODULE_INDEX_tcp, TCP_init, {}), "tcp.init");
    Object* result = armed_call(process, MODULE_INDEX_tcp, TCP_connect,
        { group_proxy, localhost(process), Smi::from(port), Smi::from(0) }, k);
    bool oom = is_oom(result);
    // A connection the failed call made arrives within the wait: on the loopback
    // device the handshake needs no network.
    readable(server, oom ? 200 : 5000);
    int pending = accept4(server, null, null, SOCK_NONBLOCK);
    if (oom && pending >= 0) {
      fail("tcp.connect", k, "the failed call connected to the server");
    } else if (!oom && pending < 0) {
      fail("tcp.connect", k, "no connection: " + describe(result));
    }
    if (pending >= 0) close(pending);
    close(server);
    delete_process(process);
    return oom;
  });
}

// udp.create_socket and udp.bind: no descriptor may leak.
static void test_udp(const char* name, int index) {
  for_each_failure(name, [&](int k) -> bool {
    Process* process = new_process();
    Object* group_proxy = checked(call(process, MODULE_INDEX_udp, UDP_init, {}), "udp.init");
    std::vector<Object*> args = { group_proxy };
    if (index == UDP_bind) {
      args.push_back(localhost(process));
      args.push_back(Smi::from(0));
    }
    int before = open_descriptors();
    Object* result = armed_call(process, MODULE_INDEX_udp, index, args, k);
    bool oom = is_oom(result);
    if (oom && open_descriptors() != before) {
      fail(name, k, "the failed call left " + std::to_string(open_descriptors() - before) + " descriptor(s) open");
    }
    delete_process(process);
    return oom;
  });
}

// uart.create_path: no descriptor may leak, and the device (here a
// pseudo terminal) must still be free for the second call (create_path
// locks it).
static void test_uart_create_path() {
  int master = posix_openpt(O_RDWR | O_NOCTTY);
  if (master < 0 || grantpt(master) != 0 || unlockpt(master) != 0) FATAL("no pseudo terminal");
  std::string path = ptsname(master);
  for_each_failure("uart.create_path leaks no descriptor", [&](int k) -> bool {
    Process* process = new_process();
    Object* group_proxy = checked(call(process, MODULE_INDEX_uart, UART_init, {}), "uart.init");
    std::vector<Object*> args = { group_proxy, string(process, path.c_str()), Smi::from(115200),
                                  Smi::from(8), Smi::from(1), Smi::from(1) };
    int before = open_descriptors();
    Object* result = armed_call(process, MODULE_INDEX_uart, UART_create_path, args, k);
    bool oom = is_oom(result);
    if (oom) {
      if (open_descriptors() != before) {
        fail("uart.create_path", k, "the failed call left " + std::to_string(open_descriptors() - before) + " descriptor(s) open");
      }
      Object* retry = call(process, MODULE_INDEX_uart, UART_create_path, args);
      if (Primitive::is_error(retry)) fail("uart.create_path", k, "the second call fails: " + describe(retry));
    }
    delete_process(process);
    return oom;
  });
  close(master);
}

// uart.write with a break, on a descriptor that is not a terminal (a pipe):
// the break's terminal call fails, and its error must not make the
// primitive write the bytes again.
static void test_uart_write() {
  for_each_failure("uart.write writes once", [](int k) -> bool {
    int pipe_fds[2];
    if (pipe2(pipe_fds, O_NONBLOCK) != 0) FATAL("pipe");
    Process* process = new_process();
    Object* group_proxy = checked(call(process, MODULE_INDEX_uart, UART_init, {}), "uart.init");
    USE(group_proxy);
    IntResource* resource = _new IntResource(null, pipe_fds[1]);
    ByteArray* proxy = process->object_heap()->allocate_proxy();
    if (resource == null || proxy == null) FATAL("no memory");
    proxy->set_external_address(resource);
    ByteArray* data = process->allocate_byte_array(5);
    memcpy(ByteArray::Bytes(data).address(), "hello", 5);
    std::vector<Object*> args = { proxy, data, Smi::from(0), Smi::from(5), Smi::from(1) };
    Object* result = armed_call(process, MODULE_INDEX_uart, UART_write, args, k);
    bool oom = is_oom(result);
    char buffer[64];
    ssize_t written = read(pipe_fds[0], buffer, sizeof(buffer));
    if (oom && written > 0) {
      fail("uart.write", k, std::to_string(written) + " bytes written by a call that failed for want of memory (the second call writes them again)");
    }
    proxy->clear_external_address();
    delete resource;
    close(pipe_fds[0]);
    close(pipe_fds[1]);
    delete_process(process);
    return oom;
  });
}

// file.read_file_content_posix of a file shorter than the given size, and
// file.realpath: no descriptor and no malloced block may be left.
static void test_file() {
  char path[] = "/tmp/io-retry-XXXXXX";
  int fd = mkstemp(path);
  if (fd < 0 || write(fd, "abc", 3) != 3) FATAL("temporary file");
  close(fd);
  Process* process = new_process();
  int before = open_descriptors();
  Object* result = armed_call(process, MODULE_INDEX_file, FILE_read_file_content_posix,
                              { string(process, path), Smi::from(10) }, -1);
  if (!Primitive::is_error(result)) fail("file.read_file_content_posix", -1, "a short file read without an error");
  if (open_descriptors() != before) fail("file.read_file_content_posix", -1, "a descriptor leaked on a short file");
  // realpath mallocs its result inside the C library (not through the
  // wrappers): the C library's count of allocated bytes shows a leak.
  Object* path_string = string(process, path);
  const int CALLS = 100;
  size_t allocated_before = mallinfo2().uordblks;
  for (int i = 0; i < CALLS; i++) {
    result = call(process, MODULE_INDEX_file, FILE_realpath, { path_string });
    if (Primitive::is_error(result)) fail("file.realpath", -1, "failed: " + describe(result));
  }
  size_t allocated_after = mallinfo2().uordblks;
  if (allocated_after > allocated_before + CALLS * strlen(path) / 2) {
    fail("file.realpath", -1, std::to_string(allocated_after - allocated_before) + " bytes more malloced after " +
         std::to_string(CALLS) + " calls");
  }
  printf("%-44s checked\n", "file: short read_file_content, realpath");
  delete_process(process);
  unlink(path);
}

// file.read on a descriptor that reports an error (a non-blocking pipe
// without data): an error, not a loop with a negative fill count.
static void test_file_read_error() {
  int pipe_fds[2];
  if (pipe2(pipe_fds, O_NONBLOCK) != 0) FATAL("pipe");
  Process* process = new_process();
  Object* result = call(process, MODULE_INDEX_file, FILE_read, { Smi::from(pipe_fds[0]) });
  if (!Primitive::is_error(result) || is_oom(result)) {
    fail("file.read", -1, "no error (other than out-of-memory) for a read that fails: " + describe(result));
  }
  printf("%-44s checked\n", "file.read of a failing descriptor");
  delete_process(process);
  close(pipe_fds[0]);
  close(pipe_fds[1]);
}

// Primitive::os_error with an operation: the formatted message is freed.
static void test_os_error() {
  Process* process = new_process();
  events = 0;
  fail_from = -1;
  live_count = 0;
  armed = true;
  Object* result = Primitive::os_error(EINVAL, process, "test");
  armed = false;
  if (!Primitive::is_error(result) || is_oom(result)) fail("os_error", -1, "no error string");
  if (live_count != 0) fail("os_error", -1, std::to_string(live_count) + " malloced block(s) leaked");
  printf("%-44s checked\n", "os_error frees its message");
  delete_process(process);
}

}  // namespace toit

int main(int argc, char** argv) {
  using namespace toit;
  if (argc != 2) FATAL("expected fixture source");
  setvbuf(stdout, null, _IONBF, 0);
  FlashRegistry::set_up();
  OS::set_up();
  ObjectMemory::set_up();
  auto bundle = SnapshotBundle::invalid();
  {
    compiler::Compiler compiler;
    bundle = compiler.compile(argv[1], null, null, {
      .dep_file = null,
      .dep_format = compiler::Compiler::DepFormat::none,
      .project_root = null,
      .force = false,
      .werror = true,
    });
  }
  if (!bundle.is_valid()) FATAL("fixture compilation failed");
  {
    AllowThrowingNew allow_throwing_new;
    VM vm;
    vm.load_platform_event_sources();
    auto image = bundle.snapshot().read_image(null);
    program = image.program();
    group = ProcessGroup::create(1, program);
    test_tcp_accept();
    test_tcp_connect();
    test_udp("udp.create_socket leaks no descriptor", UDP_create_socket);
    test_udp("udp.bind leaks no descriptor", UDP_bind);
    test_uart_create_path();
    test_uart_write();
    test_file();
    test_os_error();
    // Last: before the fix, the read looped forever.
    test_file_read_error();
    delete group;
    image.release();
  }
  free(bundle.buffer());
  ObjectMemory::tear_down();
  OS::tear_down();
  FlashRegistry::tear_down();
  if (failures != 0) {
    printf("%d failures\n", failures);
    return 1;
  }
  printf("No I/O primitive lost, leaked or repeated an effect.\n");
  return 0;
}

#else  // !defined(__linux__)

// The allocation failures need the GNU linker's --wrap (CMakeLists.txt).
int main(int argc, char** argv) {
  return 0;
}

#endif  // defined(__linux__)
