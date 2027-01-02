// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Test: renaming a class that appears in type annotations should find
// all usages including type annotations and return types.

class Foo:
/*
      @ def
      ^
  [def, param-type, return-type, block-param-type, lambda-param-type, instantiation]
*/

compute param/Foo -> Foo:
/*            @ param-type */
/*                   @ return-type */
  return param

run value [block]:
  block.call value

blocks:
  run null: | param/Foo |
/*                  @ block-param-type */
    param
  return :: | param/Foo? |
/*                  @ lambda-param-type */
    param

main:
  compute Foo
/*        @ instantiation */
