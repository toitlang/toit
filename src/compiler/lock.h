// Copyright (C) 2020 Toitware ApS.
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
#include <functional>

#include "../top.h"

#include "diagnostic.h"
#include "list.h"
#include "map.h"
#include "package.h"
#include "set.h"
#include "sources.h"
#include "filesystem.h"

#include <vector>

namespace toit {
namespace compiler {

class PackageLock {
 public:
  // Returns the package that contains the given path.
  // The given path must be absolute.
  // Returns "" if the path is in no package.
  Package package_for(const std::string& path, Filesystem* fs) const;

  // Reads the lock-file.
  // If [lock_file_path] is "", assumes the file doesn't exists and creates a
  // default PackageLock, as if the lock-file was empty.
  // If the sources of the program were unpacked to [unpacked_root], then only
  // the package caches in there are used.
  static PackageLock read(const std::string& lock_file_path,
                          const char* entry_path,
                          SourceManager* source_manager,
                          Filesystem* fs,
                          Diagnostics* diagnostics,
                          const std::string& unpacked_root = std::string());

  // The lock of a program that is compiled together with others.
  struct CombinedLock;

  // Merges the locks of programs that are compiled together. The first one is
  // the main program. The packages of the other ones get ids of their own,
  // because two programs can depend on different versions of the same package.
  // Programs that use the package at the same path share it, so it is an error
  // if they need different dependencies for it.
  static PackageLock merge(const std::vector<CombinedLock>& combined, Diagnostics* diagnostics);

  // Returns the lock of a program whose sources were unpacked to the given
  // root. Its files are shown as if it was the root. Nothing changes if the
  // root is empty.
  PackageLock with_unpacked_root(const std::string& unpacked_root) const;

  bool has_errors() const { return has_errors_; }

  // Resolves the prefix inside the given package.
  //
  // The caller should check the [Package::error_state] to determine whether the
  // resolution was successfull.
  Package resolve_prefix(const Package& package, const std::string& prefix) const;

  // Null if no lock_file was found/given.
  Source* lock_file_source() const { return lock_file_source_; }

  void list_sdk_prefixes(const std::function<void (const std::string& candidate)>& callback) const;

  // The SDK constraints of the application, and of the programs that are
  // compiled together with it.
  const std::vector<std::string>& sdk_constraints() const { return sdk_constraints_; }

 private:
  PackageLock(Source* source,
              const std::vector<std::string>& sdk_constraints,
              const Map<std::string, Package>& packages,
              const Set<std::string>& sdk_prefixes,
              bool hasErrors);

  // The source of the lock-file. Null if not found.
  Source* lock_file_source_;

  // Whether the package-lock file had errors.
  // This does not include resolution errors.
  // This field is only true if we couldn't parse the lock file and thus are
  // not using some information from it.
  bool has_errors_;

  // The sdk is implicitly imported without a prefix. We use this
  // set as a fall-back when a package doesn't have any explicit mapping for
  // a prefix.
  Set<std::string> sdk_prefixes_;

  // For each package-id a mapping from prefix to entry.
  // Does not contain the virtual package.
  const Map<std::string, Package> packages_;

  // A map from path to package-id.
  // The cache will be seeded with the absolute paths of the packages, and then
  // filled up with new paths when the [package_for] function encounters new ones.
  mutable Map<std::string, std::string> path_to_package_cache_;

  // The package of the files that aren't in the folder of any package.
  std::string default_package_id_;

  std::vector<std::string> sdk_constraints_;
};

struct PackageLock::CombinedLock {
  PackageLock lock;
  // The files in this folder that aren't in a package belong to the program,
  // so they resolve their imports through its lock. Can be empty for the main
  // program, which then has all the files that nothing else has.
  std::string root_path;
  // The folder the sources of the program were unpacked to, or empty. Its files
  // are shown as if it was the root.
  std::string unpacked_root;
};

/// Finds the lock-file relative to [source_path] if not null. Otherwise uses the
/// current working directory.
/// Returns "" if no lock file was found.
std::string find_lock_file(const char* source_path,
                           Filesystem* fs);

/// Tries to find the lock-file in the given directory [dir].
/// Returns "" if no lock file was found.
std::string find_lock_file_at(const char* dir,
                             Filesystem* fs);

// Returns a caller-owned malloc buffer.
const char* compute_package_cache_path_from_home(const char* home, Filesystem* fs);

} // namespace toit::compiler
} // namespace toit
