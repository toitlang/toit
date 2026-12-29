// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

main:
  // The reservation is part of the method, so it must be known at compile time.
  count := 5
  __reserve-stack__ count
  __reserve-stack__ -1
  __reserve-stack__ 100_000
  __reserve-stack__ "5"
  __reserve-stack__
