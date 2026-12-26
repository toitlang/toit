// Copyright (C) 2023 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import encoding.yaml
import fixed_point show FixedPoint
import io
import math

main:
  test-stringify
  test-converter
  test-encode
  test-json-parse
  test-decode
  test-repeated-strings
  test-number-terminators
  test-block-parse
  test-from-spec
  test-stream
  test-value-converter
  test-reserved
  test-indented-block
  test-implicit-key
  test-escapes
  test-bad-escapes
  test-null-keys
  test-keys-without-hash-code
  test-properties-of-keys
  test-properties-of-empty-nodes
  test-multi-line-explicit-keys
  test-not-a-number
  test-block-scalars-are-strings
  test-flow-scalar-with-leading-colon
  test-key-with-leading-question-mark

test-stringify:
  expect-equals "testing" (yaml.stringify "testing")
  expect-equals "€" (yaml.stringify "€")
  expect-equals "🙈" (yaml.stringify "🙈")
  expect-equals "\"\\\"\\\"\\\"\\\"\"" (yaml.stringify "\"\"\"\"")
  expect-equals "\\\"" (yaml.stringify "\\\"")
  expect-equals "\"\\u0000\"" (yaml.stringify "\x00")
  expect-equals "\"\\u0001\"" (yaml.stringify "\x01")

  expect-equals "\"a: \"" (yaml.stringify "a: ")
  expect-equals "\": a\"" (yaml.stringify ": a")
  expect-equals "a- " (yaml.stringify "a- ")
  expect-equals "\"- a\"" (yaml.stringify "- a")
  expect-equals "a& " (yaml.stringify "a& ")
  expect-equals "\"& a\"" (yaml.stringify "& a")
  expect-equals "\"a: \"" (yaml.stringify "a: ")
  expect-equals "\" [a\"" (yaml.stringify " [a")
  expect-equals "\"[a\"" (yaml.stringify "[a")
  expect-equals "\" {a\"" (yaml.stringify " {a")
  expect-equals "\"{a\"" (yaml.stringify "{a")
  expect-equals "a#" (yaml.stringify "a#")
  expect-equals "\"#\"" (yaml.stringify "#")

  expect-equals "5" (yaml.stringify 5)
  expect-equals "5.00" (yaml.stringify 5.0)
  expect-equals "0" (yaml.stringify 0)
  expect-equals "0.00" (yaml.stringify 0.0)
  expect-equals "-0.00" (yaml.stringify -0.00001)

  expect-equals "true" (yaml.stringify true)
  expect-equals "false" (yaml.stringify false)
  expect-equals "" (yaml.stringify null)

  expect-equals "{}" (yaml.stringify {:})
  expect-equals """a: b\n""" (yaml.stringify {"a":"b"})
  expect-equals """a: b\nc: d\n""" (yaml.stringify {"a":"b","c":"d"})

  expect-equals "[]" (yaml.stringify [])
  expect-equals "- \n" (yaml.stringify [null])
  expect-equals "- \n- \n" (yaml.stringify [null, null])
  expect-equals "a:\n" (yaml.stringify {"a":  null})
  expect-equals "a:\nb:\n" (yaml.stringify {"a":  null, "b": null})
  expect-equals """- a\n""" (yaml.stringify ["a"])
  expect-equals """- a\n- b\n""" (yaml.stringify ["a","b"])
  expect-equals "- -O0\n" (yaml.stringify ["-O0"])

  expect-equals "\"\\\\ \\b \\f \\n \\r \\t\"" (yaml.stringify "\\ \b \f \n \r \t")

  expect-equals
    "hej" * 1024
    yaml.stringify "hej" * 1024

  HUGE := 14000
  very-large-string := "\x1b" * HUGE
  expect-equals HUGE very-large-string.size
  escaped := yaml.stringify very-large-string
  expect-equals (HUGE * 6 + 2) escaped.size
  expect
    escaped.starts-with "\"\\u001b\\u001b"
  expect
    escaped.ends-with     "\\u001b\\u001b\""

  expect-equals
      """
      - u: 2
        v: 3
      """
      yaml.stringify [{"u": 2, "v": 3}]

  expect-equals
      """
      d:
        - outer: 2
          v: 3
      """
      yaml.stringify {"d": [{"outer": 2, "v": 3}]}

  expect-equals "\">=1.2\"" (yaml.stringify ">=1.2")

test-converter -> none:
  fixed-converter := : | obj encoder |
    if obj is FixedPoint:
      encoder.put-unquoted obj.stringify
      // Return null to indicate we have encoded the object we were passed and
      // nothing more needs to be done (in this case we didn't need this since
      // put_unquoted is none-typed and so implicitly returns null).
      null
    else:
      throw "INVALID_YAML_OBJECT"

  expect-equals "3.14" (yaml.stringify (FixedPoint math.PI --decimals=2) fixed-converter)
  expect-equals "3.142" (yaml.stringify (FixedPoint math.PI --decimals=3) fixed-converter)
  expect-equals "3.1416" (yaml.stringify (FixedPoint math.PI --decimals=4) fixed-converter)
  expect-equals "3.14159" (yaml.stringify (FixedPoint math.PI --decimals=5) fixed-converter)

  pi := FixedPoint math.PI
  e := FixedPoint math.E

  expect-equals "- 3.14\n- 2.72\n" (yaml.stringify [pi, e] fixed-converter)

  time-converter := : | obj encoder |
    if obj is Time:
      encoder.encode obj.stringify
      // Return null to indicate we have encoded the object we were passed and
      // nothing more needs to be done.
      null
    else:
      throw "INVALID_YAML_OBJECT"

  stringify-converter := : | obj |
    obj.stringify  // Returns a string from the block, which is then encoded.

  erik := Time.parse "1969-05-27T14:00:00Z"
  moon := Time.parse "1969-07-20T20:17:00Z"

  expect-equals "- $erik\n- $moon\n" (yaml.stringify [erik, moon] time-converter)
  expect-equals "- $erik\n- $moon\n" (yaml.stringify [erik, moon] stringify-converter)

  fb1 := FooBar 1 2
  fb2 := FooBar "Tweedledum" "Tweedledee"

  to-json-converter := : | obj | obj.to-json  // Returns a short-lived object which is serialized.

  expect-equals
      """
      - foo: 1
        bar: 2
      - foo: Tweedledum
        bar: Tweedledee
      """
      (yaml.stringify [fb1, fb2] to-json-converter)

  // Nested custom conversions.
  fb3 := FooBar fb1 fb2
  fb3_expected :=
      """
      foo:
        foo: 1
        bar: 2
      bar:
        foo: Tweedledum
        bar: Tweedledee
      """

  expect-equals
      fb3_expected
      (yaml.stringify fb3 to-json-converter)

  // Using a lambda instead of a block.
  to-json-lambda := :: | obj | obj.to-json  // Returns a short-lived object which is serialized.
  expect-equals
      """
      foo:
        foo: 1
        bar: 2
      bar:
        foo: Tweedledum
        bar: Tweedledee
      """
      (yaml.stringify fb3 to-json-lambda)

  byte-array-converter := : | obj encoder |
    encoder.put-list obj.size
      : | index | obj[index]    // Generator block returns integers.
      : unreachable             // Converter block will never be called since all elements are integers.

  expect-equals
      """
      - 1
      - 2
      - 42
      - 103
      """
      yaml.stringify #[1, 2, 42, 103] byte-array-converter

class FooBar:
  foo := ?
  bar := ?

  constructor .foo .bar:

  to-json -> Map:
    return { "foo": foo, "bar": bar }

test-json-parse:
  expect-equals "testing" (yaml.parse "testing")


  expect-equals "testing" (yaml.parse "\"testing\"")
  expect-equals " testing " (yaml.parse "\" testing \"")
  expect-equals "€" (yaml.parse "\"€\"")
  expect-equals "🙈" (yaml.parse "\"🙈\"")  // We allow YAML that doesn't use surrogates.
  expect-equals "🙈" (yaml.parse "\"\\ud83d\\ude48\"")  // YAML can also use escaped surrogates.
  expect-equals "x🙈y" (yaml.parse "\"x\\ud83d\\ude48y\"")  // YAML can also use escaped surrogates.
  expect-equals "x€y" (yaml.parse "\"x\\u20aCy\"")
  expect-equals "\"\"\"\"" (yaml.parse "\"\\\"\\\"\\\"\\\"\"")
  expect-equals "\\\"" (yaml.parse "\"\\\\\\\"\"")

  expect-equals "testing" (yaml.parse "\n\t \"testing\"")

  expect-equals true (yaml.parse "true")
  expect-equals false (yaml.parse "false")
  expect-equals null (yaml.parse "null")

  expect-equals "" (yaml.parse "|")
  expect-equals [""] (yaml.parse "- |\n ")

  expect-equals "\\ \b \f \n \r \t" (yaml.parse "\"\\\\ \\b \\f \\n \\r \\t\"")

  expect-equals [null, null] (yaml.parse "-\n-\n")
  expect-equals ["a"] (yaml.parse "[a,]")
  expect-equals "{}" (yaml.stringify (yaml.parse "{}"))
  expect-equals "a: b\n" (yaml.stringify (yaml.parse "{\"a\":\"b\"}"))
  expect-equals "a: b\n" (yaml.stringify (yaml.parse " { \"a\" : \"b\" } "))
  expect-equals "- a\n- b\n" (yaml.stringify (yaml.parse " [ \"a\" , \"b\" ] "))
  expect-equals "- -O0\n" (yaml.stringify (yaml.parse "[\"-O0\"]"))

  expect-equals "=\"\\/bfnrt"
      (yaml.parse "\"\\u003d\\u0022\\u005c\\u002F\\u0062\\u0066\\u006e\\u0072\\u0074\"")

  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\u"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud8"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d\""
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d\\"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d\\u"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d\\ud"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d\\ude"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d\\ude4"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d\\ude48"
  expect-equals "🙈" (yaml.parse "\"\\ud83d\\ude48\"")
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "\"\\ud83d\\ud848\""
  expect-throw "UNSUPPORTED_BYTE_ORDER": yaml.decode #[0,1]
  expect-throw "UNSUPPORTED_BYTE_ORDER": yaml.decode #[0xFF, 0xFE]
  expect-throw "UNSUPPORTED_BYTE_ORDER": yaml.decode #[0xFE, 0xFF]
  expect-throw "UNSUPPORTED_BYTE_ORDER": yaml.decode #[1, 0]
  expect-throw "NULL_KEYS_UNSUPPORTED": yaml.parse  ": a"
  expect-throw "LIST_KEYS_UNSUPPORTED": yaml.parse  "[]: a"
  expect-throw "LIST_KEYS_UNSUPPORTED": yaml.parse  "[1, 2]: a"
  expect-throw "MAP_KEYS_UNSUPPORTED": yaml.parse  "{}: a"
  expect-throw "MAP_KEYS_UNSUPPORTED": yaml.parse  "{f: p}: a"


  yaml.parse UNICODE-EXAMPLE
  yaml.parse EXAMPLE

  yaml.decode UNICODE-EXAMPLE.to-byte-array
  yaml.decode EXAMPLE.to-byte-array

UNICODE-EXAMPLE ::= """
  {
    "x": "Æv bæv",
    "y": 123,
    "z": 3.14159,
    "æ": false,
    "ø": true,
    "å": null
  }
"""

EXAMPLE ::= """
  {
    "x": "Nyah nyah",
    "y": 123,
    "z": 3.14159,
    "a": false,
    "b": true,
    "c": null
  }
"""

test-encode:
  expect-equals "testing" (yaml.encode "testing").to-string
  // Something that looks like an object must be quoted.
  expect-equals "\"{test}\"" (yaml.encode "{test}").to-string
  // Numbers must be quoted as well.
  expect-equals "\"123\"" (yaml.encode "123").to-string
  // "null", and similar strings, too.
  expect-equals "\"null\"" (yaml.encode "null").to-string
  expect-equals "\"true\"" (yaml.encode "true").to-string
  expect-equals "\".inf\"" (yaml.encode ".inf").to-string
  expect-equals "\".nan\"" (yaml.encode ".nan").to-string
  // If a string is quoted, then the '\' must be escaped. Otherwise not.
  expect-equals "\"{te\\\\st}\"" (yaml.encode "{te\\st}").to-string
  expect-equals "test\\ing" (yaml.encode "test\\ing").to-string

test-decode:
  expect-equals "testing" (yaml.decode "testing".to-byte-array)
  expect-list-equals ["-O0"] (yaml.decode """["-O0"]""".to-byte-array)
  expect-structural-equals { "x": "Q" } (yaml.decode "x: Q".to-byte-array)

BIG-JSON ::= """
[
  {
    "foo": 1,
    "bar": 2,
    "baz": 3
  },
  {
    "foo": 3,
    "bar": 4,
    "baz": 5
  },
  {
    "foo": "fizz",
    "bar": "fizz",
    "baz": "fizz"
  }
]"""

NUMBER-WITH-LEADING-SPACE ::= " \r\n\t-123.54E-5"

// Numbers terminated by comma, space, tab, square bracket, curly brace, and
// newline.
NUMBER-ENDS-WITH ::= """
{ "foo": 123,
  "bar": 155 ,
  "baz": 103	,
  "fizz": [42, 3.1415],
  "bam": {"boom": 555},
  "bizz": 42\r,
  "buzz": 99
}
"""

test-repeated-strings:
  result := yaml.parse BIG-JSON
  check-big-parse-result result

check-big-parse-result result -> none:
  expect-equals 3 result.size
  expect-equals 1 result[0]["foo"]
  expect-equals 2 result[0]["bar"]
  expect-equals 3 result[0]["baz"]
  expect-equals "fizz" result[2]["foo"]
  expect-equals "fizz" result[2]["bar"]
  expect-equals "fizz" result[2]["baz"]

test-number-terminators:
  result := yaml.parse NUMBER-ENDS-WITH
  expect-equals 123 result["foo"]
  expect-equals 155 result["bar"]
  expect-equals 103 result["baz"]
  expect-equals 42 result["fizz"][0]
  expect-equals 3.1415 result["fizz"][1]
  expect-equals 555 result["bam"]["boom"]
  expect-equals 99 result["buzz"]

  expect-equals ["3.1E"] (yaml.parse "[3.1E]")
  expect-equals ["3.1M"] (yaml.parse "[3.1M]")
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "[3.1\x01]"
  expect-equals ["3.1\\x01"] (yaml.parse "[3.1\\x01]")

test-block-parse:
  check-big-parse-result (yaml.parse BIG-BLOCK)
  expect-equals " a " (yaml.parse "' a '")
  expect-equals "a: b\n" (yaml.stringify (yaml.parse "a: b"))
  expect-equals "a'" (yaml.parse "'a'''")
  expect-equals "a''" (yaml.parse "'a'''''")
  expect-equals "a: []\nb: {}\n" (yaml.stringify (yaml.parse "a: []\nb: {}"))
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "'a''''"


  expect-equals " a\nb c " (yaml.parse """
                               " a

                                b\x20
                               \tc "
                               """)

  expect-equals " a\nb c " (yaml.parse """
                               ' a

                                b\x20
                               \tc '
                               """)

  expect-equals "a\nb c" (yaml.parse "a\n\nb\nc")

  expect-equals "foo" (yaml.parse "%YAML 1.2\n---\nfoo")
  expect-equals null (yaml.parse "%YAML 1.2\n---\n  #foo")
  expect-throw "UNSUPPORTED_YAML_VERSION": yaml.parse "%YAML 1.3\n---\nfoo"
  expect-equals "foo" (yaml.parse "%TAG !yaml! tag:yaml.org,2002:\n---\nfoo")

  expect-equals ["foo", "foo"] (yaml.parse "[&a foo, *a]")
  expect-throw "UNRESOLVED_ALIAS": yaml.parse "[*a]"
  expect-equals "42" (yaml.parse "!!str 42")
  expect-equals 42.0 (yaml.parse "!!float 42")


  // testing look behind
  expect-equals "p#" (yaml.parse "p#")
  expect-equals "æ#" (yaml.parse "æ#")
  expect-equals "ab🙈#" (yaml.parse "ab🙈#")
  expect-equals "ab🙈a#" (yaml.parse "ab🙈a#")
  expect-equals "🙈#" (yaml.parse "🙈#")
  expect-equals "ab" (yaml.parse "ab #")
  expect-equals 10 (yaml.parse "0xa")
  expect-equals 10 (yaml.parse "0o12")
  expect-equals "0o1a" (yaml.parse "0o1a")

BIG-BLOCK ::= """
- foo: 1
  bar: 2
  baz: 3
- foo: 3
  bar: 4
  baz: 5
- foo: fizz
  bar: fizz
  baz: fizz
"""

class TestWriter extends io.Writer:
  ba := #[]
  try-write_ data from/int to/int -> int:
    slice := data[from..to]
    if slice is string:
      ba += slice.to-byte-array
    else:
      ba += slice
    return to - from

test-stream:
  expect-equals [] (yaml.parse --as-stream "")
  expect-equals ["foo","bar"] (yaml.parse --as-stream "---\nfoo\n...\nbar\n...")

  OBJ ::= {"foo": 42}

  writer := TestWriter
  yaml.encode-stream --writer=writer OBJ

  encoded := yaml.encode OBJ

  expect-equals "foo: 42\n" encoded.to-string
  expect-equals writer.ba encoded

test-from-spec:
  // Example 6.7
  expect-equals
      "foo \n\n\t bar\n\nbaz\n"
      yaml.parse """
                  >
                    foo\x20

                    \t bar

                    baz
                 """

  // Example 6.8
  expect-equals
        " foo\nbar\nbaz "
        yaml.parse """
                    "
                      foo\x20
                    \x20
                      \t bar

                      baz "
                   """

  // Example 6.9
  expect-equals
      "key: value\n"
      yaml.stringify
          yaml.parse """
                      key:    # Comment
                        value
                     """

  // Example 6.10
  expect-equals
      null
      yaml.parse """
                    # Comment
                     \x20

                 """

  // Example 6.11
  expect-equals
      "key: value\n"
      yaml.stringify
          yaml.parse """
                      key:    # Comment
                              # lines
                        value

                     """

  // Example 8.1
  expect-equals
      [ "literal\n", " folded\n", "keep\n\n", " strip" ]
      yaml.parse """
                  - | # Empty header
                   literal
                  - >1 # Indentation indicator
                    folded
                  - |+ # Chomping indicator
                   keep

                  - >1- # Both indicators
                    strip
                 """
  // Example 8.2
  expect-equals
      [ "detected\n", "\n\n# detected\n", " explicit\n", "\t\ndetected\n" ]
      yaml.parse """
                  - |
                   detected
                  - >\n \n  \n  # detected
                  - |1
                    explicit
                  - >
                   \t
                   detected
                 """

  // Example 8.7
  expect-equals
      "literal\n\ttext\n"
      yaml.parse "|\n literal\n \ttext\n\n"

  // Example 8.8
  expect-equals
      "\n\nliteral\n \n\ntext\n"
      yaml.parse "|\n \n  \n  literal\n   \n  \n  text\n\n # Comment"

  // Example 8.10-8.12
  expect-equals
    "\nfolded line\nnext line\n  * bullet\n\n  * list\n  * lines\n\nlast line\n"
    yaml.parse """
                >

                 folded
                 line

                 next
                 line
                   * bullet

                   * list
                   * lines

                 last
                 line

                # Comment
               """

test-value-converter:
  result := yaml.parse
      """
      float: 1.0
      int: 4
      float-as-string: "1.0"
      int-as-string: "4"
      """

  expect result["float"] is float
  expect result["int"] is int
  expect result["float-as-string"] is string
  expect result["int-as-string"] is string

test-reserved:
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "x: @"
  expect-throw "INVALID_YAML_DOCUMENT": yaml.parse "x: `"

test-indented-block:
  result := yaml.parse """
    bar: |1  # Next line is indented by 1.
      baz
    bar2: |2
      baz
    bar3:    # Next line is intended by first non-empty indentation.
        baz
    bar4:

          baz
    bar5:

      baz
    foo:
        gee:
          bar: |1  # Next line is indented by 1.
            baz
          bar2: |2
            baz
          bar3:    # Next line is intended by first non-empty indentation.
              baz
          bar4:

                baz
          bar5:

            baz
    """
  expect-structural-equals {
    "bar": " baz\n", // Note the leading space.
    "bar2": "baz\n",
    "bar3": "baz",
    "bar4": "baz",
    "bar5": "baz",
    "foo": {
      "gee": {
        "bar": " baz\n",
        "bar2": "baz\n",
        "bar3": "baz",
        "bar4": "baz",
        "bar5": "baz"
      }
    }
  } result

test-implicit-key:
  result := yaml.parse """
    foo/{bar}: the '{' and '}' is valid in an implicit key.
    """
  expect-structural-equals {
    "foo/{bar}": "the '{' and '}' is valid in an implicit key."
  } result

test-escapes:
  expect-equals #[0x1b] (yaml.parse "\"\\e\"").to-byte-array
  expect-equals "\u{a0}" (yaml.parse "\"\\_\"")
  expect-equals "\u{85}\u{2028}\u{2029}" (yaml.parse "\"\\N\\L\\P\"")
  expect-equals "🙈" (yaml.parse "\"\\ud83d\\ude48\"")
  expect-equals "🙈" (yaml.parse "\"\\U0001f648\"")

/// Errors must be reported through the block.
expect-parse-error expected/string str/string:
  error := null
  yaml.parse str --if-error=: error = it
  expect-equals expected error

test-bad-escapes:
  expect-parse-error "INVALID_SURROGATE_PAIR" "\"\\udc00\""
  expect-parse-error "INVALID_SURROGATE_PAIR" "\"\\ud800\\n\""
  expect-parse-error "INVALID_YAML_DOCUMENT" "\"\\ud800x\""
  expect-parse-error "INVALID_CODE_POINT" "\"\\U00110000\""
  expect-parse-error "INVALID_CODE_POINT" "\"\\UFFFFFFFF\""
  expect-parse-error "INVALID_CODE_POINT" "\"\\U0000d800\""

test-null-keys:
  ["{: a}", "{? }", "[: a]", "[? ]", "{null: a}", "{a: 1, ~: 2}", "null: a", ": a", "? \n: a"].do:
    expect-parse-error "NULL_KEYS_UNSUPPORTED" it

test-keys-without-hash-code:
  ["{1.5: a}", "1.5: a", "{.inf: a}", "? 1.5"].do:
    expect-parse-error "FLOAT_KEYS_UNSUPPORTED" it
  ["{true: a}", "false: a"].do:
    expect-parse-error "BOOL_KEYS_UNSUPPORTED" it
  expect-structural-equals { "1.5": "a", 1: "b" } (yaml.parse "{'1.5': a, 1: b}")
  // The encoder uses the parser.
  expect-equals "\"1.5: a\"" (yaml.stringify "1.5: a")
  expect-equals "\"true: a\"" (yaml.stringify "true: a")

test-properties-of-keys:
  // The first key of a block mapping.
  expect-structural-equals {"a": "b", "c": "d"} (yaml.parse "&x a: b\nc: &y d")
  expect-structural-equals {"p": {"k": 1, "b": "k"}} (yaml.parse "p:\n  &x k: 1\n  b: *x")
  expect-structural-equals {"p": {"12": 1}} (yaml.parse "p:\n  !!str 12: 1")
  expect-structural-equals [{"k": 1, "b": "k"}] (yaml.parse "-\n  &x k: 1\n  b: *x")
  // Properties of the mapping, followed by properties of the first key.
  expect-structural-equals {"p": {"k": 1}, "q": {"k": 1}, "r": "k"}
      yaml.parse "p: &x\n  &y k: 1\nq: *x\nr: *y"
  expect-structural-equals {"p": {"k": 1}, "q": "k"} (yaml.parse "p: !!map\n  &x k: 1\nq: *x")
  expect-structural-equals {"p": {"k": 1}, "q": {"k": 1}} (yaml.parse "p: !!map &x\n  k: 1\nq: *x")
  expect-parse-error "INVALID_YAML_DOCUMENT" "a: &x b: c"

  // Quoted keys in flow mappings.
  ["{&x 'a': 1, b: *x}", "{&x \"a\": 1, b: *x}", "{? &x 'a' : 1, b: *x}", "{!!str &x 'a': 1, b: *x}"].do:
    expect-structural-equals {"a": 1, "b": "a"} (yaml.parse it)
  expect-structural-equals [{"a": 1}, "a"] (yaml.parse "[&x 'a': 1, *x]")
  expect-parse-error "LIST_KEYS_UNSUPPORTED" "{&x [a]: 1}"

test-properties-of-empty-nodes:
  expect-structural-equals {"a": null, "b": null} (yaml.parse "a: &x\nb: *x")
  expect-structural-equals [null, null] (yaml.parse "[&x , *x]")
  expect-structural-equals {"a": "", "b": ""} (yaml.parse "a: !!str\nb: !!str &x")
  expect-structural-equals {"a": "", "b": null} (yaml.parse "{a: !!str , b: !!null }")
  expect-parse-error "NULL_KEYS_UNSUPPORTED" "{&x : 1}"
  expect-parse-error "NULL_KEYS_UNSUPPORTED" "? &x\n: 1"

test-multi-line-explicit-keys:
  ["{? 'a\n  b' : 1}", "{? \"a\n  b\" : 1}", "{? a\n  b : 1}"].do:
    expect-structural-equals {"a b": 1} (yaml.parse it)
    expect-structural-equals [{"a b": 1}] (yaml.parse "- $it")

test-not-a-number:
  ["nan", "NaN", "inf", "-inf", "+inf", "infinity", "Infinity"].do:
    expect-equals [it] (yaml.parse "[$it]")
  expect (yaml.parse ".nan").is-nan
  expect-equals float.INFINITY (yaml.parse ".inf")
  expect-equals -float.INFINITY (yaml.parse "-.inf")
  expect-equals [0.5, -0.5, 1.5, 1e3] (yaml.parse "[.5, -.5, +1.5, 1e3]")

test-block-scalars-are-strings:
  expect-equals "12" (yaml.parse "|-\n  12")
  expect-equals "null" (yaml.parse ">-\n  null")
  expect-equals "" (yaml.parse "|\n")

test-flow-scalar-with-leading-colon:
  expect-equals [":a", "::b"] (yaml.parse "[:a, ::b]")

test-key-with-leading-question-mark:
  expect-structural-equals { "?a": "b" } (yaml.parse "?a: b")
  expect-structural-equals { "a": "b" } (yaml.parse "? a\n: b")
  expect-structural-equals { "a": "b" } (yaml.parse "?\n  a\n:\n  b")
  expect-structural-equals { "a": null, ":b": "c" } (yaml.parse "? a\n:b: c")
