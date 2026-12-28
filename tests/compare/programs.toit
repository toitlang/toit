// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Generates random programs.

The programs mix blocks, loops, try-finally, exceptions, and local and
  non-local branches, and trace what they do. The compiler has to keep track
  of the types of the variables through all of that.

They also compute with numbers and call methods on objects. The numbers include
  the ones where small integers and 64-bit integers end.
*/

SIMPLE-VALUES_ ::= ["1", "\"s\"", "3.5", "true", "null"]
INTEGERS_ ::= [
  "0", "2", "-1", "7", "31", "64", "1000",
  "0x3fff_ffff", "0x4000_0000", "-1_073_741_824", "-1_073_741_825",
  "0x3fff_ffff_ffff_ffff", "0x4000_0000_0000_0000", "-4_611_686_018_427_387_904",
  "int.MAX", "int.MIN",
]
FLOATS_ ::= ["0.0", "-0.0", "0.1", "-2.0", "1e300", "float.INFINITY", "float.NAN"]
OBJECTS_ ::= ["(A x)", "(B y)", "(C x)", "(B 1)", "(C 2)"]
TYPES_ ::= ["string", "int", "float", "bool", "num", "A", "B"]
VARIABLES_ ::= ["x", "y"]
COMPARISONS_ ::= ["<", "<=", ">", ">=", "==", "!="]
INT-OPERATORS_ ::= ["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>", ">>>"]
FLOAT-OPERATORS_ ::= ["+", "-", "*", "/"]
METHODS_ ::= 4
MAX-DEPTH_ ::= 8

// The kinds of statements. The ones that are repeated are more likely.
SIMPLE_ ::= [
  "store", "store", "store", "store", "store",
  "trace", "trace", "trace",
  "type-check", "type-check",
  "return", "throw",
  "compute", "compute", "compute", "typed-compute", "typed-compute", "compare",
  "method", "method", "typed-call", "lambda",
]
NESTED_ ::= [
  "if", "if", "try", "try", "try-parameters", "run", "run-try", "stop",
  "catch", "two", "two-fin", "while", "while", "block", "parameter",
]
IN-LOOP_ ::= ["break", "continue", "continue"]
IN-LABELED-BLOCK_ ::= ["continue-label", "continue-label"]

PRELUDE_ ::= """
  tick_ := 0
  budget_ := 40
  pick:
    rnd_ = (rnd_ * 1103515245 + 12345) & 0x7fffffff
    return (rnd_ >> 16) & 3 != 0
  budget:
    budget_--
    return budget_ > 0
  trace tag v:
    print "\$tag: \$v"
  // Returns the result of the block, or what it throws.
  // Limits what the program can build in a loop.
  attempt [b]:
    result := null
    error := catch: result = b.call
    if error: return "error"
    if result is string and result.size > 20: return "long"
    if result is A and result.depth > 3: return "deep"
    return result
  class A:
    value/any := ?
    constructor .value:
    name: return "A"
    depth: return value is A ? 1 + value.depth : 1
    get other: return value
    operator + other: return A other
    operator < other: return other is A
    operator [] index: return index == 0 ? value : name
    operator == other: return other is A and other.name == name
    stringify: return "\$name(\$value)"
  class B extends A:
    count/int := 0
    constructor value: super value
    name: return "B" + super
    get other:
      count++
      return count > 1 ? other : super other
    operator + other: return B (super other)
  class C extends B:
    constructor value: super (value is int ? value + 1 : value)
    name: return "C" + super
    operator [] index: return index is int ? index * 2 : super index
  untyped v -> any: return v
  sum a/int b/int -> int: return a + b
  half a/num -> float: return a / 2.0
  choose a/any b/any --first/bool=false -> any: return first ? a : b
  apply v [b]: return b.call v
  with-both v w [b] -> none: b.call w v
  run [b]: b.call
  run-try [b]:
    try:
      b.call
    finally:
      tick_++
  stop [b]:
    try:
      b.call
    finally:
      if pick: return
  two [a] [b]:
    try:
      a.call
      b.call
    finally:
      tick_++
  two-fin [a] [b]:
    try:
      a.call
    finally:
      b.call
  """

/**
Returns the source of the program for the given $seed.

The same $seed always gives the same program.
*/
generate seed/int -> string:
  return (Generator_ seed).program

/**
A linear congruential generator, with the constants of drand48.

The random numbers of the core library may change between SDK versions, and
  then a seed would no longer give the same program.
*/
class Random_:
  static MASK_ ::= (1 << 48) - 1
  state_/int := ?

  constructor seed/int:
    state_ = (seed ^ 0x5DEE_CE66D) & MASK_

  /** Returns a number from 0 to $n - 1. */
  next n/int -> int:
    state_ = (state_ * 0x5DEE_CE66D + 0xB) & MASK_
    return (state_ >> 17) % n

  pick list/List -> any:
    return list[next list.size]

class Generator_:
  random_/Random_
  tags_/int := 0
  lines_/List := []

  constructor seed/int:
    random_ = Random_ seed

  program -> string:
    lines_ = ["rnd_ := $(random_.next 1 << 30)", PRELUDE_]
    METHODS_.repeat:
      emit_ 0 "m$it:"
      VARIABLES_.do: | variable | emit_ 1 "$variable/any := $(random_.pick SIMPLE-VALUES_)"
      body_ 1 --in-loop=false --labels=[]
      VARIABLES_.do: | variable | emit_ 1 "trace $new-tag_ $variable"
    emit_ 0 "main:"
    METHODS_.repeat:
      emit_ 1 "print (catch: m$it)"
      emit_ 1 "budget_ = 40"
    return (lines_.join "\n") + "\n"

  emit_ depth/int line/string -> none:
    lines_.add ("  " * depth) + line

  new-tag_ -> int:
    return ++tags_

  value_ -> string:
    kind := random_.next 100
    if kind < 30: return random_.pick SIMPLE-VALUES_
    if kind < 50: return random_.pick INTEGERS_
    if kind < 58: return random_.pick FLOATS_
    if kind < 68: return random_.pick OBJECTS_
    return random_.pick VARIABLES_

  /** Returns a $value_ that the compiler accepts everywhere, also if using it throws. */
  untyped-value_ -> string:
    value := value_
    return (VARIABLES_.contains value) ? value : "(untyped $value)"

  /** Adds a statement that stores the $expression, which may throw, in a variable. */
  attempt_ depth/int expression/string -> none:
    emit_ depth "$(random_.pick VARIABLES_) = attempt: $expression"

  /**
  Adds a few statements.

  The $labels are the names of the calls that the code is in a block for.
  */
  body_ depth/int --in-loop/bool --labels/List -> none:
    count := depth > 2 ? 1 + (random_.next 3) : 2 + (random_.next 4)
    count.repeat: statement_ depth --in-loop=in-loop --labels=labels

  statement_ depth/int --in-loop/bool --labels/List -> none:
    kinds := SIMPLE_
    if depth < MAX-DEPTH_: kinds += NESTED_
    if in-loop: kinds += IN-LOOP_
    if not labels.is-empty: kinds += IN-LABELED-BLOCK_
    kind/string := random_.pick kinds

    if kind == "store":
      emit_ depth "$(random_.pick VARIABLES_) = $value_"
    else if kind == "trace":
      emit_ depth "trace $new-tag_ $(random_.pick VARIABLES_)"
    else if kind == "type-check":
      variable := random_.pick VARIABLES_
      emit_ depth "if $variable is $(random_.pick TYPES_): trace $new-tag_ $variable"
      emit_ depth "else: trace $new-tag_ $variable"
    else if kind == "compute":
      attempt_ depth "$untyped-value_ $(random_.pick INT-OPERATORS_) $untyped-value_"
    else if kind == "compare":
      attempt_ depth "$untyped-value_ $(random_.pick COMPARISONS_) $untyped-value_"
    else if kind == "typed-compute":
      is-int := (random_.next 3) > 0
      type := is-int ? "int" : "float"
      operator := random_.pick (is-int ? INT-OPERATORS_ : FLOAT-OPERATORS_)
      other := random_.pick (is-int ? INTEGERS_ : FLOATS_)
      emit_ depth "if x is $type:"
      attempt_ depth + 1 "x $operator $other"
      emit_ depth "if x is $type and y is $type:"
      attempt_ depth + 1 "(y $operator x) $(random_.pick COMPARISONS_) $other"
    else if kind == "method":
      call := random_.pick [
        "x.name", "y.name", "x.get y", "y.get x", "x[0]", "y[y]",
        "x.depth", "x.count", "-x", "~y", "y.stringify",
      ]
      attempt_ depth call
    else if kind == "typed-call":
      call := random_.pick [
        "sum x y", "half x", "choose x y",
        "choose x $value_ --first", "choose y (sum 1 $untyped-value_) --first=pick",
      ]
      attempt_ depth call
    else if kind == "lambda":
      name := "lambda$new-tag_"
      emit_ depth "$name := :: | a | attempt: a $(random_.pick INT-OPERATORS_) $(random_.pick VARIABLES_)"
      emit_ depth "$(random_.pick VARIABLES_) = $value_"
      emit_ depth "$(random_.pick VARIABLES_) = $(name).call $value_"
    else if kind == "parameter":
      parameter := "p$new-tag_"
      if (random_.next 2) == 0:
        emit_ depth "$(random_.pick VARIABLES_) = apply $value_: | $parameter |"
        body_ depth + 1 --in-loop=in-loop --labels=labels
        emit_ depth + 1 "$parameter is string ? $(random_.pick VARIABLES_) : $parameter"
      else:
        emit_ depth "with-both $value_ $value_: | $parameter/any q$parameter |"
        body_ depth + 1 --in-loop=in-loop --labels=labels
        emit_ depth + 1 "trace $new-tag_ $parameter"
        emit_ depth + 1 "$(random_.pick VARIABLES_) = q$parameter"
    else if kind == "if":
      emit_ depth "if pick:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
      emit_ depth "else:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
    else if kind == "try":
      emit_ depth "try:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
      emit_ depth "finally:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
    else if kind == "try-parameters":
      emit_ depth "try:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
      emit_ depth "finally: | is-exception exception |"
      emit_ depth + 1 "trace $new-tag_ is-exception"
      body_ depth + 1 --in-loop=in-loop --labels=labels
    else if kind == "run" or kind == "run-try" or kind == "stop":
      emit_ depth "$kind:"
      body_ depth + 1 --in-loop=in-loop --labels=(labels + [kind])
    else if kind == "catch":
      emit_ depth "catch:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
    else if kind == "two" or kind == "two-fin":
      // The blocks are variables, so both of them can have statements.
      a := block-variable_ depth --in-loop=in-loop
      b := block-variable_ depth --in-loop=in-loop
      emit_ depth "$kind $a $b"
    else if kind == "block":
      block := block-variable_ depth --in-loop=in-loop
      emit_ depth "if pick: $(block).call"
      emit_ depth "trace $new-tag_ x"
    else if kind == "while":
      emit_ depth "while budget:"
      body_ depth + 1 --in-loop --labels=labels
    else if kind == "continue-label":
      emit_ depth "if pick: continue.$(random_.pick labels)"
    else if kind == "throw":
      emit_ depth "if pick: throw \"t\""
    else:
      // One of "return", "break", and "continue".
      emit_ depth "if pick: $kind"

  /** Adds a variable that holds a block, and returns its name. */
  block-variable_ depth/int --in-loop/bool -> string:
    name := "block$new-tag_"
    emit_ depth "$name := :"
    body_ depth + 1 --in-loop=in-loop --labels=[]
    return name
