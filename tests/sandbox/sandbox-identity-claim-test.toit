// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The author of an untrusted image writes its bytes, including the image id
// in the header. The capability services key stored data and grants by the
// image's identity (`containers.identity-of`), so an image must not get
// another image's identity by copying parts of it.
//
// A. Claiming an id: the hostile image H1 (another program) carries the id
//   of the victim V, which a GPIO configuration grants pin 5 and which is
//   not installed (yet). The image id was bytes its author wrote: H1 got
//   pin 5, and installing V afterwards failed with ALREADY_INSTALLED. The
//   system now refuses an untrusted image whose id is not its content id
//   (INVALID_IMAGE_ID).
//
// B. Same program, other assets (now refused at the install as in A; the
//   install stamp covers the assets too): the image V is the program P
//   with the assets {"role": "victim"}; it stores a secret. V is uninstalled. The image H2
//   is the same program P with the assets {"role": "attack"} and V's id
//   written into its header; it is installed at V's old offset. The install
//   stamp covered the id, the offset and the program pages but not the
//   assets, so H2 got V's stamp and V's stored data: a program that reads
//   its configuration (a server, a role) from its assets ran with the
//   attacker's configuration on the victim's data.
//
// E. An image installed trusted keeps the id its installer wrote, unchecked:
//   H1 with V's id, installed trusted, started sandboxed, got V's pin. A
//   sandbox from an image whose id the system didn't check (the header
//   flag the system sets at an untrusted commit) gets no grants and no
//   storage; an installer can't set that flag.
//
// S. The stamp where two images can still have one id: a trusted installer
//   installs H2 (V's id in its header, not checked on that path) at V's old
//   offset and runs it. It gets another stamp (the stamp covers the
//   assets), so not V's stored data. (Part B no longer reaches the stamp:
//   H2 is refused at the install.)
//
// Runs the driver storage-identity-driver.toit in child VMs, each run a
// boot on a flash registry file, without address-space randomization
// (setarch -R), as sandbox-storage-identity-test.toit.

import crypto.sha256 show Sha256
import expect show *
import host.file
import system
import .sandbox-util show *

PROGRAM-H1 ::= PROGRAM-P.replace "role := \"none\"" "role := \"hostile-1\"\n  catch: role = role"

PROGRAM-P ::= """
import gpio.sandbox as gpio-sandbox
import storage.sandbox as sandbox-storage
import system.assets

main args:
  role := "none"
  catch: role = (assets.decode.get "role").to-string
  if args.contains "gpio":
    exception := catch:
      pin := gpio-sandbox.open-pin 5 --output --value=1 --timeout=(Duration --s=5)
      pin.close
    print "\$role pin 5: \$(exception or "granted")"
    sleep --ms=400
    return
  bucket := sandbox-storage.open --timeout=(Duration --s=5)
  token := bucket.get "token"
  print "\$role sees: token=\$token"
  if role == "victim" and token == null:
    bucket["token"] = "secret-of-victim"
    print "\$role wrote the secret"
  bucket.close
  // Still running when the driver asks for its identity.
  sleep --ms=400
"""

main args:
  run := args[0]
  compiler := args[1]
  sdk := compiler[..compiler.size - "/lib/toit/bin/toit.compile".size]
  toit := "$sdk/bin/toit"
  bits := system.BITS-PER-WORD
  driver := "tests/sandbox/storage-identity-driver.toit"

  with-tmp-directory: | dir |
    boot := : | registry/string arguments/List |
      result := run-process ["setarch", "-R", run, driver] + arguments
          --environment={"TOIT_FLASH_REGISTRY_FILE": "$dir/$registry"}
          --timeout-ms=120_000
      print "--- boot ($registry) $arguments"
      print result.output
      result.output

    assets-victim := make-assets toit dir "victim"
    assets-attack := make-assets toit dir "attack"
    image-v := build-image toit compiler dir "v" PROGRAM-P bits --assets=assets-victim
    image-h2 := build-image toit compiler dir "h2" PROGRAM-P bits --assets=assets-attack
    image-h1 := build-image toit compiler dir "h1" PROGRAM-H1 bits

    // The ids as built: installed once on a scratch registry.
    output := boot.call "scratch.registry" ["install", image-v, image-h2, image-h1]
    id-v := installed-id output image-v
    id-h2 := installed-id output image-h2
    id-h1 := installed-id output image-h1
    expect-not-equals id-v id-h2
    expect-not-equals id-v id-h1

    // A. H1 with V's id is refused; V installs; H1 as built doesn't get V's
    // pin.
    patched-h1 := patch-id image-h1 id-h1 id-v
    output = boot.call "a.registry" ["install", patched-h1]
    expect (output.contains "install failed $patched-h1: INVALID_IMAGE_ID")
    output = boot.call "a.registry" ["install", image-v, image-h1]
    expect (output.contains "installed $image-v: $id-v")
    expect (output.contains "installed $image-h1: $id-h1")
    output = boot.call "a.registry" ["gpio", id-v, id-h1, id-v]
    expect (output.contains "hostile-1 pin 5: PERMISSION_DENIED")
    expect (output.contains "victim pin 5: granted")

    // An image installed by a trusted installer keeps its id (it isn't
    // checked): another untrusted image with that id is still refused.
    output = boot.call "c.registry" ["install-trusted", patched-h1]
    expect (output.contains "installed $patched-h1: $id-v")
    output = boot.call "c.registry" ["install", image-v]
    expect (output.contains "install failed $image-v: ALREADY_INSTALLED")

    // The writer's whole content digest, which an installer compares with
    // that of the reviewed file: the SHA-256 of the file with the id's
    // bytes zeroed, the id its first 16 bytes.
    output = boot.call "d.registry" ["install-digest", image-v]
    expected-digest := content-digest (file.read-contents image-v)
    expect (output.contains "digest $image-v: $(hex expected-digest)")
    expect (output.contains "installed $image-v: $id-v")
    expect-equals (uuid-bytes id-v) expected-digest[..16]

    // E. H1 with V's id, installed trusted (also with the checked flag
    // among its installer's flags), run sandboxed: no pin, no storage.
    ["install-trusted", "install-flagged"].do: | install/string |
      output = boot.call "e.registry" [install, patched-h1]
      expect (output.contains "installed $patched-h1: $id-v")
      output = boot.call "e.registry" ["gpio", id-v, id-v]
      expect (output.contains "hostile-1 pin 5: PERMISSION_DENIED")
      output = boot.call "e.registry" ["run", id-v]
      expect-not (output.contains "hostile-1 sees")
      // In the sandbox's stack trace (printed in base64).
      expect ((with-traces output).contains "PERMISSION_DENIED")
      boot.call "e.registry" ["uninstall", id-v]

    // The hostile author writes V's id into H2's header.
    patched-h2 := patch-id image-h2 id-h2 id-v

    output = boot.call "b.registry" ["install", image-v]
    output = boot.call "b.registry" ["run", id-v]
    expect (output.contains "victim wrote the secret")
    stamp-v := stamp-of output id-v
    boot.call "b.registry" ["uninstall", id-v]
    output = boot.call "b.registry" ["install", patched-h2]
    if output.contains "installed $patched-h2: $id-v":
      output = boot.call "b.registry" ["run", id-v]
      expect-not-equals stamp-v (stamp-of output id-v)
      expect (output.contains "attack sees: token=null")
      // The control: V installed again lands at the same offset (it gets
      // its old stamp), so H2 was installed there too.
      boot.call "b.registry" ["uninstall", id-v]
      boot.call "b.registry" ["install", image-v]
      output = boot.call "b.registry" ["run", id-v]
      expect-equals stamp-v (stamp-of output id-v)
    else:
      // Refused at the install (an untrusted image's id is its content
      // id): H2 can't run under V's id at all.
      expect (output.contains "install failed $patched-h2: INVALID_IMAGE_ID")
    expect-not (output.contains "secret-of-victim")

    // S. The same through the trusted install path, run trusted.
    output = boot.call "s.registry" ["install", image-v]
    offset-v := header-offset "$dir/s.registry" id-v
    output = boot.call "s.registry" ["run", id-v]
    expect (output.contains "victim wrote the secret")
    stamp-v = stamp-of output id-v
    boot.call "s.registry" ["uninstall", id-v]
    // The registry picks a random suitable hole (V's old place or the
    // space after the provider's bucket): installed again until H2 is at
    // V's old offset.
    attempts := 0
    while true:
      output = boot.call "s.registry" ["install-trusted", patched-h2]
      expect (output.contains "installed $patched-h2: $id-v")
      if (header-offset "$dir/s.registry" id-v) == offset-v: break
      expect ++attempts < 20
      boot.call "s.registry" ["uninstall", id-v]
    output = boot.call "s.registry" ["run-trusted", id-v]
    expect-not-equals stamp-v (stamp-of output id-v)
    expect (output.contains "attack sees: token=null")
    expect-not (output.contains "secret-of-victim")
  print "sandbox-identity-claim-test OK"

installed-id output/string image/string -> string:
  return (output.split "installed $image: ")[1][..36]

stamp-of output/string id/string -> string:
  return ((output.split "stamp $id: ")[1].split "\n")[0].trim

/**
The offset of the allocation whose header holds the image id $id in the
  flash registry file $path (a header starts a flash page; the id follows
  the marker and the checksum).
*/
header-offset path/string id/string -> int:
  bytes := file.read-contents path
  needle := uuid-bytes id
  for page := 0; page + 4096 <= bytes.size; page += 4096:
    if bytes[page..page + 4] == #[0xce, 0xfa, 0xad, 0xde] and bytes[page + 8..page + 24] == needle:
      return page
  throw "no allocation with id $id"

content-digest bytes/ByteArray -> ByteArray:
  offset := system.BYTES-PER-WORD + 8
  sha := Sha256
  sha.add bytes 0 offset
  sha.add (ByteArray 16)
  sha.add bytes (offset + 16) bytes.size
  return sha.get

hex bytes/ByteArray -> string:
  return (List bytes.size: "$(%02x bytes[it])").join ""

uuid-bytes id/string -> ByteArray:
  hex := id.replace --all "-" ""
  return ByteArray 16: int.parse hex[it * 2..it * 2 + 2] --radix=16

/** Writes a copy of the image $path with the id $to in place of $from. */
patch-id path/string from/string to/string -> string:
  bytes := file.read-contents path
  needle := uuid-bytes from
  replacement := uuid-bytes to
  count := 0
  for i := 0; i + 16 <= bytes.size; i++:
    if bytes[i..i + 16] == needle:
      bytes.replace i replacement
      count++
  expect count > 0
  out := "$(path).patched"
  file.write-contents bytes --path=out
  return out

make-assets toit/string dir/string role/string -> string:
  path := "$dir/$(role).assets"
  value := "$dir/$(role).txt"
  write-file value role
  r := run-process [toit, "tool", "assets", "-e", path, "create"]
  if r.exit-code != 0: throw "assets create failed: $r.output"
  r = run-process [toit, "tool", "assets", "-e", path, "add", "role", value]
  if r.exit-code != 0: throw "assets add failed: $r.output"
  return path

build-image toit/string compiler/string dir/string name/string source/string bits/int --assets/string?=null -> string:
  write-file "$dir/$(name).toit" source
  snapshot := "$dir/$(name).snapshot"
  compile-snapshot compiler "$dir/$(name).toit" snapshot --untrusted
  image := "$dir/$(name).image"
  command := [toit, "tool", "snapshot-to-image", "--untrusted", "--format=binary", "-m$bits", "-o", image]
  if assets: command += ["--assets", assets]
  result := run-process command + [snapshot]
  if result.exit-code != 0: throw "snapshot-to-image failed: $result.output"
  return image
