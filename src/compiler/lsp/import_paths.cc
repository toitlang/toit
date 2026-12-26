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

#include <vector>

#include "import_paths.h"

#include "../package.h"
#include "../scanner.h"
#include "../sources.h"
#include "../token.h"

namespace toit {
namespace compiler {

namespace {

/// Whether the given [str] is a keyword, and can thus not be used as
/// segment of an import path.
static bool is_keyword(const std::string& str) {
#define T(n, s, p) if (str == s) return true;
  KEYWORDS(T)
#undef T
  return false;
}

static bool is_identifier(const std::string& str) {
  if (str.empty()) return false;
  if (is_keyword(str)) return false;
  for (size_t i = 0; i < str.size(); i++) {
    char c = str[i];
    bool is_letter = ('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') || c == '_';
    bool is_digit = '0' <= c && c <= '9';
    // Dashes are only allowed between other characters.
    bool is_dash = c == '-' && i != 0 && i != str.size() - 1;
    if (!(is_letter || (is_digit && i != 0) || is_dash)) return false;
  }
  return true;
}

static std::vector<std::string> split_path(const std::string& path, Filesystem* fs) {
  std::vector<std::string> result;
  std::string current;
  for (char c : path) {
    if (fs->is_path_separator(c)) {
      result.push_back(current);
      current.clear();
    } else {
      current += c;
    }
  }
  result.push_back(current);
  return result;
}

static std::string join_path(const std::vector<std::string>& parts, size_t count, Filesystem* fs) {
  std::string result;
  for (size_t i = 0; i < count; i++) {
    if (i != 0) result += fs->path_separator();
    result += parts[i];
  }
  return result;
}

/// Converts the parts of a path (starting at [from]) to the segments of an
/// import.
///
/// The last part must be a Toit file.
/// Returns false if the parts can't be used in an import.
static bool to_segments(const std::vector<std::string>& parts,
                        size_t from,
                        std::vector<std::string>* segments) {
  static const std::string EXTENSION = ".toit";
  if (from >= parts.size()) return false;
  for (size_t i = from; i < parts.size(); i++) {
    auto part = parts[i];
    if (i == parts.size() - 1) {
      if (part.size() <= EXTENSION.size()) return false;
      if (part.compare(part.size() - EXTENSION.size(), EXTENSION.size(), EXTENSION) != 0) return false;
      part = part.substr(0, part.size() - EXTENSION.size());
    }
    if (!is_identifier(part)) return false;
    segments->push_back(IdentifierValidator::canonicalize(part));
  }
  return true;
}

/// Whether [parts] starts with all parts of [prefix].
static bool starts_with(const std::vector<std::string>& parts, const std::vector<std::string>& prefix) {
  if (prefix.size() > parts.size()) return false;
  for (size_t i = 0; i < prefix.size(); i++) {
    if (parts[i] != prefix[i]) return false;
  }
  return true;
}

static std::string join_segments(const std::vector<std::string>& segments) {
  std::string result;
  for (size_t i = 0; i < segments.size(); i++) {
    if (i != 0) result += '.';
    result += segments[i];
  }
  return result;
}

/// Drops the last segment of an import of the form 'foo.bar.bar'.
///
/// The compiler finds the library 'foo/bar/bar.toit' for an import of
/// 'foo.bar', unless there is a 'foo/bar.toit'.
///
/// The [directory_parts] are the parts of the directory that contains the
/// library.
static void shorten(std::vector<std::string>* segments,
                    const std::vector<std::string>& directory_parts,
                    Filesystem* fs) {
  size_t size = segments->size();
  if (size < 2 || (*segments)[size - 1] != (*segments)[size - 2]) return;
  auto shadowing = join_path(directory_parts, directory_parts.size(), fs) + ".toit";
  if (fs->exists(shadowing.c_str())) return;
  segments->pop_back();
}

}  // namespace

std::string compute_import_path(const std::string& from_path,
                                const std::string& target_path,
                                const PackageLock& package_lock,
                                Filesystem* fs) {
  if (SourceManager::is_virtual_file(from_path.c_str())) return "";
  if (SourceManager::is_virtual_file(target_path.c_str())) return "";
  if (!fs->is_absolute(from_path.c_str()) || !fs->is_absolute(target_path.c_str())) return "";
  if (from_path == target_path) return "";

  auto from_package = package_lock.package_for(from_path, fs);
  auto target_package = package_lock.package_for(target_path, fs);
  if (!from_package.is_ok() || !target_package.is_ok()) return "";

  auto target_parts = split_path(target_path, fs);
  std::vector<std::string> target_directory_parts(target_parts.begin(), target_parts.end() - 1);

  if (target_package.is_sdk_prefix()) {
    auto root_parts = split_path(target_package.absolute_path(), fs);
    if (!starts_with(target_parts, root_parts)) return "";
    std::vector<std::string> segments;
    if (!to_segments(target_parts, root_parts.size(), &segments)) return "";
    // The core library is imported implicitly.
    if (segments[0] == "core") return "";
    // The package of the importing library might use the first segment as
    // prefix for a different package.
    if (!package_lock.resolve_prefix(from_package, segments[0]).is_sdk_prefix()) return "";
    shorten(&segments, target_directory_parts, fs);
    return join_segments(segments);
  }

  if (from_package.id() == target_package.id()) {
    // A relative import.
    auto from_parts = split_path(from_path, fs);
    // Drop the file name.
    from_parts.pop_back();
    size_t common = 0;
    while (common < from_parts.size() &&
           common < target_parts.size() - 1 &&
           from_parts[common] == target_parts[common]) {
      common++;
    }
    int dot_outs = static_cast<int>(from_parts.size() - common);
    if (dot_outs > 0) {
      // Relative imports must not leave their package. Use the same check as
      // the compiler does for imports.
      auto fake_path = join_path(from_parts, common, fs) + fs->path_separator() + "fake.toit";
      auto dotted_package = package_lock.package_for(fake_path, fs);
      if (!dotted_package.is_ok() || dotted_package.id() != from_package.id()) return "";
    }
    std::vector<std::string> segments;
    if (!to_segments(target_parts, common, &segments)) return "";
    // One dot for the current directory, and one for each directory up.
    return std::string(1 + dot_outs, '.') + join_segments(segments);
  }

  // The library is in a different package. Find a prefix for it.
  std::string prefix;
  from_package.list_prefixes([&](const std::string& candidate) {
    if (package_lock.resolve_prefix(from_package, candidate).id() != target_package.id()) return;
    // Take the shortest prefix, so that the result is deterministic.
    if (prefix.empty() ||
        candidate.size() < prefix.size() ||
        (candidate.size() == prefix.size() && candidate < prefix)) {
      prefix = candidate;
    }
  });
  if (prefix.empty()) return "";

  auto root_parts = split_path(target_package.absolute_path(), fs);
  if (!starts_with(target_parts, root_parts)) return "";
  std::vector<std::string> segments;
  if (!to_segments(target_parts, root_parts.size(), &segments)) return "";

  // The main library of a package is imported with just the prefix. It has
  // the name of the package. For packages without name, the compiler uses
  // the prefix instead.
  auto name = target_package.name();
  auto main_library = name == Package::NO_NAME ? prefix : IdentifierValidator::canonicalize(name);
  if (segments.size() == 1 && segments[0] == main_library) return prefix;

  shorten(&segments, target_directory_parts, fs);
  return prefix + "." + join_segments(segments);
}

} // namespace toit::compiler
} // namespace toit
