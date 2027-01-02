// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *
import host.directory
import host.file

main args:
  run-client-test args: test it

/**
The semantic tokens of 'semantic-tokens-full.toit'.

Each line is of the form "line:column text type modifiers".
*/
EXPECTED ::= """
  6:8 semantic-tokens2 namespace
  6:28 pre namespace definition
  7:7 core namespace
  7:17 List class abstract,defaultLibrary
  8:7 core namespace
  8:15 kernel namespace definition
  9:7 math namespace
  9:17 PI variable readonly
  9:20 sqrt function
  10:7 math namespace
  10:15 m namespace definition
  12:7 PI variable readonly
  14:0 GLOBAL variable definition,readonly
  15:0 global-var variable definition
  15:11 int class abstract,defaultLibrary
  17:0 toplevel-fun function definition
  17:13 x parameter definition
  17:15 int class abstract,defaultLibrary
  17:20 block parameter definition
  17:29 named parameter definition
  17:35 pre namespace
  17:39 SomeClass class
  17:58 int class abstract,defaultLibrary
  18:2 local variable definition
  18:11 x parameter
  18:15 GLOBAL variable readonly
  19:2 final variable definition,readonly
  19:12 local variable
  20:2 global-var variable
  20:15 final variable readonly
  21:2 global-var variable
  22:2 block parameter
  22:13 local variable
  23:2 list variable definition
  23:7 List class abstract,defaultLibrary
  24:2 list variable
  24:7 add method
  24:11 final variable readonly
  25:2 size variable definition
  25:10 list variable
  25:15 size property
  26:2 other variable definition
  26:11 pre namespace
  26:15 SomeClass class
  27:5 other variable
  27:14 pre namespace
  27:18 SomeClass class
  28:2 casted variable definition
  28:12 other variable
  29:9 toplevel-fun function
  29:26 named parameter
  29:38 it parameter
  31:6 Base class definition
  32:2 field property definition
  32:8 int class abstract,defaultLibrary
  33:2 final-field property definition,readonly
  33:14 string class abstract,defaultLibrary
  34:9 STATIC-CONST variable definition,readonly,static
  38:14 named method definition,static
  38:21 field property
  40:14 factory method definition,static
  40:22 value parameter definition
  40:28 int class abstract,defaultLibrary
  41:11 Base class
  41:16 named method static
  41:22 value parameter
  43:2 method method definition
  43:9 arg parameter definition
  43:13 int class abstract,defaultLibrary
  43:20 int class abstract,defaultLibrary
  44:4 field property
  44:12 arg parameter
  45:4 field property
  46:9 field property
  47:4 helper method
  48:4 helper-with-arg method
  48:20 final-field property readonly
  49:11 field property
  49:19 STATIC-CONST variable readonly,static
  49:35 static-fun method static
  49:46 arg parameter
  51:2 helper method definition
  52:2 helper-with-arg method definition
  52:18 x parameter definition
  52:28 x parameter
  53:2 setter method definition
  53:10 value parameter definition
  53:16 int class abstract,defaultLibrary
  53:21 field property
  53:29 value parameter
  55:9 static-fun method definition,static
  55:20 x parameter definition
  55:22 int class abstract,defaultLibrary
  55:29 int class abstract,defaultLibrary
  55:41 x parameter
  57:15 Sub class definition,abstract
  57:27 Base class
  57:43 Inter interface abstract
  58:11 abstract-method method definition,abstract
  59:2 inter-method method definition
  59:23 helper method
  61:10 Inter interface definition,abstract
  62:2 inter-method method definition
  64:0 main function definition
  65:2 base variable definition
  65:10 Base class
  66:2 base2 variable definition
  66:11 Base class
  66:16 named method static
  67:2 base variable
  67:7 method method
  68:2 base variable
  68:7 setter property
  69:2 base variable
  69:7 field property
  70:2 Base class
  70:7 static-fun method static
  71:2 Base class
  71:7 STATIC-CONST variable readonly,static
  72:2 lambda variable definition
  72:17 param parameter definition
  72:25 param parameter
  73:9 do method
  73:15 element parameter definition
  73:23 int class abstract,defaultLibrary
  74:4 print function
  74:10 element parameter
  75:2 print function
  75:23 base variable
  75:28 field property
  75:40 base variable
  75:45 method method
  77:22 base variable
  78:2 Base class
  81:2 base variable
  81:7 unresolved-member method
  83:2 GLOBAL variable definition
  84:2 print function
  84:8 GLOBAL variable
  86:6 Mix class definition
  87:2 mix-field property definition
  88:2 mix-method method definition
  90:10 Inter2 interface definition,abstract
  91:2 inter2-method method definition
  93:15 WithMixin class definition,abstract
  93:33 Base class
  93:43 Mix class
  93:58 Inter2 interface abstract
  94:2 own-final property definition,readonly
  96:15 own-final property readonly
  98:13 other parameter definition
  102:2 use-members method definition
  103:4 mix-method method
  104:9 mix-method method
  105:4 mix-field property
  106:9 inter2-method method
  107:11 own-final property readonly
  107:28 final-field property readonly
  107:40 size property
  110:2 shadowing method definition
  110:12 print parameter definition
  110:26 print parameter
  113:2 print method definition
  113:8 x parameter definition
  113:18 x parameter
  114:9 in-static method definition,static
  116:0 more function definition
  116:5 with-mixin parameter definition
  116:16 WithMixin class abstract
  117:2 with-mixin parameter
  117:15 with-mixin parameter
  119:2 PI variable readonly
  119:8 sqrt function
  119:20 m namespace
  119:22 PI variable readonly
  119:28 m namespace
  119:30 sqrt function
  120:2 kernel namespace
  120:9 int class abstract,defaultLibrary
  120:13 parse method static
  121:2 kernel namespace
  121:9 int class abstract,defaultLibrary
  121:13 MAX variable readonly,static
  123:2 non-ascii variable definition
  123:21 size property
  123:28 global-var variable
  123:45 size property
  125:6 do method
  127:4 print function
  127:10 non-ascii variable
  128:13 is-exception variable definition
  128:26 exception variable definition
  129:4 print function
  129:10 is-exception variable
  130:4 print function
  130:10 exception variable
"""

/**
Returns the slice $from..$to of the given $line, where the offsets are
  in UTF-16 code units.

The LSP protocol uses UTF-16 code units for its columns.
*/
utf-16-slice line/string from/int to/int -> string:
  byte-from/int? := null
  byte-to/int? := null
  utf-16-offset := 0
  line.size.repeat: | byte-offset/int |
    rune := line[byte-offset]
    // Bytes in the middle of a UTF-8 sequence yield null.
    if rune:
      if utf-16-offset == from: byte-from = byte-offset
      if utf-16-offset == to: byte-to = byte-offset
      utf-16-offset += rune >= 0x10000 ? 2 : 1
  if utf-16-offset == from: byte-from = line.size
  if utf-16-offset == to: byte-to = line.size
  // Fails if the offsets are out of range, or in the middle of a character.
  return line[byte-from..byte-to]

test client/LspClient:
  test-file := "$(directory.cwd)/semantic-tokens-full.toit"
  content := (file.read-contents test-file).to-string
  lines := content.split "\n"
  client.send-did-open --path=test-file --text=content

  legend := client.initialize-result["capabilities"]["semanticTokensProvider"]["legend"]
  token-types := legend["tokenTypes"]
  token-modifiers := legend["tokenModifiers"]

  data := (client.send-semantic-tokens-request --path=test-file)["data"]
  actual := []
  line := 0
  column := 0
  last-length := 0
  for i := 0; i < data.size; i += 5:
    if data[i] != 0: column = 0
    line += data[i]
    column += data[i + 1]
    length := data[i + 2]
    expect length > 0
    // Tokens are sorted and must not overlap. A change of line resets the
    // column, so that tokens can't span multiple lines either.
    if i != 0: expect (data[i] > 0 or data[i + 1] >= last-length)
    last-length = length
    text := utf-16-slice lines[line] column (column + length)
    modifiers := []
    token-modifiers.size.repeat:
      if (data[i + 4] >> it) & 1 == 1: modifiers.add token-modifiers[it]
    actual.add "$line:$column $text $token-types[data[i + 3]] $(modifiers.join ",")".trim

  expected := (EXPECTED.trim.split "\n").map: it.trim
  if expected != actual:
    // Make it easy to update the expectations.
    print "Actual tokens:"
    actual.do: print it
  expected.size.repeat:
    if it < actual.size: expect-equals expected[it] actual[it]
  expect-equals expected.size actual.size
