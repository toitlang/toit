// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .cross-file-named-arg-rename-test-dep

// The cursor is on the named argument of a call to a function that is
// declared in a different file.
main:
  foo --named-arg=42
/*
        @ call
        ^
  [def, body, call]
*/
