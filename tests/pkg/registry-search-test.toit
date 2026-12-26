// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import cli.test show TestUi
import expect show *

import ...tools.pkg.file-system-view
import ...tools.pkg.registry as reg
import ...tools.pkg.registry.description
import ...tools.pkg.semantic-version

main:
  test-case
  test-multiple-registries
  test-ambiguous
  test-full-match

test-case:
  // The owner of the package or its repository changed the case of the URL.
  registries := make-registries [
    [
      make-pkg "sensor" "github.com/Owner/Sensor" "1.0.0",
      make-pkg "sensor" "github.com/Owner/Sensor" "1.1.0",
      make-pkg "sensor" "github.com/owner/sensor" "1.2.0",
      make-pkg "sensor" "github.com/owner/sensor" "1.10.0",
    ]
  ]
  expect-found registries "sensor" "github.com/owner/sensor" "1.10.0"
  // If the URL is given, it must still be possible to get the other package.
  expect-found registries "github.com/Owner/Sensor" "github.com/Owner/Sensor" "1.1.0"
  expect-found registries "Owner/Sensor" "github.com/Owner/Sensor" "1.1.0"

test-multiple-registries:
  old := make-pkg "sensor" "github.com/owner/sensor" "1.0.0"
  new := make-pkg "sensor" "github.com/owner/sensor" "1.1.0"
  // The order of the registries doesn't matter.
  [[[old], [new]], [[new], [old]]].do: | contents/List |
    registries := make-registries contents
    expect-found registries "sensor" "github.com/owner/sensor" "1.1.0"
    expect-found registries "github.com/owner/sensor" "github.com/owner/sensor" "1.1.0"

test-ambiguous:
  registries := make-registries [
    [
      make-pkg "sensor" "github.com/owner/sensor" "1.0.0",
      make-pkg "sensor" "github.com/other/sensor" "1.0.0",
    ]
  ]
  candidates/List? := null
  exception := catch:
    registries.search "sensor"
        --if-absent=: unreachable
        --if-ambiguous=: | urls/List |
          candidates = urls
          throw "AMBIGUOUS"
  expect-equals "AMBIGUOUS" exception
  expect-equals ["github.com/other/sensor", "github.com/owner/sensor"] candidates.sort
  expect-found registries "other/sensor" "github.com/other/sensor" "1.0.0"

test-full-match:
  registries := make-registries [
    [
      make-pkg "sensor" "example.com/github.com/owner/sensor" "2.0.0",
      make-pkg "sensor" "github.com/owner/sensor" "1.0.0",
    ]
  ]
  expect-found registries "github.com/owner/sensor" "github.com/owner/sensor" "1.0.0"

expect-found registries/reg.Registries search-string/string url/string version/string:
  description/Description := registries.search search-string
      --if-absent=: throw "NOT-FOUND"
      --if-ambiguous=: throw "AMBIGUOUS"
  expect-equals url description.url
  expect-equals version description.version.stringify

make-pkg name/string url/string version/string -> Description:
  return Description.for-testing_
      --name=name
      --url=url
      --version=SemanticVersion.parse version
      --ui=TestUi

class TestRegistry extends reg.Registry:
  constructor name/string descriptions/List:
    super.filled name descriptions --ui=TestUi

  type -> string: return "test"
  content -> FileSystemView: unreachable
  to-map -> Map: unreachable
  sync --clear-cache/bool: // Do nothing.
  is-cached -> bool: return true
  to-string -> string: return name

make-registries contents/List -> reg.Registries:
  registries := {:}
  contents.do: | descriptions/List |
    name := "registry-$registries.size"
    registries[name] = TestRegistry name descriptions
  return reg.Registries.filled registries --ui=TestUi --no-auto-sync
