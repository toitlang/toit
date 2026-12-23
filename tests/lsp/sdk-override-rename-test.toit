// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Name:
  value := ""

  // The method of the SDK can't be renamed.
  stringify -> string:
/*
  ^
  []
*/
    return value

  // This method has nothing to do with the SDK.
  stringify --upper -> string:
/*
  @ upper-def
  ^
  [upper-def, upper-call]
*/
    return value.to-ascii-upper

main:
  name := Name
  print name.stringify
  name.stringify --upper
/*
       @ upper-call
*/
