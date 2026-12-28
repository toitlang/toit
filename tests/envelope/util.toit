// Copyright (C) 2020 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import fs
import host.file
import host.directory
import host.pipe
import host.os
import system
import tar

with-test arguments/List [block]:
  test := EnvelopeTest arguments
  try:
    block.call test
  finally:
    test.close

class EnvelopeTest:
  original-envelope/string
  toit-bin/string
  envelope/string
  tmp-dir/string
  word-size/int

  constructor arguments/List:
    toit-bin = arguments[0]
    original-envelope = arguments[1]
    word-size = int.parse arguments[2]

    tmp-dir = directory.mkdtemp "/tmp/envelope-test-"
    // The firmware tool saves the snapshots that stack traces are decoded with.
    os.env["XDG_STATE_HOME"] = "$tmp-dir/state"
    envelope = "$tmp-dir/firmware.envelope"
    file.copy --source=original-envelope --target=envelope

  close -> none:
    directory.rmdir --recursive tmp-dir

  compile --path/string --source/string -> none:
    tmp-toit-path := "$tmp-dir/__tmp__.toit"
    file.write-contents --path=tmp-toit-path source
    compile --path=path --source-path=tmp-toit-path

  compile --path/string --source-path/string -> none:
    run-program_ [toit-bin, "compile", "--snapshot", "--output", path, absolute-path_ source-path]

  // Relative paths are relative to the test.
  absolute-path_ path/string -> string:
    return fs.is-relative path ? (fs.join (fs.dirname system.program-path) path) : path

  install --name/string --snapshot-path/string --boot/bool=true --assets/Map?=null -> none:
    trigger := boot ? "boot" : "none"
    cmd := [
      toit-bin, "tool", "firmware",
      "-e", envelope,
      "container", "install", name, snapshot-path,
      "--trigger", trigger,
    ]
    if assets:
      tmp-assets-path := "$tmp-dir/__tmp__.assets"
      run-program_ [toit-bin, "tool", "assets", "create", "--assets", tmp-assets-path]
      assets.do: | name value |
        tmp-asset-path := "$tmp-dir/$(name).asset"
        file.write-contents --path=tmp-asset-path value
        run-program_ [toit-bin, "tool", "assets", "add", "--assets", tmp-assets-path, name, tmp-asset-path]
      cmd.add-all ["--assets", tmp-assets-path]
    run-program_ cmd

  install --name/string --source/string --boot/bool=true -> none:
    tmp-source-path := "$tmp-dir/__tmp__.toit"
    file.write-contents --path=tmp-source-path source
    install --name=name --source-path=tmp-source-path --boot=boot

  /**
  Installs the program in the $source-path.

  If $keep-source is true, then the envelope gets the sources, so the container
    can be combined with the system program.
  */
  install --name/string --source-path/string --boot/bool=true --assets/Map?=null --keep-source/bool=false -> none:
    if keep-source:
      install --name=name --snapshot-path=(absolute-path_ source-path) --boot=boot --assets=assets
      return
    tmp-snapshot-path := "$tmp-dir/__tmp__.snapshot"
    compile --path=tmp-snapshot-path --source-path=source-path
    install --name=name --snapshot-path=tmp-snapshot-path --boot=boot --assets=assets

  // Runs 'toit tool firmware' with the given arguments on the envelope.
  firmware arguments/List --allow-fail/bool=false -> int:
    return run-program_ [toit-bin, "tool", "firmware", "-e", envelope] + arguments --allow-fail=allow-fail

  extract --path/string --format/string="binary" --config/ByteArray?=null --flags/List=[] -> none:
    cmd := [toit-bin, "tool", "firmware", "-e", envelope, "extract", "--format", format, "-o", path] + flags
    if config:
      tmp-config-path := "$tmp-dir/__tmp__.config"
      file.write-contents --path=tmp-config-path config
      cmd.add_all ["--config", tmp-config-path]
    run-program_ cmd

  extract-to-dir --dir-path/string --config/ByteArray?=null --flags/List=[] -> none:
    directory.mkdir --recursive dir-path
    tmp-extracted := "$tmp-dir/__extracted__"
    extract --path=tmp-extracted --format="tar" --config=config --flags=flags
    run-program_ ["tar", "x", "-f", tmp-extracted, "-C", dir-path]

  build-ota --name/string --source/string --output/string -> none:
    tmp-source-path := "$tmp-dir/__tmp__.toit"
    file.write-contents --path=tmp-source-path source
    build-ota --name=name --source-path=tmp-source-path --output=output

  build-ota --name/string --source-path/string --output/string --combine/bool=false -> none:
    with-test [toit-bin, original-envelope, "$word-size"]: | test-other/EnvelopeTest |
      test-other.install --name=name --source-path=source-path --keep-source=combine
      test-other.extract --path=output --flags=(combine ? ["--combine"] : [])

  backticks ota-active/string --env/Map?=null -> string:
    return backticks --env=env --ota-active=ota-active --ota-inactive="$tmp-dir/__inactive__"

  backticks --ota-active/string --ota-inactive/string --create-inactive/bool=true --env/Map?=null -> string:
    directory.mkdir --recursive ota-inactive
    // TODO(florian): this doesn't work on Windows. Would require an .exe suffix.
    exe := "$ota-active/run-image"
    return backticks_ [exe, ota-active, ota-inactive] --env=env

  run ota-active/string --env/Map?=null --allow-fail/bool=false -> int:
    return run --env=env --ota-active=ota-active --ota-inactive="$tmp-dir/__inactive__" --allow-fail=allow-fail

  run --ota-active/string --ota-inactive/string --create-inactive/bool=true --env/Map?=null --allow-fail/bool=false -> int:
    directory.mkdir --recursive ota-inactive
    // TODO(florian): this doesn't work on Windows. Would require an .exe suffix.
    exe := "$ota-active/run-image"
    return run-program_ [exe, ota-active, ota-inactive] --env=env --allow-fail=allow-fail

  boot-backticks dir/string --env/Map?=null --merge-stderr/bool=false -> string:
    boot_ dir --env=env: | args env |
      if merge-stderr:
        args = [args[0], "-c", "exec \"\$BASH\" \"\$0\" 2>&1", args[1]]
      return backticks_ args --env=env
    unreachable

  boot-run dir/string --env/Map?=null -> none:
    boot_ dir --env=env: | args env |
      run-program_ args --env=env

  boot_ dir/string --env/Map?=null [run] -> none:
    bash := "bash"
    path := "$dir/boot.sh"
    if system.platform == system.PLATFORM-WINDOWS:
      // Running on Windows is tricky...
      // - We want Git's bash and not any other. The path to the git-bash must
      //   be in Windows format.
      // - We provide a shell script as argument. That script must be in Unix
      //   (cygwin) format.
      // Example: `C:/Program Files/Git/usr/bin/bash.exe /tmp/envelope-test-...`.
      path = (backticks_ ["cygpath", "-u", path] --env=null).trim
      program-files-path := os.env.get "ProgramFiles"
      if not program-files-path:
        // This is brittle, as Windows localizes the name of the folder.
        program-files-path = "C:/Program Files"
      bash = "$program-files-path/Git/usr/bin/bash.exe"
    run.call [bash, path] env

  run-program_ args/List --env/Map?=null --allow-fail/bool=false -> int:
    exit-code := pipe.run-program args --environment=env
    if not allow-fail and exit-code != 0:
      throw "Failed to run $(args.join " ") with env $env: $exit-code"
    return exit-code

  backticks_ args/List --env/Map? -> string:
    return pipe.backticks args --environment=env
