// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .imported show my-function

main:
  my-function
  /* ^
  ```toit
  my-function -> none
  ```

  Doc for my-function.
  */
