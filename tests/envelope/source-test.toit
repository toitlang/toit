// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ar
import encoding.json
import expect show *
import fs
import host.directory
import host.file
import host.pipe
import .util show EnvelopeTest with-test

/**
Tests installing containers from source. The envelope keeps the sources,
  unless they are stripped, so they can be combined with the system program.
*/

main args:
  with-test args: | test/EnvelopeTest |
    source := "$test.tmp-dir/hello.toit"
    file.write-contents --path=source """
      main: print "hello from source"
      """
    // The containers run different programs, so they have different ids.
    stripped-source := "$test.tmp-dir/stripped.toit"
    file.write-contents --path=stripped-source """
      main: print "hello from stripped"
      """
    test.firmware ["container", "install", "hello", source]
    test.firmware ["container", "install", "stripped", stripped-source, "--strip-sources"]
    containers := list-containers test
    expect-equals true containers["hello"]["source"]
    expect-not (containers["stripped"].contains "source")

    // Without --combine, the containers run their snapshots.
    test.extract-to-dir --dir-path=test.tmp-dir
    output := test.backticks "$test.tmp-dir/ota0"
    expect (output.contains "hello from source")
    expect (output.contains "hello from stripped")

    // With --combine, the container that has its sources runs from the
    // system program, which has an image of its own. The stripped container
    // still runs its snapshot.
    combined-dir := "$test.tmp-dir/combined"
    test.extract-to-dir --dir-path=combined-dir --flags=["--combine"]
    startup-images := directory-entries "$combined-dir/ota0/startup-images"
    expect-equals 2 startup-images.size
    expect (startup-images.contains "system")
    output = test.backticks "$combined-dir/ota0"
    expect (output.contains "hello from source")
    expect (output.contains "hello from stripped")

    // This envelope doesn't have native support.
    expect-equals 1 (test.firmware --allow-fail ["extract", "--native", "--format", "tar", "-o", "$test.tmp-dir/x"])

    test-paths test
    test-stale-sources test

    // Uninstalling drops the sources.
    test.firmware ["container", "uninstall", "hello"]
    containers = list-containers test
    expect-not (containers.contains "hello")
    expect-equals 0 (test.firmware --allow-fail ["container", "install", "hello", source, "--strip-sources"])

/**
Tests that the envelope doesn't have the paths of the machine that installed
  a program, neither in its sources nor in the source map of its snapshot,
  and that the snapshot is the one 'toit compile --snapshot -O2' makes.
*/
test-paths test/EnvelopeTest:
  project := "$test.tmp-dir/my-app"
  directory.mkdir --recursive "$project/src"
  // The lock files in the envelope only keep the packages that are used.
  greeter := "$test.tmp-dir/greeter"
  directory.mkdir --recursive "$greeter/src"
  file.write-contents --path="$greeter/package.yaml" "name: greeter"
  file.write-contents --path="$greeter/src/greeter.toit" """
    GREETING ::= "hello from my-app"
    """
  file.write-contents --path="$project/package.yaml" """
    dependencies:
      greeter:
        path: ../greeter
    """
  file.write-contents --path="$project/package.lock" """
    prefixes:
      greeter: greeter
    packages:
      greeter:
        path: ../greeter
        name: greeter
    """
  file.write-contents --path="$project/src/util.toit" """
    import greeter
    greet: print greeter.GREETING
    """
  source := "$project/src/main.toit"
  file.write-contents --path=source """
    import .util
    main: greet
    """
  test.firmware ["container", "install", "my-app", source]
  test.firmware ["container", "install", "-o", "$test.tmp-dir/stripped.envelope", "my-app", source, "--strip-sources"]

  sdk := fs.dirname (fs.dirname (fs.to-absolute test.toit-bin))
  [test.envelope, "$test.tmp-dir/stripped.envelope"].do: | path/string |
    content := (file.read-contents path).to-string-non-throwing
    expect-not (content.contains test.tmp-dir)
    expect-not (content.contains (fs.to-slash test.tmp-dir))
    expect-not (content.contains sdk)
  expect ((file.read-contents test.envelope).to-string-non-throwing.contains "/my-app/src/main.toit")

  installed := "$test.tmp-dir/installed.snapshot"
  test.firmware ["container", "extract", "my-app", "--part", "image", "-o", installed]
  compiled := "$test.tmp-dir/compiled.snapshot"
  exit-code := pipe.run-program [test.toit-bin, "compile", "--snapshot", "-O2", "-o", compiled, source]
  expect-equals 0 exit-code
  expect-equals (snapshot-uuid compiled) (snapshot-uuid installed)

/**
Tests that sources aren't used when the container was replaced by a version of
  the firmware tool that doesn't know about them.
*/
test-stale-sources test/EnvelopeTest:
  snapshot := "$test.tmp-dir/other.snapshot"
  test.compile --path=snapshot --source="""
    main: print "hello from other"
    """
  stale := "$test.tmp-dir/stale.envelope"
  writer-stream := file.Stream.for-write stale
  writer := ar.ArWriter writer-stream.out
  reader := ar.ArReader.from-bytes (file.read-contents test.envelope)
  while entry := reader.next:
    writer.add entry.name (entry.name == "hello" ? (file.read-contents snapshot) : entry.content)
  writer-stream.close
  json-path := "$test.tmp-dir/stale.json"
  exit-code := pipe.run-program [test.toit-bin, "tool", "firmware", "-e", stale, "container", "list", "-o", json-path]
  expect-equals 0 exit-code
  containers := json.decode (file.read-contents json-path)
  expect-not (containers["hello"].contains "source")
  expect (containers["my-app"].contains "source")

snapshot-uuid path/string -> ByteArray:
  reader := ar.ArReader.from-bytes (file.read-contents path)
  while entry := reader.next:
    if entry.name == "uuid": return entry.content
  throw "No uuid in $path"

directory-entries path/string -> List:
  result := []
  stream := directory.DirectoryStream path
  try:
    while name := stream.next: result.add name
  finally:
    stream.close
  return result

list-containers test/EnvelopeTest -> Map:
  path := "$test.tmp-dir/containers.json"
  test.firmware ["container", "list", "-o", path]
  return json.decode (file.read-contents path)
