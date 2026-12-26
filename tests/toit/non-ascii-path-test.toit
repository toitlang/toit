// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file

import .utils

/**
Tests that all commands can use files whose path has non-ASCII characters.
*/
main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    ["größe", "日本", "€ 😀"].do: | name/string |
      dir := "$tmp-dir/$name"
      directory.mkdir dir
      src-path := "$dir/$(name).toit"
      file.write-contents --path=src-path """
        import .other
        main: print message
        """
      file.write-contents --path="$dir/other.toit" """
        message ::= "hello world"
        """

      expect-equals "hello world\n" (toit-exe.backticks ["run", src-path])
      expect-equals 0 (toit-exe.run ["analyze", src-path])

      snapshot := "$dir/$(name).snapshot"
      toit-exe.backticks ["compile", "--snapshot", "-o", snapshot, src-path]
      expect-equals "hello world\n" (toit-exe.backticks ["run", snapshot])

      executable := "$dir/$(name).exe"
      toit-exe.backticks ["compile", "-o", executable, src-path]
      expect (file.is-file executable)
