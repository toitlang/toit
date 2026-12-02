// Copyright (C) 2026 Toit contributors.

// The reach of cxxv::Snapshot (oom_clean.h), the byte comparison behind the
// oom_clean and ro_kept properties of the primitive jobs, on the layouts
// that ESBMC 8.6 got wrong before (README, "The device ABI", "Findings"):
//   * a member narrower than a word at a non-zero word offset (a bool, an
//     uint8, an uint16; at LP64 also an uint32): a read through a word
//     pointer took the object's first bytes, so a write there went unseen;
//   * the members after an int64 or a double: ESBMC aligns them to 8 also
//     for i686, where Clang's sizeof and offsetof align them to 4, so
//     sizeof(T) bytes stopped short of ESBMC's object;
//   * the members of a class with virtual functions and a base: ESBMC lays
//     it out otherwise than the Itanium ABI Clang's sizeof is for.
// Every write must be seen, the snapshot of an object nobody writes must
// stay the same.

#include "prelude.h"
#include "objects.h"
#include "program.h"
#include "oom_clean.h"

namespace {

struct Narrow {
  uword first;
  bool flag;
  uint8 byte;
  uint16 half;
  uint32 quad;
  uword last;
};

struct Wide {
  uint8 tag;
  int64 count;
  double ratio;
  uint8 after;
  uword last;
};

class Base {
 public:
  virtual ~Base() {}
  virtual uword value() const { return base_; }
  uword base_ = 0;
};

class Derived : public Base {
 public:
  uword value() const override { return last_; }
  int64 stamp_ = 0;
  bool done_ = false;
  uword last_ = 0;
};

Narrow narrow;
Wide wide;
Derived derived;

}  // namespace

int main() {
  int which = nondet_int();
  cxxv::Snapshot<sizeof(Narrow)> narrow_before(&narrow);
  cxxv::Snapshot<sizeof(Wide)> wide_before(&wide);
  cxxv::Snapshot<sizeof(Derived)> derived_before(&derived);
  CXXV_ASSERT(narrow_before.same() && wide_before.same() && derived_before.same(), "an untouched object is the same");
  switch (which) {
    case 0: narrow.flag = true; break;
    case 1: narrow.byte = 1; break;
    case 2: narrow.half = 1; break;
    case 3: narrow.quad = 1; break;
    case 4: narrow.last = 1; break;
    case 5: wide.after = 1; break;
    case 6: wide.last = 1; break;
    case 7: wide.ratio = 1.0; break;
    case 8: derived.done_ = true; break;
    case 9: derived.last_ = 1; break;
    case 10: derived.stamp_ = 1; break;
    default: return 0;
  }
  bool changed = which <= 4 ? !narrow_before.same() : which <= 7 ? !wide_before.same() : !derived_before.same();
  CXXV_ASSERT(changed, "the snapshot sees a write to any member");
  CXXV_ASSERT(which <= 4 || narrow_before.same(), "the other objects stay the same");
  return 0;
}
