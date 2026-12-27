# Choosing how firmware runs your programs

Firmware normally has your programs as bytecodes, which the interpreter runs.
When you install a program from its source, you can choose something else when
you make the firmware:

- `--combine` compiles your programs together with the system program, so
  they share the code of the libraries. This makes the firmware smaller.
- `--native` compiles your programs and the system program to machine code,
  so they run faster.

The choices work together, and you can make them again each time you flash or
extract firmware. The envelope doesn't change.

## Quick start

```
toit tool firmware -e firmware.envelope container install my-app main.toit
toit tool firmware -e firmware.envelope flash --combine --native --port /dev/ttyUSB0
```

`toit tool firmware extract` takes the same options.

## What to choose

| Options | Good for |
|---|---|
| none | Developing. This is the fastest to build, and works with every envelope. |
| `--combine` | Small firmware. It needs no extra tools. |
| `--combine --native` | Fast programs. |
| `--combine --native --no-interpreter` | The smallest firmware, if you never install other containers on the device. |
| `--native` | Fast programs that must stay separate. Each one has its own copy of the library code, so this needs a lot of flash. |

The approximate size of the firmware for the ESP32-C3, where the standard app
partition has room for 1728 KB:

| Options | A small program | That and a JSON benchmark |
|---|---|---|
| none | 1571 KB | 1607 KB |
| `--combine` | 1547 KB | 1551 KB |
| `--combine --native` | 1494 KB | 1532 KB |
| `--combine --native --no-interpreter` | 1376 KB | 1422 KB |
| `--native` | 1592 KB | 1827 KB (too big) |

## What it works with

| | `--combine` | `--native` |
|---|---|---|
| ESP32-C3, ESP32-C6 | yes | yes, with native support in the envelope |
| ESP32, ESP32-S2, ESP32-S3 | yes | no |
| Host envelopes | yes | yes, with native support in the envelope |
| EC618, nRF5340 | no | no |

`toit tool firmware -e firmware.envelope show` tells whether an envelope has
native support. The ESP32-C3 and ESP32-C6 envelopes from
[toitlang/envelopes](https://github.com/toitlang/envelopes) have it. If you build
your own, use `make esp32c3 ESP32_NATIVE_SUPPORT=1` (or `esp32c6`).

The version of the SDK must be the version of the envelope, and envelopes with
a system program of their own don't support these options.

## The tools for native firmware

`--native` compiles C++ code, so for the ESP32-C3 and the ESP32-C6 it needs two
tools. The firmware tool finds them if they are installed with ESP-IDF, or if
they are in the `PATH`:

- A `clang++` that can compile for RISC-V. This is either Espressif's
  (`idf_tools.py install esp-clang`), or LLVM's, but not the one from Apple.
  Set `TOIT_NATIVE_CXX` to use a specific one.
- Espressif's RISC-V toolchain, which is used for linking
  (`idf_tools.py install riscv32-esp-elf`). Set `TOIT_NATIVE_LINKER` to use a
  specific `riscv32-esp-elf-g++`.

Host envelopes only need `clang++`, and 32-bit ARM needs version 20 or later of
it. The envelopes for other architectures also need `lld` and the sysroot that
they were built with, and the firmware tool tells you where to get that.

## Programs and their sources

The options only change the containers that are installed from source, that is
from a `.toit` file. Containers that are installed from snapshots or images
still run as bytecodes, next to the native ones.

The envelope keeps the sources of your programs, so anyone who gets the
envelope can read them. The firmware itself doesn't have them. Install a
program with `--strip` to leave its sources out. Then it always runs as
bytecodes.

A container has the same id no matter which options you use, so installing,
uninstalling and updating containers on the device works the same way. The
exception is `--no-interpreter`. That firmware can't run containers that are
installed later.

## More

[native-design.md](native-design.md) describes how this works.
