// Copyright (C) 2026 Toit contributors.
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

import system

/**
Throws if a container that was built by the SDK $version can't run on this system.

The bytecodes, the primitives, and the layout of a container change between SDKs.
  A container of another SDK would do arbitrary things, or crash the whole device.

The $version is null if the container doesn't have a readable version, which means
  that it was built by an SDK that lays out containers differently.
*/
check-sdk-version version/string? -> none:
  // The system container was built by the same SDK as the virtual machine.
  expected := system.app-sdk-version
  if expected == "" or version == expected: return
  description := version ? "SDK $version" : "an unknown SDK"
  throw "Container was built with $description, but this system needs SDK $expected"
