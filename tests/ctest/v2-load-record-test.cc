// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The load record (format note 24, "The load record"; red-team round 4,
// line A): the verified core loads a format-2 program once, when its
// process group is created (V2MethodTable::prepare_load, toit_v2_prepare),
// into a record the C++ hands back at every process entry
// (toit_v2_context::load_record). The core runs the record's program only
// if the record holds one and was loaded from the entry's program, verdict,
// unchecked mode and policy tables (loader::recall, the key): otherwise the
// process is terminated before it runs an instruction.
//
// The test prepares the record of the fixture's table, verified for the
// untrusted policy, and checks that the record holds a program for the key
// the entry passes; then that toit_v2_run refuses (terminates without
// running: it never touches the process, which is null here) every entry
// whose context or record does not match: no record, an unprepared record,
// a cleared or tampered "stored" word, a tampered key word in the record,
// each key field of the context changed (another image, another size, the
// trusted verdict or none for an accepted table, the unchecked mode,
// another policy), and the record of another group's table (another image
// of the same program). The record's program itself is not checked again:
// it is C++ memory that only prepare_load writes (TRUSTED, as the verdict
// mark V2MethodTable::verified_ next to it; verified/core/TRUSTED.md,
// "Loader").

#include <stdio.h>
#include <string.h>

#include "../../src/top.h"

#include "../../src/compiler/compiler.h"
#include "../../src/flags.h"
#include "../../src/flash_registry.h"
#include "../../src/heap.h"
#include "../../src/interpreter.h"
#include "../../src/interpreter_v2.h"
#include "../../src/os.h"
#include "../../src/primitive_policy.h"
#include "../../src/program.h"
#include "../../src/snapshot.h"
#include "../../src/verifier_v2.h"
#include "../../src/vm.h"

#ifdef TOIT_VERIFIED_CORE

namespace toit {

static int failures = 0;

#define EXPECT(condition) do { \
  if (!(condition)) { printf("FAIL (line %d): %s\n", __LINE__, #condition); failures++; } \
} while (false)

// loader::LoadRecord (verified/core/src/loader.rs, repr(C)): the "stored"
// word, then the key (loader::LoadKey, nine words in this order), then the
// program.
static const uword LOAD_STORED = 0x4c4f4144;
enum { STORED = 0, KEY_PROGRAM, KEY_SIZE, KEY_ACCEPTED, KEY_UNCHECKED, KEY_ARITIES, KEY_ARITIES_LENGTH,
       KEY_COUNTS, KEY_STARTS, KEY_MODULES, KEY_END };

// The context Interpreter::run_v2 fills for a process of the group (the key
// fields; nothing else is read before the record is checked).
static void fill(toit_v2_context* c, Program* program, const PrimitivePolicy* policy, const uword* record) {
  memset(c, 0, sizeof(*c));
  c->program.program = reinterpret_cast<const uint8*>(program);
  c->program.program_size = program->size_no_assets();
  c->accepted = TOIT_V2_ACCEPTED;
  c->policy_arities = policy->verifier_arities();
  c->policy_arities_length = PrimitivePolicy::verifier_arities_length();
  c->policy_counts = PrimitivePolicy::verifier_counts();
  c->policy_starts = PrimitivePolicy::verifier_starts();
  c->policy_modules = PrimitivePolicy::verifier_module_count();
  c->unchecked = 0;
  c->load_record = record;
}

// The entry is refused: terminated with value 1, before anything ran.
static bool refused(toit_v2_context* c) {
  c->result_state = Interpreter::Result::YIELDED;
  c->result_value = 0;
  uword state = toit_v2_run(c);
  return state == Interpreter::Result::TERMINATED && c->result_state == Interpreter::Result::TERMINATED &&
      c->result_value == 1;
}

static void test_record(Program* program, Program* other) {
  const PrimitivePolicy* untrusted = PrimitivePolicy::launchable(PrimitivePolicy::UNTRUSTED);
  const PrimitivePolicy* trusted = PrimitivePolicy::trusted();
  if (untrusted == null) FATAL("no untrusted policy");
  V2MethodTable* table = V2MethodTable::compute(program);
  V2MethodTable* other_table = V2MethodTable::compute(other);
  if (table == null || other_table == null) FATAL("no method table");
  EXPECT(V2Verifier::verify(program, table, false));
  EXPECT(V2Verifier::verify(other, other_table, false));
  EXPECT(table->runs_verified(true));

  toit_v2_context c;
  // No record yet.
  EXPECT(table->load_record() == null);
  fill(&c, program, untrusted, null);
  EXPECT(refused(&c));
  uword unprepared[TOIT_V2_LOAD_RECORD_WORDS] = {};
  fill(&c, program, untrusted, unprepared);
  EXPECT(refused(&c));

  // The record holds the program, loaded from the key the entry passes.
  EXPECT(table->prepare_load(program, untrusted));
  EXPECT(other_table->prepare_load(other, untrusted));
  const uword* record = table->load_record();
  if (record == null) FATAL("no load record");
  EXPECT(record[STORED] == LOAD_STORED);
  fill(&c, program, untrusted, record);
  EXPECT(record[KEY_PROGRAM] == reinterpret_cast<uword>(program));
  EXPECT(record[KEY_SIZE] == c.program.program_size);
  EXPECT(record[KEY_ACCEPTED] == TOIT_V2_ACCEPTED);
  EXPECT(record[KEY_UNCHECKED] == 0);
  EXPECT(record[KEY_ARITIES] == reinterpret_cast<uword>(c.policy_arities));
  EXPECT(record[KEY_ARITIES_LENGTH] == c.policy_arities_length);
  EXPECT(record[KEY_COUNTS] == reinterpret_cast<uword>(c.policy_counts));
  EXPECT(record[KEY_STARTS] == reinterpret_cast<uword>(c.policy_starts));
  EXPECT(record[KEY_MODULES] == c.policy_modules);

  // A copy of the record to tamper with (the record itself is const).
  uword copy[TOIT_V2_LOAD_RECORD_WORDS];
  auto reset = [&]() { memcpy(copy, record, sizeof(copy)); };

  // The "stored" word cleared or changed.
  reset(); copy[STORED] = 0;
  fill(&c, program, untrusted, copy);
  EXPECT(refused(&c));
  reset(); copy[STORED] ^= 1;
  fill(&c, program, untrusted, copy);
  EXPECT(refused(&c));
  // Every key word of the record changed.
  for (int k = KEY_PROGRAM; k < KEY_END; k++) {
    reset(); copy[k] ^= 4;
    fill(&c, program, untrusted, copy);
    EXPECT(refused(&c));
  }
  // The record's verdict claimed trusted (or none) for the entry's accepted one.
  reset(); copy[KEY_ACCEPTED] = TOIT_V2_TRUSTED;
  fill(&c, program, untrusted, copy);
  EXPECT(refused(&c));

  // Each key field of the context changed (the record as prepared).
  fill(&c, program, untrusted, record);
  c.program.program = reinterpret_cast<const uint8*>(other);
  EXPECT(refused(&c));
  fill(&c, program, untrusted, record);
  c.program.program_size -= sizeof(uword);
  EXPECT(refused(&c));
  fill(&c, program, untrusted, record);
  c.accepted = TOIT_V2_TRUSTED;
  EXPECT(refused(&c));
  fill(&c, program, untrusted, record);
  c.accepted = 0;
  EXPECT(refused(&c));
  fill(&c, program, untrusted, record);
  c.unchecked = 1;
  EXPECT(refused(&c));
  fill(&c, program, trusted, record);
  if (trusted->verifier_arities() != untrusted->verifier_arities()) EXPECT(refused(&c));
  fill(&c, program, untrusted, record);
  c.policy_arities_length--;
  EXPECT(refused(&c));
  fill(&c, program, untrusted, record);
  c.policy_modules--;
  EXPECT(refused(&c));
  fill(&c, program, untrusted, record);
  c.policy_counts++;
  EXPECT(refused(&c));
  fill(&c, program, untrusted, record);
  c.policy_starts++;
  EXPECT(refused(&c));

  // The record of another group's table (another image of the program).
  fill(&c, program, untrusted, other_table->load_record());
  EXPECT(refused(&c));
  fill(&c, other, untrusted, other_table->load_record());
  EXPECT(other_table->load_record()[STORED] == LOAD_STORED);

  delete table;
  delete other_table;
}

}  // namespace toit

int main(int argc, char** argv) {
  using namespace toit;
  if (argc != 2) FATAL("expected fixture source");
  FlashRegistry::set_up();
  OS::set_up();
  ObjectMemory::set_up();
  // As `toit compile --untrusted`.
  Flags::untrusted = true;
  Flags::v2_unchecked = false;
  auto bundle = SnapshotBundle::invalid();
  {
    compiler::Compiler compiler;
    bundle = compiler.compile(argv[1], null, null, {
      .dep_file = null,
      .dep_format = compiler::Compiler::DepFormat::none,
      .project_root = null,
      .force = false,
      .werror = true,
      .show_package_warnings = false,
      .print_diagnostics_on_stdout = false,
      .optimization_level = 1,  // As toit compile's default.
      .verbosity = 0,
    });
  }
  if (!bundle.is_valid()) FATAL("fixture compilation failed");
  {
    VM vm;
    auto image = bundle.snapshot().read_image(null);
    auto second = bundle.snapshot().read_image(null);
    test_record(image.program(), second.program());
    image.release();
    second.release();
  }
  free(bundle.buffer());
  ObjectMemory::tear_down();
  OS::tear_down();
  FlashRegistry::tear_down();
  if (failures != 0) {
    printf("%d failures\n", failures);
    return 1;
  }
  printf("A load record runs only for the entry it was loaded for.\n");
  return 0;
}

#else  // TOIT_VERIFIED_CORE

int main(int argc, char** argv) {
  printf("No verified core: no load record.\n");
  return 0;
}

#endif  // TOIT_VERIFIED_CORE
