// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The sandbox storage provider (services/sandbox_storage) keeps the data of
// a container in persistent flash. It must give it back to that container
// after a reboot and never to another one.
//
// A group id (the `--gid` the provider learns from the VM) is a counter of
// the current boot in load order: after a reboot with another set or order
// of containers, a container gets the group id another one had before. The
// provider keyed the namespace by it ("gid-N"), so a container B started
// first after a reboot read, could overwrite and clear the data that
// container A wrote under the same group id in the boot before, and A lost
// its own data.
//
// Runs the driver storage-identity-driver.toit in child VMs on one flash
// registry file, each run a boot:
//   boot 1: installs the images A and B (two different programs).
//   boot 2: starts A; A stores a secret.
//   boot 3: starts B, then A. B has the group id A had in boot 2; it must
//     not see A's data. A must find its secret again.
//   boot 4: installing A a second time (the same image: its id is its
//     content id) succeeds and changes nothing: A still finds its data.
//   boot 5: GPIO pin 5 is granted to image A: B, started first with A's
//     group id of boot 2, is denied, A gets it.
//   boot 6: A is uninstalled: its namespace is deleted.
// The children run without address-space randomization (setarch -R), as in
// install-verdict-test.toit.

import expect show *
import system
import .sandbox-util show *

PROGRAM ::= """
import gpio.sandbox as gpio-sandbox
import storage.sandbox as sandbox-storage

ROLE ::= "%s"

main args:
  if args.contains "gpio":
    exception := catch:
      pin := gpio-sandbox.open-pin 5 --output --value=1 --timeout=(Duration --s=5)
      pin.close
    print "\$ROLE pin 5: \$(exception or "granted")"
    return
  bucket := sandbox-storage.open --timeout=(Duration --s=5)
  try:
    keys := bucket.keys
    token := bucket.get "token"
    print "\$ROLE sees: keys=\$keys token=\$token"
    if ROLE == "A" and token == null:
      bucket["token"] = "secret-of-A"
      print "\$ROLE wrote the secret"
    if ROLE == "B":
      bucket["b"] = "data-of-B"
  finally:
    bucket.close
"""

main args:
  run := args[0]
  compiler := args[1]
  sdk := compiler[..compiler.size - "/lib/toit/bin/toit.compile".size]
  toit := "$sdk/bin/toit"
  bits := system.BITS-PER-WORD
  driver := "tests/sandbox/storage-identity-driver.toit"

  with-tmp-directory: | dir |
    environment := {"TOIT_FLASH_REGISTRY_FILE": "$dir/flash.registry"}
    boot := : | arguments/List |
      result := run-process ["setarch", "-R", run, driver] + arguments
          --environment=environment
          --timeout-ms=120_000
      print result.output
      result.output

    image-a := build-image toit compiler dir "a" (PROGRAM.replace "%s" "A") bits
    image-b := build-image toit compiler dir "b" (PROGRAM.replace "%s" "B") bits

    // Boot 1.
    output := boot.call ["install", image-a, image-b]
    id-a := installed-id output image-a
    id-b := installed-id output image-b
    expect-not-equals id-a id-b

    // Boot 2.
    output = boot.call ["run", id-a]
    expect (output.contains "A sees: keys=[] token=null")
    expect (output.contains "A wrote the secret")
    expect (output.contains "exit $id-a: 0")
    gid-a := gid-of output id-a

    // Boot 3: B is started first and gets A's group id of boot 2.
    output = boot.call ["run", id-b, id-a]
    expect-equals gid-a (gid-of output id-b)
    expect (output.contains "exit $id-b: 0")
    expect (output.contains "B sees: keys=[] token=null")
    // A finds its data again after the reboot (and B's key is not there).
    expect (output.contains "A sees: keys=[token] token=secret-of-A")
    expect (output.contains "exit $id-a: 0")

    // Boot 4: the same image again: nothing changes.
    output = boot.call ["install", image-a]
    expect (output.contains "installed $image-a: $id-a")
    output = boot.call ["run", id-a]
    expect (output.contains "A sees: keys=[token] token=secret-of-A")

    // GPIO pin 5 granted to image A: B, started first, has A's group id of
    // boot 2 and is denied.
    output = boot.call ["gpio", id-a, id-b, id-a]
    expect-equals gid-a (gid-of output id-b)
    expect (output.contains "B pin 5: PERMISSION_DENIED")
    expect (output.contains "A pin 5: granted")

    // Boot 6: A is uninstalled; the provider deletes its namespace when it
    // starts (at its first request).
    boot.call ["uninstall", id-a]
    output = boot.call ["run", id-b]
    expect (output.contains "B sees: keys=[b] token=null")
    output = boot.call ["peek", id-a]
    expect (output.contains "stored $id-a: false")
    output = boot.call ["peek", id-b]
    expect (output.contains "stored $id-b: true")
  print "sandbox-storage-identity-test OK"

installed-id output/string image/string -> string:
  return (output.split "installed $image: ")[1][..36]

gid-of output/string id/string -> int:
  return int.parse ((output.split "gid $id: ")[1].split "\n")[0].trim

build-image toit/string compiler/string dir/string name/string source/string bits/int -> string:
  write-file "$dir/$(name).toit" source
  snapshot := "$dir/$(name).snapshot"
  compile-snapshot compiler "$dir/$(name).toit" snapshot --untrusted
  image := "$dir/$(name).image"
  result := run-process [toit, "tool", "snapshot-to-image", "--untrusted", "--format=binary", "-m$bits", "-o", image, snapshot]
  if result.exit-code != 0: throw "snapshot-to-image failed: $result.output"
  return image
