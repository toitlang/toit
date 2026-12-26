// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import ...tools.toitdoc.lsp-exports as lsp
import ...tools.toitdoc.src.exports

MAIN ::= "file:///main.toit"
LIB ::= "file:///lib.toit"

main:
  test-unresolved-import

test-unresolved-import:
  create := : | uri/string exported-modules/List exports/List |
    lsp.Module
        --uri=uri
        --external-hash=#[]
        --dependencies=exported-modules
        --exports=exports
        --exported-modules=exported-modules
        --classes=[]
        --functions=[]
        --globals=[]
        --toitdoc=null

  // The library has an unresolved import and an 'export *'.
  // The compiler uses an empty path for the unresolved module.
  summaries := {
    MAIN: create.call MAIN ["file://", LIB] [],
    LIB: create.call LIB [] [lsp.Export "foo" lsp.Export.AMBIGUOUS []],
  }
  exports := compute-module-exports --uri=MAIN --summaries=summaries
  expect exports.classes.is-empty
  expect exports.functions.is-empty
  expect exports.globals.is-empty
