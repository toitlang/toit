// Copyright (C) 2026 Toit contributors.
//
// The install-time check of a program image's builtin classes (wave 12):
// the native V2Verifier::builtin_classes_error of src/verifier_v2.cc on a
// crafted image. The image is one object of the harness: a Program
// followed by CXXV_IMAGE_WORDS arbitrary words, with the class bits table
// among them (inside the image, as the layout check gives it: the proven
// `toit_spec::v2::image::x_layout`, format note 24; until then the C++
// image_layout_error, part 1 of this harness, which had no LP64 verdict)
// and arbitrary builtin class ids. ESBMC's pointer checks make every read
// a proof obligation: builtin_classes_error reads the class bits only at
// the ids it checked. Its facts for a null result are proved by VeriFast
// (../annotated/loader/builtin_classes.render). The builtin roots are
// checked by the verifier itself (`image::roots_ok`, Verus).

#include "prelude.h"
#define private public
#define protected public
#include "verifier_v2.cc"
#undef protected
#undef private

using namespace toit;

#ifndef CXXV_IMAGE_WORDS
#define CXXV_IMAGE_WORDS 8
#endif

// The image: the Program and the words after it, as one object.
struct Image {
  alignas(Program) uint8 program[sizeof(Program)];
  uword words[CXXV_IMAGE_WORDS];
};
static Image image;

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  Program* program = reinterpret_cast<Program*>(image.program);
  for (int i = 0; i < CXXV_IMAGE_WORDS; i++) {
    image.words[i] = nondet_ulong();
  }
  // The check runs after the layout check accepted the tables: the class
  // bits inside the image (the proven `image::x_layout`, format note 24).
  program->class_bits = List<uint16>(reinterpret_cast<uint16*>(image.words), nondet_word());
  CXXV_ASSUME(0 <= program->class_bits.length() &&
              program->class_bits.length() <= static_cast<word>(sizeof(image.words) / sizeof(uint16)));
  program->literals.length_ = 0;
  program->global_variables.length_ = 0;
  program->dispatch_table = List<int32>();
  program->class_check_ids = List<uint16>();
  program->interface_check_offsets = List<uint16>();
  program->bytecodes = List<uint8>();

  // The builtin class ids: arbitrary words.
  for (int i = 0; i < Program::BUILTIN_CLASS_IDS_COUNT; i++) {
    program->_builtin_class_ids[i] = reinterpret_cast<Smi*>(nondet_ulong());
  }
  V2Verifier::builtin_classes_error(program);
}
