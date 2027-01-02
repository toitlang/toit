// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import system.storage

main args:
  bucket := storage.Bucket.open --flash "toitlang.org/power-loss"
  if args[0] == "set": bucket["key"] = args[1]
  else if args[0] == "remove": bucket.remove "key"
  print "value=$(bucket.get "key")"
