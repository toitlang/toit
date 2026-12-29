// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// The image writer's primitives are the system process's
// (system/flash/image_writer.toit). This test runs in a trusted container
// that is not the system process: it is refused, so it can neither erase
// registry pages nor commit an image (with the system process's flag bit
// 3, content id checked). Untrusted containers do not get the module at all
// (module-image-test.toit).
main:
  expect-throw "PRIVILEGED_PRIMITIVE": image-writer-create_ 0 0
  expect-throw "PRIVILEGED_PRIMITIVE": image-writer-write_ null #[] 0 0
  expect-throw "PRIVILEGED_PRIMITIVE": image-writer-commit_ null #[]
  expect-throw "PRIVILEGED_PRIMITIVE": image-writer-close_ null

image-writer-create_ offset size:
  #primitive.image.writer-create

image-writer-write_ writer bytes from to:
  #primitive.image.writer-write

image-writer-commit_ writer metadata:
  #primitive.image.writer-commit

image-writer-close_ writer:
  #primitive.image.writer-close
