// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.file

import .utils

main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    old-path := "$tmp-dir/foo_bar.toit"
    new-path := "$tmp-dir/foo-bar.toit"

    file.write-contents --path=old-path "old"
    expect-equals 0 (toit-exe.run ["tool", "kebabify", "files", old-path])
    expect-not (file.is-file old-path)
    expect-equals "old" (file.read-contents new-path).to-string

    // An existing file must not be replaced.
    file.write-contents --path=old-path "other"
    result := toit-exe.fork ["tool", "kebabify", "files", old-path]
    expect-equals 1 result.exit-code
    expect ((result.stdout + result.stderr).contains "already exists")
    expect-equals "other" (file.read-contents old-path).to-string
    expect-equals "old" (file.read-contents new-path).to-string
