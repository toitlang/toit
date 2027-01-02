// Copyright (C) 2024 Toitware ApS.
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

import host.file
import host.directory
import cli
import cli.cache show Cache
import encoding.json
import encoding.yaml
import lockfile as fs-lock
import system
import fs

import ..constraints
import ..registry
import ..registry.description
import ..pkg
import ..git
import ..semantic-version
import ..solver
import ..utils

import .lock
import .specification

class ProjectConfiguration:
  project-root_/string?
  cwd_/string
  ui_/cli.Ui
  sdk-version/SemanticVersion

  constructor --project-root/string? --cwd/string --.sdk-version --ui/cli.Ui:
    project-root_ = project-root
    cwd_ = cwd
    ui_ = ui

  root -> string:
    return fs.to-absolute (project-root_ ? project-root_ : cwd_)

  specification-file-exists -> bool:
    return file.is-file (Specification.file-name root)

  lock-file-exists -> bool:
    return file.is-file (LockFile.file-name root)

  verify:
    if not project-root_ and not specification-file-exists:
      ui_.abort """
          Command must be executed in project root.
          Run 'toit pkg init' first to create a new application here, or
            run with '--$OPTION-PROJECT-ROOT=.'
          """

class Project:
  config/ProjectConfiguration
  specification/ProjectSpecification? := null
  lock-file/LockFile? := null
  ui_/cli.Ui
  owns-fs-lock_/bool := false
  // The contents of the specification and the lock file, when they were loaded.
  loaded-contents_/List? := null

  static PACKAGES-CACHE ::= ".packages"
  static FS-LOCK ::= ".lock"
  static CONTENTS-JSON ::= "contents.json"
  static README-MD ::= "README.md"

  // Contains the hash of the package. Written once the package is complete.
  static HASH-FILE_ ::= ".toit-git"
  // Tests use this hash for packages that are identified by their version tag.
  static TESTING-HASH_ ::= "deadbeef1234567890abcdef1234567890abcdef"

  /**
  The time after which the lock of another process is considered stale.

  The process that holds the lock can only refresh it when it yields. Unpacking
    a big package on a slow machine takes longer than the 1.5 seconds that are
    the default of the lockfile library.
  */
  static FS-LOCK-STALE-DURATION_ ::= Duration --s=5

  constructor .config/ProjectConfiguration
      --empty-lock-file/bool=false
      --allow-lock-file-mismatch/bool=false
      --ui/cli.Ui:
    ui_ = ui

    load_
    if not lock-file and empty-lock-file:
      lock-file = LockFile specification

    if config.lock-file-exists and not allow-lock-file-mismatch:
      assert: config.specification-file-exists
      // Check that the two files are (mostly) in sync.
      only-in-lock-file := []
      only-in-specification := []
      dependencies := specification.dependencies
      prefixes := lock-file.prefixes
      specification.dependencies.do --keys: | prefix/string |
        if not prefixes.contains prefix:
          only-in-specification.add prefix
      prefixes.do --keys: | prefix/string |
        if not dependencies.contains prefix:
          only-in-lock-file.add prefix

      if not only-in-lock-file.is-empty or not only-in-specification.is-empty:
        if not only-in-lock-file.is-empty:
          ui_.emit --warning "The following prefixes are only in package.lock: $(only-in-lock-file.join ", ")"
        if not only-in-specification.is-empty:
          ui_.emit --warning "The following prefixes are only in package.yaml: $(only-in-specification.join ", ")"
        ui_.abort "The package.yaml file and package.lock file are not in sync."

  /**
  Loads the specification and the lock file.

  Does nothing if they haven't changed since they were loaded the last time.
  */
  load_ -> none:
    read := : | exists/bool path/string | exists ? file.read-contents path : null
    contents := [
      read.call config.specification-file-exists (Specification.file-name root),
      read.call config.lock-file-exists (LockFile.file-name root),
    ]
    if contents == loaded-contents_: return

    if config.lock-file-exists and not config.specification-file-exists:
      ui_.abort "Project has a lock-file, but no specification file."

    if config.specification-file-exists:
      specification = ProjectSpecification.load this --ui=ui_
    else:
      specification = ProjectSpecification.empty this --ui=ui_

    lock-file = config.lock-file-exists ? (LockFile.load specification) : null
    loaded-contents_ = contents

  /**
  Runs the given $block while holding the lock of the package cache.

  All changes to the package files must be done while holding the lock.
  */
  with-package-cache-lock_ [block]:
    assert: not owns-fs-lock_
    ensure-packages-cache-dir_
    // The lock of a process that was killed is never released. Remove it.
    on-stale := : | path/string |
      ui_.emit --warning "Removing stale lock '$path'."
      // Another process might have removed the lock at the same time.
      catch --unwind=(: it != "FILE_NOT_FOUND"): directory.rmdir path
    fs-lock.with-lock packages-fs-lock-path_
        --logger=ui_.logger
        --stale-duration=FS-LOCK-STALE-DURATION_
        --on-stale=on-stale:
      owns-fs-lock_ = true
      try:
        // Another process might have changed the files while we were waiting.
        load_
        token := Object
        block.call token
      finally:
        owns-fs-lock_ = false

  root -> string:
    return config.root

  sdk-version -> SemanticVersion:
    return config.sdk-version

  save -> none:
    specification.save
    lock-file.save

  same-major-version_ version/SemanticVersion -> SemanticVersion:
    // A pre-release is lower than its version. That is, '^2.0.0' doesn't accept '2.0.0-alpha'.
    if not version.pre-releases.is-empty: return version
    // For major 0 the caret only allows patch updates, so keep the minor.
    if version.major == 0: return SemanticVersion --major=0 --minor=version.minor
    return SemanticVersion --major=version.major

  /**
  Install the given $remotes packages with the given $prefixes and $constraints.

  Returns a list of the installed versions.
  */
  install-remote --prefixes/List --remotes/List --constraints/List --registries/Registries -> List:
    with-package-cache-lock_: | fs-lock-token |
      return install-remote_
          --prefixes=prefixes
          --remotes=remotes
          --constraints=constraints
          --registries=registries
          --fs-lock-token=fs-lock-token
    unreachable

  install-remote_ -> List
      --prefixes/List
      --remotes/List
      --constraints/List
      --registries/Registries
      --fs-lock-token/Object:
    assert: prefixes.size == remotes.size
    assert: prefixes.size == constraints.size
    remotes.size.repeat: | i/int |
      prefix/string := prefixes[i]
      remote/Description := remotes[i]
      constraint/Constraint? := constraints[i]
      constraint-str := constraint ? constraints[i].to-string : "^$(same-major-version_ remote.version)"
      check-new-prefix_ prefix
      specification.add-remote-dependency --prefix=prefix --url=remote.url --constraint=constraint-str
    solution := solve-and-download_
        --no-update-everything
        --registries=registries
        --fs-lock-token=fs-lock-token
    specification.update-remote-dependencies solution

    save

    result := []
    remotes.size.repeat: | i/int |
      remote/Description := remotes[i]
      constraint/Constraint? := constraints[i]
      installed-versions/List := solution.packages[remote.url]
      if installed-versions.size == 1:
        result.add installed-versions[0]
      else if constraint:
        installed-versions.do: | version/SemanticVersion |
          if constraint.satisfies version:
            result.add version
            continue.repeat
        unreachable
      else:
        // Find the highest version.
        highest := installed-versions.reduce: | version1/SemanticVersion version2/SemanticVersion |
          version1 > version2 ? version1 : version2
        result.add highest
    return result

  check-new-prefix_ prefix/string -> none:
    if specification.has-package prefix:
      ui_.abort "Project already has a package with prefix '$prefix'."

  install-local prefix/string path/string --registries/Registries -> none:
    with-package-cache-lock_: | fs-lock-token |
      check-new-prefix_ prefix
      specification.add-local-dependency prefix path
      solution := solve-and-download_
          --no-update-everything
          --registries=registries
          --fs-lock-token=fs-lock-token
      specification.update-remote-dependencies solution
      save

  uninstall prefix/string -> none:
    with-package-cache-lock_: | _ |
      specification.remove-dependency prefix
      if lock-file: lock-file.update --remove-prefix=prefix
      save

  update prefixes/List --major/bool=false --registries/Registries -> none:
    if major and prefixes.is-empty:
      ui_.abort "The '--major' flag requires at least one package prefix."

    with-package-cache-lock_: | fs-lock-token |
      update_ prefixes --major=major --registries=registries --fs-lock-token=fs-lock-token

  update_ prefixes/List --major/bool --registries/Registries --fs-lock-token/Object -> none:
    urls-to-update := {}
    major-requests := {:}
    prefixes.do: | selector/string |
      prefix := selector
      requested-major := -1
      if major:
        parsed-selector := parse-package-selector selector --on-error=: | _ |
          ui_.abort "Invalid package selector '$selector'. Expected 'prefix' or 'prefix@major'."
        prefix = parsed-selector.name
        if version := parsed-selector.version:
          parsed-major/int? := int.parse version --if-error=: null
          if parsed-major == null or parsed-major < 0:
            ui_.abort "Invalid package selector '$selector'. Expected 'prefix' or 'prefix@major'."
          requested-major = parsed-major

        if major-requests.contains prefix:
          ui_.abort "Package prefix '$prefix' was specified more than once."
        major-requests[prefix] = requested-major

      dependency/Map? := specification.dependencies.get prefix
      if not dependency:
        ui_.abort "No package with prefix '$prefix'."
      if dependency.contains Specification.PATH-KEY_:
        ui_.abort "Package with prefix '$prefix' is local and cannot be updated."
      urls-to-update.add dependency[Specification.URL-KEY_]

    if major:
      major-requests.do: | prefix/string requested-major/int |
        dependency/Map := specification.dependencies[prefix]
        dependency[Specification.VERSION-KEY_] = requested-major == -1
            ? ">=0.0.0"
            // Not '^N.0.0': for major 0 the caret only allows patch updates.
            // The constraint is replaced with '^<picked>' after solving.
            : ">=$requested-major.0.0,<$(requested-major + 1).0.0"

    solution := solve-and-download_
        --update-everything=prefixes.is-empty
        --urls-to-update=urls-to-update
        --registries=registries
        --fs-lock-token=fs-lock-token

    major-versions := {:}
    if major:
      major-requests.do: | prefix/string _ |
        dependency/Map := specification.dependencies[prefix]
        url/string := dependency[Specification.URL-KEY_]
        constraint := Constraint.parse dependency[Specification.VERSION-KEY_]
        picked-version/SemanticVersion? := null
        solution.packages[url].do: | version/SemanticVersion |
          if constraint.satisfies version and
              (not picked-version or version > picked-version):
            picked-version = version
        assert: picked-version != null
        major-versions[prefix] = picked-version

    specification.update-remote-dependencies solution
    major-versions.do: | prefix/string version/SemanticVersion |
      dependency/Map := specification.dependencies[prefix]
      dependency[Specification.VERSION-KEY_] = "^$version"
    save

  reusable-lock-file_ --recompute/bool -> LockFile?:
    candidate := lock-file
    if recompute or not candidate or candidate.has-local-packages: return null
    // The user, or a merge, might have changed the constraints.
    if not candidate.satisfies-specification: return null
    return candidate

  install --recompute/bool --registries/Registries -> none:
    reusable-lock-file := reusable-lock-file_ --recompute=recompute
    if reusable-lock-file and reusable-lock-file.is-downloaded: return

    with-package-cache-lock_: | fs-lock-token |
      // The lock file might have changed while we were waiting.
      reusable-lock-file = reusable-lock-file_ --recompute=recompute
      if reusable-lock-file:
        reusable-lock-file.install --fs-lock-token=fs-lock-token
        return

      solution := solve-and-download_
          --no-update-everything
          --registries=registries
          --fs-lock-token=fs-lock-token
      specification.update-remote-dependencies solution
      save

  clean-dir_ path/string to-keep/Map -> none:
    stream := directory.DirectoryStream path
    try:
      to-delete := []
      while name := stream.next:
        child := "$path/$name"
        to-keep-entry := to-keep.get name
        if not to-keep-entry:
          to-delete.add name
        else if not to-keep-entry.is-empty:  // An entry map indicates a leaf.
          if not file.is-directory child:
            ui_.abort "Expected '$child' to be a directory, but it is a file."
          clean-dir_ child to-keep-entry
      to-delete.do: | name/string |
        directory.rmdir --recursive --force "$path/$name"
    finally:
      stream.close

  clean -> none:
    with-package-cache-lock_: | fs-lock-token |
      clean_ --fs-lock-token=fs-lock-token

  clean_ --fs-lock-token/Object -> none:
    contents := cached-repository-contents_
    repository-packages := lock-file.repository-packages

    to-keep-paths := []
    new-contents := {:}
    repository-packages.do: | package/RepositoryPackage |
      url := package.url
      entry := contents.get url
      version/string := package.version.to-string
      if not entry or not entry.contains version:
        ui_.abort "The 'package.lock' and 'contents.json' files are out of sync."
      relative-dir := entry[version]
      (new-contents.get url --init=:{:})[version] = relative-dir
      to-keep-paths.add relative-dir

    // Write the new contents.
    // Even if we fail to delete some directory, this information should still be valid.
    write-cached-repository-contents_ new-contents --fs-lock-token=fs-lock-token

    to-keep := {:}
    to-keep-paths.do: | path/string |
      segments := fs.split path
      parent := to-keep
      segments.do: | segment/string |
        parent = parent.get segment --init=(: {:})
    to-keep[README-MD] = {:}
    to-keep[CONTENTS-JSON] = {:}
    to-keep[FS-LOCK] = {:}

    clean-dir_ "$packages-cache-dir" to-keep

  packages-cache-dir -> string:
    return "$config.root/$PACKAGES-CACHE"

  packages-fs-lock-path_ -> string:
    return "$config.root/$PACKAGES-CACHE/$FS-LOCK"

  ensure-packages-cache-dir_ -> none:
    dir := packages-cache-dir
    if file.is-directory dir: return
    if file.stat dir:
      ui_.abort "Expected '$dir' to be a directory, but it is a file."
    directory.mkdir --recursive dir
    readme-path := fs.join dir README-MD
    file.write-contents --path=readme-path """
    # Package Cache Directory

    This directory contains Toit packages that have been downloaded by
    the Toit package management system.

    Generally, the package manager is able to download these packages again.
    It is thus safe to remove this directory.
    """

  /**
  Solves the dependencies of the project.

  If $update-everything is true, doesn't take the lock-file into account, and
    updates all dependencies. Otherwise, uses the lock-file to avoid unnecessary
    changes.

  Downloads all packages.

  Updates the lock-file with the solution, but does not save it.
  */
  solve-and-download_ -> Solution
      --update-everything/bool
      --urls-to-update/Set={}
      --registries/Registries
      --fs-lock-token/Object:
    dependencies := specification.collect-registry-dependencies
    min-sdk := specification.compute-min-sdk-version
    solver := Solver registries --sdk-version=sdk-version --ui=ui_
    if not update-everything and lock-file:
      lock-file.packages.do: | package/Package |
        if package is RepositoryPackage:
          repository-package := package as RepositoryPackage
          if urls-to-update.contains repository-package.url: continue.do
          solver.set-preferred repository-package.url repository-package.version
    solution := solver.solve dependencies --min-sdk-version=min-sdk
    if not solution:
      ui_.abort "Unable to resolve dependencies"
    ensure-downloaded_
        --solution=solution
        --registries=registries
        --fs-lock-token=fs-lock-token
    builder := LockFileBuilder --solution=solution --project=this --ui=ui_
    lock-file = builder.build --registries=registries
    return solution

  ensure-downloaded_ -> none
      --solution/Solution
      --registries/Registries
      --fs-lock-token/Object:
    cached-contents := cached-repository-contents_
    solution.packages.do: | url/string versions/List |
      versions.do:
        cached-contents = ensure-downloaded url it
            --cached-contents=cached-contents
            --registries=registries
            --fs-lock-token=fs-lock-token

  /** The directory within the cache where the given package is cached. */
  relative-cached-repository-dir_ url/string version/SemanticVersion -> string:
    url = url.trim --left "http://"
    url = url.trim --left "https://"
    return escape-path "$url/$version"

  /** The full path of the directory within the cache where the given package is cached. */
  cached-repository-dir_ url/string version/SemanticVersion -> string:
    return "$packages-cache-dir/$(relative-cached-repository-dir_ url version)"

  cached-repository-contents_ -> Map:
    contents-path := "$packages-cache-dir/$CONTENTS-JSON"
    if not file.is-file contents-path:
      return {:}
    // The file is only a cache. If it was damaged by a crash, or if another
    // process is just replacing it, then the packages are looked up again while
    // holding the lock. This doesn't download them again.
    catch:
      contents := json.decode (file.read-contents contents-path)
      if contents is Map: return contents
    ui_.emit --verbose "Ignoring invalid '$contents-path'."
    return {:}

  write-cached-repository-contents_ contents/Map --fs-lock-token/Object -> none:
    contents-path := "$packages-cache-dir/$CONTENTS-JSON"
    // Other processes read the file without taking the lock.
    replace-file contents-path (json.encode contents)

  is-downloaded url/string version/SemanticVersion --hash/string -> bool:
    // TODO(floitsch): don't read the contents every time.
    return is-in-cache_ url version --contents=cached-repository-contents_ --hash=hash

  /**
  Whether the given $contents of the cache contain the package with the given $hash.
  */
  is-in-cache_ url/string version/SemanticVersion --contents/Map --hash/string -> bool:
    versions/Map? := contents.get url
    relative-dir/string? := versions and versions.get version.to-string
    if not relative-dir: return false
    return is-complete-package_ "$packages-cache-dir/$relative-dir" --hash=hash

  /**
  Whether the directory $dir contains a complete package with the given $hash.

  The hash of a version normally never changes. However, a developer might have
    moved the tag, or the version was published again.
  */
  static is-complete-package_ dir/string --hash/string -> bool:
    hash-path := "$dir/$HASH-FILE_"
    if not file.is-file hash-path: return false
    if hash == TESTING-HASH_: return true
    return (file.read-contents hash-path).to-string.trim == hash

  ensure-downloaded url/string version/SemanticVersion -> Map
      --cached-contents/Map?=null
      --registries/Registries
      --fs-lock-token/Object:
    description := registries.retrieve-description url version
    hash := description.ref-hash
    return ensure-downloaded url version
      --cached-contents=cached-contents
      --hash=hash
      --fs-lock-token=fs-lock-token

  ensure-downloaded url/string version/SemanticVersion -> Map
      --cached-contents/Map?=null
      --hash/string
      --fs-lock-token/Object:
    e := catch:
      return ensure-downloaded_ url version
          --cached-contents=cached-contents
          --hash=hash
          --fs-lock-token=fs-lock-token
    ui_.abort "Failed to download package '$url@$version': $e"
    unreachable

  ensure-downloaded_ url/string version/SemanticVersion -> Map
      --cached-contents/Map?
      --hash/string
      --fs-lock-token/Object:
    if not cached-contents: cached-contents = cached-repository-contents_
    version-string := version.to-string
    if is-in-cache_ url version --contents=cached-contents --hash=hash: return cached-contents
    cached-repository-dir := cached-repository-dir_ url version
    relative-dir := relative-cached-repository-dir_ url version
    assert: cached-repository-dir.ends-with relative-dir
    if not is-complete-package_ cached-repository-dir --hash=hash:
      // Replace the testing hash with the hash of the version tag.
      if hash == TESTING-HASH_:
        // Use the version instead.
        version-tag := "refs/tags/v$version"
        repository := Repository url
        version-hash := repository.refs.get "refs/tags/v$version"
        if not version-hash:
          throw "Tag v$version not found for package '$url'"
        hash = version-hash
      download_ url version
          --destination=cached-repository-dir
          --hash=hash
          --fs-lock-token=fs-lock-token
      file.write-contents hash --path="$cached-repository-dir/$HASH-FILE_"
      make-files-read-only_ cached-repository-dir
    (cached-contents.get url --init=:{:})[version-string] = relative-dir
    write-cached-repository-contents_ cached-contents --fs-lock-token=fs-lock-token
    return cached-contents

  download_  -> none
      url/string
      version/SemanticVersion
      --destination/string
      --hash/string
      --fs-lock-token/Object:
    ui_.emit --verbose "Downloading package $url@$version."
    ensure-packages-cache-dir_
    repository := Repository url
    pack := repository.clone hash
    // The files of an interrupted download can be incomplete, and the ones of
    // another hash can be different. They must not be used.
    // Only delete them once we have the replacement.
    if file.is-directory destination:
      directory.rmdir --recursive --force destination
    directory.mkdir --recursive destination
    pack.expand destination

  load-package-specification url/string version/SemanticVersion -> ExternalSpecification:
    cached-repository-dir := cached-repository-dir_ url version
    e := catch:
      return ExternalSpecification --dir=(fs.to-absolute cached-repository-dir) --ui=ui_
    if e:
      ui_.abort "Failed to load package specification for '$url@$version': $e"
    unreachable

  load-local-specification path/string -> ExternalSpecification:
    dir := (fs.is-absolute path) ? path : fs.to-absolute (fs.join root path)
    return ExternalSpecification --dir=dir --ui=ui_

  hash-for --url/string --version/SemanticVersion --registries/Registries -> string?:
    description := registries.retrieve-description url version
    return description.ref-hash
