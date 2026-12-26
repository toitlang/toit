// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.
#pragma once

namespace toit {
namespace compiler {

/// What a method is in a `statemachine`.
enum class StateMachineKind {
  NONE,
  EVENT,             // A method of the machine.
  EVENT_DISPATCH,    // As EVENT, but only calls the implementation of the active state.
  EVENT_DEFAULT,     // The machine's own implementation of an event that states override.
  EVENT_OVERRIDE,    // A state's implementation of an event.
  STATE_LOCAL,       // A method that only exists in a state.
  STATE_DISPATCHED,  // As STATE_LOCAL, but inner states have their own implementation.
  HOOK,              // `enter` and `leave`.
  HOOK_RUN,          // `run`.
  GENERATED,         // Not written by the user.
};

} // namespace toit::compiler
} // namespace toit
