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

#pragma once

#include <string>

#include "../filesystem.h"
#include "../lock.h"

namespace toit {
namespace compiler {

/// Computes the import path with which the library at [target_path] can be
/// imported from the library at [from_path].
///
/// Both paths must be absolute.
///
/// The result is, for example, 'encoding.json' for a library of the SDK,
/// '..foo.bar' for a library of the same package, or 'prefix.foo' for a
/// library of a different package.
///
/// Returns the empty string, if the library can't be imported.
std::string compute_import_path(const std::string& from_path,
                                const std::string& target_path,
                                const PackageLock& package_lock,
                                Filesystem* fs);

} // namespace compiler
} // namespace toit
