// Copyright (C) 2026 Toit contributors.

// The message kind the model's msg_words_good names (ffi/interpreter_v2.render,
// the contracts of v2_encode_exception_trace and toit_v2_allocate_exception):
// only the trusted encoder's body uses it in C++, so the rendering's own
// constant checks do not see it.

#include "interpreter_v2.h"

constexpr uword native_message_primitive = TOIT_V2_MESSAGE_PRIMITIVE;

#include "../model/constants.h"

static_assert(TOIT_V2_MESSAGE_PRIMITIVE == native_message_primitive, "TOIT_V2_MESSAGE_PRIMITIVE");
