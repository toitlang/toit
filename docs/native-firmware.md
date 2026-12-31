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
toit tool firmware -e firmware.envelope flash --combine --port /dev/ttyUSB0
```

For native code on an ESP32-C3 or ESP32-C6 with 4 MB of flash, leave the
interpreter out too, so the firmware fits:

```
toit tool firmware -e firmware.envelope flash --combine --native --no-interpreter --port /dev/ttyUSB0
```

`toit tool firmware extract` takes the same options, for example to make the
binary for an update over the network.

## What to choose

| Options | Good for |
|---|---|
| none | Developing. This is the fastest to build, and works with every envelope. |
| `--combine` | Small firmware. It needs no extra tools. |
| `--combine --native` | Fast programs on devices that also run other containers. It needs a bigger app partition. |
| `--combine --native --no-interpreter` | Fast programs and the smallest firmware, if you never install other containers on the device. |
| `--native` | Fast programs that must stay separate. Each one has its own copy of the library code, so this needs the most flash. |

Native firmware keeps the bytecode interpreter by default, so it can still run
containers that aren't native. The interpreter can run any program, so the firmware
needs all the primitives of the SDK, even if your programs don't use them. That
is why leaving it out saves so much.

The approximate size of the firmware for the ESP32-C3, where the standard app
partition has room for 1728 KB:

| Options | A small program | That and a JSON benchmark |
|---|---|---|
| none | 1571 KB | 1607 KB |
| `--combine` | 1547 KB | 1551 KB |
| `--combine --native --no-interpreter` | 1381 KB | 1427 KB |
| `--native --no-interpreter` | 1479 KB | 1721 KB |
| `--combine --native` | 2063 KB (too big) | 2102 KB (too big) |
| `--native` | 2161 KB (too big) | 2397 KB (too big) |

The firmware tool tells you if the firmware is too big. If your device has more
flash, or if you don't need updates over the network, you can use bigger partitions
with `--partitions partitions.csv`. The device keeps the partitions it was flashed
with, so an update that is too big for them fails.

## What it works with

| | `--combine` | `--native` |
|---|---|---|
| ESP32-C3, ESP32-C6 | yes | yes, with native support in the envelope |
| ESP32, ESP32-S2, ESP32-S3 | yes | no |
| Host envelopes | yes | yes, with native support in the envelope |
| EC618, nRF5340 | no | no |

`toit tool firmware -e firmware.envelope show` tells whether an envelope has
native support. To build one that has it, use `make esp32c3 ESP32_NATIVE_SUPPORT=1`
(or `esp32c6`). For a host envelope, `toit tool firmware native-support add` adds it
from the `lib/toit/native` folder of the SDK.

The version of the SDK must be the version of the envelope, and envelopes with
a system program of their own don't support these options.

## The tools for native firmware

`--native` compiles C++ code, so for the ESP32-C3 and the ESP32-C6 it needs two
tools that don't come with the SDK. The firmware tool finds them if they are
installed with ESP-IDF, or if they are in the `PATH`:

- A `clang++` that can compile for RISC-V. This is either Espressif's
  (`idf_tools.py install esp-clang`), or LLVM's, but not the one from Apple.
  Set `TOIT_CXX` to use a specific one. GCC works too, since version 15, which comes
  with ESP-IDF 6. The firmware is about 4% larger with it, so it's only used if there
  is no clang.
- Espressif's RISC-V toolchain, which is used for linking
  (`idf_tools.py install riscv32-esp-elf`). It must have the version that the
  envelope was built with, and the firmware tool tells you which one that is. Set
  `TOIT_NATIVE_LINKER` to use a specific `riscv32-esp-elf-g++`.

Host envelopes only need `clang++`, and 32-bit ARM needs version 20 or later of
it. The envelopes for other architectures also need `lld` and the sysroot that
they were built with, and the firmware tool tells you where to get that.

## Programs and their sources

The options only change the containers that are installed from source, that is
from a `.toit` file. Containers that are installed from snapshots or images
still run as bytecodes, next to the native ones.

The envelope keeps the sources of your programs, so anyone who gets the
envelope can read them. The firmware itself doesn't have them. Install a
program with `--strip-sources` to leave them out. Then it always runs as
bytecodes.

A container has the same id no matter which options you use, so installing,
uninstalling and updating containers on the device works the same way. The
exception is `--no-interpreter`. That firmware can't run containers that aren't
native code. If the device already has such containers when you update it, they stay
in its flash, but they don't run until it gets firmware with the interpreter again.

## Stack traces

`toit decode` shows the stack traces of native and combined programs like any other.
It needs the snapshots of the programs, and the firmware tool saves them on the
machine where you install the containers and make the firmware.

## More

[native-design.md](native-design.md) describes how this works.
