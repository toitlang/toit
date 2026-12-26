// Copyright (C) 2018 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

#include "primitive.h"
#include "process.h"
#include "process_group.h"
#include "objects_inline.h"

#include <math.h>

namespace toit {

MODULE_IMPLEMENTATION(math, MODULE_MATH)

PRIMITIVE(sin) {
  ARGS(to_double, x);
  return Primitive::allocate_double(sin(x), process);
}

PRIMITIVE(cos) {
  ARGS(to_double, x);
  return Primitive::allocate_double(cos(x), process);
}

PRIMITIVE(tan) {
  ARGS(to_double, x);
  return Primitive::allocate_double(tan(x), process);
}

PRIMITIVE(sinh) {
  ARGS(to_double, x);
  return Primitive::allocate_double(sinh(x), process);
}

PRIMITIVE(cosh) {
  ARGS(to_double, x);
  return Primitive::allocate_double(cosh(x), process);
}

PRIMITIVE(tanh) {
  ARGS(to_double, x);
  return Primitive::allocate_double(tanh(x), process);
}

PRIMITIVE(asin) {
  ARGS(to_double, x);
  return Primitive::allocate_double(asin(x), process);
}

PRIMITIVE(acos) {
  ARGS(to_double, x);
  return Primitive::allocate_double(acos(x), process);
}

PRIMITIVE(atan) {
  ARGS(to_double, x);
  return Primitive::allocate_double(atan(x), process);
}

PRIMITIVE(atan2) {
  ARGS(to_double, x, to_double, y);
  return Primitive::allocate_double(atan2(x, y), process);
}

PRIMITIVE(sqrt) {
  ARGS(to_double, x);
  return Primitive::allocate_double(sqrt(x), process);
}

PRIMITIVE(pow) {
  ARGS(to_double, x, to_double, y);
  return Primitive::allocate_double(pow(x, y), process);
}

PRIMITIVE(exp) {
  ARGS(to_double, x);
  return Primitive::allocate_double(exp(x), process);
}

PRIMITIVE(log) {
  ARGS(to_double, x);
  return Primitive::allocate_double(log(x), process);
}

} // namespace toit
