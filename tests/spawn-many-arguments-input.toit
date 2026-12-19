// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The program of spawn-many-arguments-test-compiler.toit: prints the sizes
// of its arguments.

main args:
  print "SIZES $(args.map: it.size)"
