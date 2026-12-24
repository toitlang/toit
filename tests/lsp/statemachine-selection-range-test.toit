// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

foo x:

statemachine Door:
/*
@door-start
*/
  open -> none:
  initial state closed:
/*
  @state-start
*/
    open: become opened 499
/*
    @open-start
                        ^
                        [  ]
          [                ]
    [                      ]
  [state-start state-end]
  [door-start door-end]
*/
/*
                           @state-end
*/
  state opened x:
/*
                @door-end
*/
