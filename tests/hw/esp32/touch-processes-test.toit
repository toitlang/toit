// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that touch pads keep working when another process that used them ends.

No external wiring is needed.
*/

import expect show *
import gpio.touch show Touch

import .test
import .variants

TOUCH-PIN ::= Variant.CURRENT.touch-pin2
// Only opened, but not read, as some development boards have an LED on that pin.
OTHER-TOUCH-PIN ::= Variant.CURRENT.touch-pin1

main:
  run-test: test

test:
  touch := Touch TOUCH-PIN
  touch.read --raw

  2.repeat:
    spawn::
      other := Touch OTHER-TOUCH-PIN
      other.close
    sleep --ms=500
    // Still works.
    value := touch.read --raw
    print "touch value: $value"
    expect value > 0

  // It's also still possible to open new pads.
  touch2 := Touch OTHER-TOUCH-PIN
  touch2.close
  touch.close
