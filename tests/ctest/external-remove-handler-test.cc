// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Removes external message handlers at unusual times: before the boot process
// starts, in `on_created`, and after the VM has deleted all processes.

#include <unistd.h>

#include "../../include/toit/toit.h"
#include "../../src/top.h"
#include "../../src/scheduler.h"
#include "../../src/flash_registry.h"
#include "../../src/compiler/compiler.h"
#include "../../src/flags.h"
#include "../../src/messaging.h"
#include "../../src/snapshot.h"
#include "../../src/os.h"
#include "../../src/vm.h"
#include "../../src/third_party/dartino/gc_metadata.h"

namespace toit {

struct Handler {
  toit_msg_context_t* context;
  volatile bool is_removed;
};

static Handler early;    // Removed by another handler before the VM runs.
static Handler self;     // Removed in its own 'on_created'.
static Handler late;     // Removed after the VM has deleted all processes.

static void remove(Handler* handler) {
  if (toit_msg_remove_handler(handler->context) != TOIT_OK) FATAL("couldn't remove handler");
}

static toit_err_t on_created(void* user_data, toit_msg_context_t* context) {
  static_cast<Handler*>(user_data)->context = context;
  return TOIT_OK;
}

static toit_err_t on_created_self(void* user_data, toit_msg_context_t* context) {
  on_created(user_data, context);
  remove(&early);
  remove(&self);
  if (toit_msg_remove_handler(context) != TOIT_ERR_NOT_FOUND) FATAL("removed twice");
  // Give the process time to end.
  while (!early.is_removed) usleep(1000);
  usleep(10000);
  if (self.is_removed) FATAL("removed while a callback runs");
  return TOIT_OK;
}

static toit_err_t on_removed(void* user_data) {
  Handler* handler = static_cast<Handler*>(user_data);
  if (handler->is_removed) FATAL("removed twice");
  // The callback may use the API.
  if (toit_msg_remove_handler(handler->context) != TOIT_ERR_NOT_FOUND) FATAL("still registered");
  handler->is_removed = true;
  return TOIT_OK;
}

static SnapshotBundle compile(const char* input_path) {
  Flags::no_fork = true;
  compiler::Compiler compiler;  // Make sure we destroy the compiler before we attempt to run anything.
  return compiler.compile(input_path,
                          null,
                          null, {
                            .dep_file = null,
                            .dep_format = compiler::Compiler::DepFormat::none,
                            .project_root = null,
                            .force = false,
                            .werror = true,
                          });
}

static void add_handler(const char* id, Handler* handler, toit_msg_on_created_cb_t created) {
  toit_msg_cbs_t cbs = TOIT_MSG_EMPTY_CBS();
  cbs.on_created = created;
  cbs.on_removed = on_removed;
  if (toit_msg_add_handler(id, handler, cbs) != TOIT_OK) FATAL("couldn't add handler");
}

static void run_program(Snapshot snapshot) {
  VM vm;
  vm.load_platform_event_sources();
  // The handlers are created in the opposite order.
  add_handler("late", &late, on_created);
  add_handler("self", &self, on_created_self);
  add_handler("early", &early, on_created);
  create_and_start_external_message_handlers(&vm);

  auto image = snapshot.read_image(null);
  int group_id = vm.scheduler()->next_group_id();
  Scheduler::ExitState exit = vm.scheduler()->run_boot_program(image.program(), NULL, group_id);
  image.release();

  // The program ends with this exit code.
  if (exit.reason != Scheduler::EXIT_ERROR || exit.value != 17) {
    FATAL("the program didn't run: %d, %d", exit.reason, static_cast<int>(exit.value));
  }
  if (!self.is_removed) FATAL("handler wasn't removed");

  // The process of this handler doesn't exist anymore.
  if (late.is_removed) FATAL("handler was removed");
  uint8_t data[] = { 1 };
  if (toit_msg_notify(late.context, 0, data, 1, false) != TOIT_ERR_NO_SUCH_RECEIVER) FATAL("message was sent");
  remove(&late);
  if (!late.is_removed) FATAL("handler wasn't removed");
  if (toit_msg_remove_handler(late.context) != TOIT_ERR_NOT_FOUND) FATAL("removed twice");
  if (toit_msg_remove_handler(NULL) != TOIT_ERR_NOT_FOUND) FATAL("removed null");
}

int main(int argc, char **argv) {
  Flags::process_args(&argc, argv);
  if (argc != 2) FATAL("wrong number of arguments");

  FlashRegistry::set_up();
  OS::set_up();
  ObjectMemory::set_up();

  auto compiled = compile(argv[1]);
  run_program(compiled.snapshot());
  free(compiled.buffer());

  GcMetadata::tear_down();
  OS::tear_down();
  FlashRegistry::tear_down();
  return 0;
}

} // namespace toit

int main(int argc, char** argv) {
  return toit::main(argc, argv);
}
