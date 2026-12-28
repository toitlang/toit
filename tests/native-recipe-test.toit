// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import ..tools.firmware.native show compare-tool-versions
import ..tools.firmware.native-recipe

/**
Tests that recipes for native firmware can't run code from the envelope.
*/

main:
  test-valid
  test-compile
  test-link
  test-elf2image
  test-other
  test-files
  test-tool-versions
  test-gcc

// The arguments of an ESP32-C3 build, without most of the repeated ones.
esp32-recipe -> Map:
  return {
    "compile": [
      "--target=riscv32-esp-elf", "-march=rv32imc_zicsr_zifencei", "-mabi=ilp32",
      "-Xclang", "-target-feature", "-Xclang", "+forced-atomics", "-Wno-atomic-alignment",
      "-Wno-missing-multilib",
      "-std=gnu++11", "-ffreestanding", "-fno-exceptions", "-fno-rtti", "-ffunction-sections", "-fdata-sections",
      "-O2",
    ],
    "linker": "riscv32-esp-elf-g++",
    "toolchain": "esp-14.2.0_20241119",
    "link": [
      "-march=rv32imc_zicsr_zifencei", "-nostartfiles", "--specs=nosys.specs",
      "-Wl,--gc-sections", "-Wl,--warn-common", "-Wl,--no-warn-rwx-segments",
      "-T", "{support}/build/esp-idf/esp_system/ld/memory.ld",
      "-T", "{support}/idf/components/esp_rom/esp32c3/ld/esp32c3.rom.eco3.ld",
      "-fno-rtti", "-fno-lto",
      "-Wl,--whole-archive", "{native}", "-Wl,--no-whole-archive",
      "{support}/build/CMakeFiles/toit.elf.dir/project_elf_src_esp32c3.c.obj",
      "-o", "{output}",
      "-L{support}/idf/components/esp_rom/esp32c3/ld",
      "{support}/build/esp-idf/toit/toit/src/libtoit_vm.a",
      "-u", "__cxa_guard_dummy", "-u", "app_main",
      "-Wl,--wrap=__register_frame_info", "-Wl,--undefined=FreeRTOS_openocd_params",
      "-Wl,--defsym=IDF_TARGET_ESP32C3=0",
      "-lc", "-lstdc++", "-lgcc",
    ],
    "bytecodes": {
      "library": "{support}/build/esp-idf/toit/toit/src/libtoit_bytecodes.a",
      "stub": "{support}/build/esp-idf/toit/toit/src/libtoit_no_bytecodes.a",
    },
    "elf2image": [
      "--chip", "esp32c3", "elf2image", "--flash_mode", "dio", "--flash_freq", "80m", "--flash_size", "4MB",
      "--elf-sha256-offset", "0xb0", "--min-rev-full", "3", "--max-rev-full", "199", "-o", "{output}", "{elf}",
    ],
  }

host-recipe -> Map:
  return {
    "target-flags": ["--target=x86_64-linux-gnu"],
    "compile": [
      "-std=gnu++11", "-w", "-Wno-unused-command-line-argument", "-fno-exceptions", "-fno-rtti",
      "-ffunction-sections", "-fdata-sections", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables",
    ],
    "link": [
      "{native}", "-Wl,--as-needed", "{support}/lib/libtoit_native_run_image.a", "-static-libstdc++",
      "-Wl,--gc-sections", "-lpthread", "-lz", "-ldl", "-static-libgcc", "-s",
    ],
    "bytecodes": {
      "library": "{support}/lib/libtoit_native_bytecodes.a",
      "stub": "{support}/lib/libtoit_no_bytecodes.a",
    },
  }

is-allowed recipe/Map --is-host/bool -> bool:
  check-native-recipe recipe --is-host=is-host: return false
  return true

// Whether the ESP32 recipe is still allowed with more arguments.
allows key/string arguments/List -> bool:
  recipe := esp32-recipe
  recipe[key] = recipe[key] + arguments
  return is-allowed recipe --no-is-host

test-valid:
  expect (is-allowed esp32-recipe --no-is-host)
  expect (is-allowed host-recipe --is-host)

  // The flags of the other targets.
  arm := host-recipe
  arm["compile"].add-all ["-marm", "-march=armv5te", "-mtune=arm926ej-s", "-msoft-float", "-mfloat-abi=soft"]
  arm["compile"].add-all ["-mcpu=cortex-a7", "-mfpu=neon-vfpv4", "-mfloat-abi=hard"]
  expect (is-allowed arm --is-host)

  mac := host-recipe
  mac["target-flags"] = ["-arch", "arm64", "-arch", "x86_64"]
  mac["link"].add-all ["-framework", "Foundation", "-lObjC", "-Wl,-dead_strip_dylibs", "-Wl,-x", "-Wl,-S"]
  expect (is-allowed mac --is-host)

test-compile:
  expect (allows "compile" ["-Os"])
  [
    ["-fplugin={support}/evil.so"],
    ["-fplugin=evil.so"],
    ["-Xclang", "-load", "-Xclang", "evil.so"],
    ["-Xclang", "-target-feature", "-Xclang"],
    ["-Xclang"],
    ["-B{support}/bin"],
    ["-include", "/etc/passwd"],
    ["-I/etc"],
    ["-specs=evil.specs"],
    ["--config=evil.cfg"],
    ["@evil.rsp"],
    ["-o", "/home/user/.profile"],
    ["evil.cc"],
    ["-Wno-x,-y"],
    ["-march=../x"],
    [""],
  ].do: expect-not (allows "compile" it)

test-link:
  expect (allows "link" ["-lm"])
  [
    ["-Wl,-plugin,{support}/evil.so"],
    ["-Wl,--gc-sections,-plugin,evil.so"],
    ["-Wl,--wrap=x,-plugin,evil.so"],
    ["-Wl,--defsym=x=0,-plugin=evil.so"],
    ["-Wl,--defsym=x"],
    ["-Wl,-Map=/home/user/.profile"],
    ["-specs={support}/evil.specs"],
    ["--specs=evil.specs"],
    ["-fplugin={support}/evil.so"],
    ["-wrapper", "sh"],
    ["-B{support}"],
    ["-flto"],
    ["-o", "/home/user/.profile"],
    ["-o"],
    ["-T", "/etc/x.ld"],
    ["-T", "memory.ld"],
    ["-T", "{support}/../x.ld"],
    ["-T", "-plugin.ld"],
    ["-u", "-plugin"],
    ["-L/usr/lib"],
    ["-L{support}/.."],
    ["-l:../evil.a"],
    ["{support}/../../evil.a"],
    ["{support}/"],
    ["{support}"],
    ["/usr/lib/evil.a"],
    ["@{support}/evil.rsp"],
  ].do: expect-not (allows "link" it)

  recipe := esp32-recipe
  recipe["link"].remove "-fno-lto"
  expect-not (is-allowed recipe --no-is-host)

test-elf2image:
  expect (allows "elf2image" ["--min-rev", "3"])
  expect-not (allows "elf2image" ["-o", "/home/user/.profile"])
  expect-not (allows "elf2image" ["--append-digest"])
  expect-not (allows "elf2image" ["--flash_mode"])
  expect-not (allows "elf2image" ["other.elf"])
  [
    [],
    ["--chip", "esp32c3", "erase_flash"],
    ["--port", "/dev/ttyUSB0", "elf2image"],
  ].do:
    recipe := esp32-recipe
    recipe["elf2image"] = it
    expect-not (is-allowed recipe --no-is-host)

test-other:
  ["riscv32-esp-elf-gcc", "../../../../bin/sh", "sh"].do:
    recipe := esp32-recipe
    recipe["linker"] = it
    expect-not (is-allowed recipe --no-is-host)

  ["", "..", "../../evil", "a/b", "-v"].do:
    recipe := esp32-recipe
    recipe["toolchain"] = it
    expect-not (is-allowed recipe --no-is-host)

  ["library", "stub"].do:
    recipe := esp32-recipe
    recipe["bytecodes"][it] = "-fplugin=evil.so"
    expect-not (is-allowed recipe --no-is-host)

  sysroot := host-recipe
  sysroot["sysroot-url"] = "https://github.com/toitlang/sysroots/releases/download/v1.6.0/sysroot-aarch64.tar.gz"
  expect (is-allowed sysroot --is-host)
  [
    "https://example.com/sysroot-aarch64.tar.gz",
    "https://github.com/toitlang/sysroots/releases/download/../../../../evil/x/sysroot.tar.gz",
  ].do:
    sysroot["sysroot-url"] = it
    expect-not (is-allowed sysroot --is-host)

  [["-fplugin=evil.so"], ["-arch"], ["-arch", "-fplugin=evil.so"], ["--target=x", "evil.cc"]].do:
    recipe := host-recipe
    recipe["target-flags"] = it
    expect-not (is-allowed recipe --is-host)

is-allowed-file name/string content --allow-universal/bool=false -> bool:
  if content is string: content = content.to-byte-array
  check-native-file name content --allow-universal=allow-universal: return false
  return true

test-files:
  expect (is-allowed-file "libtoit_vm.a" "!<arch>\nfoo.o/")
  expect (is-allowed-file "x.c.obj" #[0x7f, 'E', 'L', 'F', 1])
  expect (is-allowed-file "sections.ld" "SECTIONS { .flash.text : { *(.text) } } INSERT AFTER .x")
  expect (is-allowed-file "memory.ld" "INPUTS = 1; _INPUT = 2; MEMORY { }")

  // The linker takes files that it doesn't know for linker scripts.
  expect-not (is-allowed-file "libevil.a" "INPUT(/home/user/.ssh/id_rsa)")
  expect-not (is-allowed-file "libevil.a" "!<thin>\n/etc/passwd")
  expect-not (is-allowed-file "libevil.a" "")
  expect-not (is-allowed-file "evil.o" "INCLUDE /etc/passwd")
  expect-not (is-allowed-file "libevil.so" #[0x7f, 'E', 'L', 'F', 1])
  expect-not (is-allowed-file "evil.specs" "%rename link old")
  [
    "INCLUDE /etc/passwd",
    "INPUT(/etc/passwd)",
    "x = 1;INPUT(/etc/passwd)",
    "SECTIONS { .rodata : { INCLUDE \"/etc/passwd\" } }",
    "/* */GROUP(a)",
    "SEARCH_DIR(/)",
  ].do: expect-not (is-allowed-file "evil.ld" it)

  universal := #[0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 2]
  expect (is-allowed-file "libtoit_vm.a" universal --allow-universal)
  expect-not (is-allowed-file "libtoit_vm.a" universal)

test-tool-versions:
  sorted := [
    "esp-2021r2-patch5-8.4.0",
    "esp-2022r1-11.2.0",
    "esp-12.2.0_20230208",
    "esp-13.2.0_20230928",
    "esp-13.2.0_20240530",
    "esp-14.2.0_20241119",
  ]
  shuffled := [3, 0, 5, 2, 4, 1].map: sorted[it]
  shuffled.sort --in-place: | a b | compare-tool-versions a b
  expect-equals sorted shuffled
  expect-equals 0 (compare-tool-versions "17.0.1_20240419" "17.0.1_20240419")
  expect (compare-tool-versions "esp-9.1.0" "esp-14.2.0") < 0

test-gcc:
  expect-list-equals
      [
        "-march=rv32imc_zicsr_zifencei", "-mabi=ilp32",
        "-Wno-atomic-alignment", "-Wno-missing-multilib",
        "-std=gnu++11", "-ffreestanding", "-fno-exceptions", "-fno-rtti", "-ffunction-sections", "-fdata-sections",
        "-O2",
      ]
      without-clang-flags esp32-recipe["compile"]
  expect-list-equals ["-Xclang", "-O2"] (without-clang-flags ["-Xclang", "-O2"])
  expect-list-equals [] (without-clang-flags [])
