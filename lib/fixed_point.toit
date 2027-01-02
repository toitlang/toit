// Copyright (C) 2020 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
An object that behaves like a number.  It is implemented as
  a fixed-point decimal number with a given number of
  digits after the decimal point.  Unlike a float it does
  not have rounding issues, so adding 0.1 to a number 10
  times will add exactly 1 to it.  When comparing a FixedPoint
  with a float or int, place the FixedPoint object on the left
  side of the comparison operator.
*/
class FixedPoint implements Comparable:
  value/int
  decimals/int

  static MULTIPLIERS_ ::= [
    1,
    10,
    100,
    1000,
    10000,
    100000,
    1000000,
    10000000,
    100000000,
    1000000000,
    10000000000,
    100000000000,
    1000000000000,
    10000000000000,
    100000000000000,
    1000000000000000,
    10000000000000000,
    100000000000000000,
    1000000000000000000]

  constructor.private_ .decimals .value:

  /**
  Constructs a FixedPoint number from another number, or a string.
  The digits before and after the decimal point must fit into a 64-bit integer.
    There can be at most 18 decimals.
  If $value is a string, then the string is parsed and the
    precision is taken from the number of digits after the decimal
    point, string, ignoring $decimals.
  If $value is a floating point, then the result is rounded to the
    nearest fixed-point value, given the precision indicated in
    $decimals, which defaults to 2.
  If $value is an int, the $decimals defaults to 2.
  If $value is a FixedPoint, the precision of the result will be the max
    of $decimals or the precision of $value.
  */
  constructor value --decimals/int?=null:
    if value is string:
      return parse value --decimals=decimals
    decimals = decimals or 2
    if value is int:
      return FixedPoint.private_
        decimals
        scale_ value decimals
    if value is float:
      return FixedPoint.private_
        decimals
        (value * MULTIPLIERS_[decimals] + value.sign * 0.5).to-int
    if value is FixedPoint:
      return (FixedPoint.private_ decimals 0) + value  // Get at least the right number of decimals.
    throw "INVALID_TYPE"

  common_ other [block] -> any:
    if other is float:
      // Multiplying the float would round it. The division gives the float that
      // is closest to this number, which is also what the literal evaluates to.
      return block.call to-float other decimals
    if other is int:
      other *= MULTIPLIERS_[decimals]
      return block.call value other decimals
    if other is FixedPoint:
      new-decimals := max decimals other.decimals
      value1 := value * MULTIPLIERS_[new-decimals - decimals]
      value2 := other.value * MULTIPLIERS_[new-decimals - other.decimals]
      return block.call value1 value2 new-decimals
    throw "INVALID_TYPE"

  operator == other -> bool:
    return common_ other: | a b | a == b

  operator < other -> bool:
    return common_ other: | a b | a < b

  operator <= other -> bool:
    return common_ other: | a b | a <= b

  operator > other -> bool:
    return common_ other: | a b | a > b

  operator >= other -> bool:
    return common_ other: | a b | a >= b

  /** See $(Comparable.compare-to other). */
  compare-to other -> int:
    return common_ other: | a b | a.compare-to b

  /** See $(Comparable.compare-to other [--if-equal]). */
  compare-to other [--if-equal] -> int:
    result := compare-to other
    if result == 0: return if-equal.call
    return result

  /**
  Addition operator.
  Returns a float if $other is a float.
  Returns a FixedPoint if $other is an int or a FixedPoint.
  */
  operator + other:
    if other is float:
      return value.to-float / MULTIPLIERS_[decimals] + other
    return common_ other: | a b decimals |
      FixedPoint.private_ decimals a + b

  /**
  Subtraction operator.
  Returns a float if $other is a float.
  Returns a FixedPoint if $other is an int or a FixedPoint.
  */
  operator - other:
    if other is float:
      return value.to-float / MULTIPLIERS_[decimals] - other
    return common_ other: | a b decimals |
      FixedPoint.private_ decimals a - b

  /**
  Multiplication operator.
  Returns a float if $other is a float.
  Returns a FixedPoint if $other is an int.
  Does not support multiplying two FixedPoint values with each other.
  */
  operator * other:
    if other is int:
      return FixedPoint.private_ decimals value * other
    if other is float:
      return (other * value) / MULTIPLIERS_[decimals]
    throw "INVALID_TYPE"

  /**
  Division operator.
  Returns a float if $other is a float.
  Returns a FixedPoint if $other is an int.  Rounds down, like the
    division operator on ints.
  Does not support dividing two FixedPoint values by each other.
  */
  operator / other:
    if other is int:
      return FixedPoint.private_ decimals value / other
    if other is float:
      return (value / other) / MULTIPLIERS_[decimals]
    throw "INVALID_TYPE"

  /**
  Returns a FixedPoint.  Eg. 3.14 % 2 == 1.14.
    This means it is not a counterpart of the / operator, but rather
    a counterpart of (x / y).to-int.
  */
  operator % other/int -> FixedPoint:
    if other is int:
      return FixedPoint.private_ decimals value % (other * MULTIPLIERS_[decimals])
    throw "INVALID_TYPE"

  operator - -> FixedPoint:
    if value == 0: return this
    return FixedPoint.private_ decimals -value

  /// Rounds down like the / operator.
  to-int -> int:
    return value / MULTIPLIERS_[decimals]

  to-float -> float:
    return value.to-float / MULTIPLIERS_[decimals]

  abs -> FixedPoint:
    return FixedPoint.private_ decimals (value.abs as int)

  sign -> int:
    return value.sign

  /**
  Parse string as a signed decimal integer.
  If $decimals is not given, then the actual number of digits
    after the decimal point is used for the precision.
  */
  static parse str/string from/int=0 to/int=str.size --radix=10 --decimals/int?=null -> FixedPoint:
    dot := str.index-of "." from to
    int-part := int.parse str[from..(dot == -1 ? to : dot)] --radix=radix --if-error=: throw it
    if dot == -1 or dot == to - 1:
      if not decimals: decimals = 0
      return FixedPoint.private_
        decimals
        scale_ int-part decimals
    if radix != 10: throw "Can't parse fixed-point non-decimal numbers"
    fraction-size := to - 1 - dot
    decimals = decimals or fraction-size
    if fraction-size <= decimals < MULTIPLIERS_.size:
      // Avoid the detour through a float, which only has about 16 digits.
      fraction := parse-digits_ str (dot + 1) to
      if fraction:
        fraction *= MULTIPLIERS_[decimals - fraction-size]
        is-negative := str[from] == '-'
        if is-negative: fraction = -fraction
        result := (scale_ int-part decimals) + fraction
        if result != 0 and (result < 0) != is-negative: throw "OUT_OF_RANGE"  // Overflow.
        return FixedPoint.private_ decimals result
    if from != 0 or to != str.size:
      str = str.copy from to
    float-representation := float.parse str
    return FixedPoint --decimals=decimals float-representation

  /**
  Multiplies the $number with 10 to the power of $decimals.
  Throws if the result doesn't fit into an integer.
  */
  static scale_ number/int decimals/int -> int:
    multiplier := MULTIPLIERS_[decimals]
    result := number * multiplier
    if result / multiplier != number: throw "OUT_OF_RANGE"
    return result

  /**
  Returns the value of the decimal digits in the given range.
  Returns null if there are other characters, like an exponent.
  */
  static parse-digits_ str/string from/int to/int -> int?:
    result := 0
    for i := from; i < to; i++:
      c := str.at --raw i
      if not '0' <= c <= '9': return null
      result = result * 10 + c - '0'
    return result

  stringify -> string:
    if value == 0: return "0"
    if decimals == 0:
      return "$value"
    sign := value < 0 ? "-" : ""
    multiplier := MULTIPLIERS_[decimals]
    return "$sign$(value.abs / multiplier).$(string.format "0$(decimals)d" value.abs % multiplier)"

  /// Returns a FixedPoint with a specific number of decimal digits.
  /// Mainly useful for printing.
  /// If the number of decimals is reduced, rounds to nearest.
  with --decimals/int:
    if decimals == this.decimals: return this
    if decimals > this.decimals:
      return FixedPoint.private_ decimals (scale_ value decimals - this.decimals)
    chopped-digits := this.decimals - decimals
    rounding := (MULTIPLIERS_[chopped-digits] >> 1) * value.sign
    return FixedPoint.private_
      decimals
      (value + rounding) / MULTIPLIERS_[chopped-digits]

  hash-code -> int:
    // Numbers are equal independently of their number of decimals.
    result := value
    for i := decimals; i > 0 and result % 10 == 0; i--: result /= 10
    return result
