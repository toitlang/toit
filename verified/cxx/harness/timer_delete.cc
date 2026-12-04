// Copyright (C) 2026 Toit contributors.

#include "prelude.h"
#define private public
#include "resources/timer.cc"
#undef private
#include "event_proxy.h"
#include "oom_clean.h"
#include "card_clause.h"

using namespace toit;

extern Timer timer;
extern TimerResourceGroup group;
extern TimerResourceGroup other_group;
extern Process caller;
extern HeapObject* program_null;

static unsigned removals;
static word initial_count;
static cxxv::EventProxy* timer_proxy;

namespace toit {
// The resource lists, event-source lock and physical destruction are the
// unregister operation's contract. Observe the arguments and call order.
void ResourceGroup::unregister_resource(Resource* r) {
  CXXV_ASSERT(this == &group && r == &timer && r->resource_group() == this,
              "unregister the timer only through its owning group");
  CXXV_ASSERT(caller.timer_count_ == initial_count && timer_proxy->words[2] == reinterpret_cast<uword>(r),
              "unregister before changing the quota or closing the proxy");
  ++removals;
}
}  // namespace toit

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  cxxv::EventProxy g, t;
  g.initialize(&group);
  t.initialize(&timer);
  timer_proxy = &t;
  const cxxv::EventProxy& second = nondet_bool() ? g : t;
  bool belongs = nondet_bool();
  timer.resource_group_ = belongs ? &group : &other_group;
  initial_count = nondet_word();
  CXXV_ASSUME(initial_count >= 0);
  caller.timer_count_ = initial_count;
  // The null object: the extern word, or a heap reference, as the VM's is
  // (the image verifier's roots_ok: the null root is the null class's
  // oddball), for which the not_oom property is stated. Before, it was the
  // extern word only, which ESBMC gives as an invalid object or the address
  // of another object, never a heap reference: the family's jobs checked
  // the not_oom property vacuously (mutation coverage, 2026-12-03: the
  // group check failing with MALLOC_FAILED violated only "unregister once
  // on success only"). The choice keeps the word's inputs for the other
  // properties. CXXV_HEAP_NULL (the mutants that must reach the not_oom
  // property first): always the heap reference.
  static uword null_words[2];
#ifdef CXXV_HEAP_NULL
  program_null = HeapObject::from_address(reinterpret_cast<uword>(null_words));
#else
  if (nondet_bool()) program_null = HeapObject::from_address(reinterpret_cast<uword>(null_words));
#endif
  caller.null_ = program_null;
  Object* frame[] = {second.object, g.object};
  uword original = t.words[2];
  g.save();
  t.save();
  Object* result = primitive_delete(&caller, frame + 1);
  CXXV_NOT_OOM_OR_NULL(result, program_null, "the result is no out-of-memory error");

  int error = -1;
  if (!g.has_type(TimerResourceGroup::tag_min, TimerResourceGroup::tag_max)) error = Program::WRONG_OBJECT_TYPE_INDEX;
  else if (!g.live) error = Program::ALREADY_CLOSED_INDEX;
  else if (!second.has_type(Timer::tag_min, Timer::tag_max)) error = Program::WRONG_OBJECT_TYPE_INDEX;
  else if (!second.live) error = Program::ALREADY_CLOSED_INDEX;
  else if (!belongs) error = Program::WRONG_OBJECT_TYPE_INDEX;
  Object* expected = error < 0 ? static_cast<Object*>(program_null) :
      reinterpret_cast<Object*>((static_cast<uword>(error) << Error::ERROR_SHIFT) | Error::ERROR_TAG);
  CXXV_ASSERT(result == expected && removals == (error < 0 ? 1u : 0u), "unregister once on success only");
  CXXV_ASSERT(t.words[2] == (error < 0 ? 0 : original), "close only a successfully deleted timer");
  word expected_count = error < 0 && initial_count > 0 ? initial_count - 1 : initial_count;
  CXXV_ASSERT(caller.timer_count_ == expected_count, "release one quota slot on success without underflow");
  CXXV_ASSERT(frame[0] == second.object && frame[1] == g.object, "preserve both arguments");
  CXXV_RO_KEPT(g.ro_kept() && t.ro_kept(), "an argument that can be a program-heap object is unchanged");
  // The card clause (card_clause.h; for the generational collector): an
  // object of the heap before the call keeps its words or holds no reference
  // (a byte array); the job gives no card table, so a card byte the
  // primitive wrote would be a pointer violation (none is cleared).
  CXXV_CARD(g.refs_kept() && t.refs_kept(), "an argument whose words changed holds no reference");

  if (error < 0) {
    Object* retry = primitive_delete(&caller, frame + 1);
    CXXV_NOT_OOM_OR_NULL(retry, program_null, "the result of the repeated deletion is no out-of-memory error");
    uword closed = (static_cast<uword>(Program::ALREADY_CLOSED_INDEX) << Error::ERROR_SHIFT) | Error::ERROR_TAG;
    CXXV_ASSERT(reinterpret_cast<uword>(retry) == closed && removals == 1 && caller.timer_count_ == expected_count,
                "repeated deletion reports closure without releasing another quota slot");
    CXXV_RO_KEPT(g.ro_kept() && t.ro_kept(), "an argument that can be a program-heap object is unchanged by the retry");
  }
}
