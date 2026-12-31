# Native code

Toit programs can be compiled to C++ and then to machine code, instead of
running as bytecodes. This document describes how that works and where the
pieces are. It is for people who work on the compiler or the runtime. If you
want to use native code in firmware, see [native-firmware.md](native-firmware.md).

## Using it

```
toit compile --native -o hello hello.toit
```

This compiles the program and the system program to C++, compiles that with
`clang++`, and links it with the runtime from the SDK. The result is a normal
executable. `--native-source` writes the generated C++ instead.

Native code is always compiled with `-O2`, so asserts are off unless they are
enabled with `--enable-asserts`. Native executables can't run or launch
programs from snapshots, because they have no interpreter.

The C++ compiler has to guarantee tail calls, which Clang does since version 13,
and for 32-bit ARM since version 20. GCC does it since version 15, and we use it if
there is no Clang. `TOIT_CXX` is the path of the compiler to use. Linking also needs
zlib and, on Linux, a static libstdc++.

Native code is supported for release builds on Linux and macOS, on x86, x86-64,
ARM, ARM64 and RISC-V, and on the ESP32-C3 and the ESP32-C6. It isn't supported
on Windows, or on the Xtensa chips (the ESP32, the ESP32-S2 and the ESP32-S3),
because Clang doesn't implement tail calls for Xtensa. The Debian package doesn't
support it either. For SDKs that are built with link-time optimization, like the
releases, the libraries for native code have normal code in them too, because the
user's linker can't read anything else.

## Engines

Programs run as bytecodes or as native code. The engines implement the same
small interface, declared at the end of the `Interpreter` class in
`src/interpreter.h`:

- `run`: runs the current process until it yields, stops or is preempted.
- `start_address`: the return address that processes and tasks start from.
- `return_bci`: the bci that stack traces show for a return address.
- `method_bci`: the bci that the profiler uses for a method.
- `spawn_image`: the image of a program that is spawned from a snapshot.
- `has_bytecodes`: whether the executable has the bytecode loop.
- `can_run`: whether the executable can run a program.

Executables that only run bytecodes have the bytecode engine,
`src/interpreter_run.cc`. Executables with native code have the native engine,
`src/interpreter_native.cc`, which runs the programs they have native code
for, and runs other programs with the bytecode loop (`run_bytecodes` in
`src/interpreter_run.cc`). Each process runs one program, so bytecode frames
and native frames are never on the same stack. Executables can leave the
bytecode loop and the primitive tables out, and have a stub instead
(`src/interpreter_no_bytecodes.cc`). Then they can only run their native
programs, and spawning other programs fails.

Interpreter executables link `toit_interpreter`, and native executables link
`toit_native_main`, which also has the native runtime (`src/native.cc`), the
stub, and `main` (`src/native_main.cc`). Everything else is shared. The
bytecode versions of `return_bci` and `method_bci` are weak defaults in
`src/objects.cc`, because the compiler also walks stacks.

## The ABI

`src/native_abi.h` is the interface between generated code and the runtime.
It is copied into every generated file, so it can't include anything from
the VM, and its hash is the version that generated code is checked against.
`src/native.cc` has static asserts for the layouts that are duplicated in it.

Generated code uses the interpreter's stack and frame layout. Every basic
block is a C++ function, and calls, returns and jumps between blocks are tail
calls, so the C stack stays flat and all Toit frames are on the Toit stack.
That means that garbage collection, stack growth, tasks and unwinding work
the way they do for bytecodes. All functions have the same parameters:

- `sp`: the Toit stack, which is in memory except for its top.
- `c`: the `NativeContext` with what the code needs from the process.
- `x` and `y`: scratch values whose meaning depends on the callee.
- `t`: the top of the stack.

The rule for the top of the stack is that generated code has it in `t`, and the
runtime has it in memory. Generated code spills it before it goes to the runtime,
and the runtime loads it before it goes back. Virtual calls don't know which of
the two they get to, so they never spill, and the code they get to must expect the
top of the stack in `t`.

Return addresses are the addresses of functions,
which are aligned, so the garbage collector sees them as smis. Native frames
have a constant frame marker, `Stack::native_frame_marker()`.

The slow paths are in `NativeRuntime`. The functions that take the usual
parameters are entered with tail calls and continue with a tail call to `x`.
The rest are plain calls that don't run Toit code.

## The program

A native program still has a program heap: classes, literals, globals and the
program's roots. It is stored as a relocatable image in the executable, and
`NativeRuntime::load_image` relocates it when a process group starts.

The bytecodes are gone. Each method is replaced by a record of the same size:
the method header followed by the original id of the method, which is what
stack traces use to find names and positions in the source map. The targets
of non-local branches have records too. Method ids, like the ones in lambdas
and in the entry points, are the offsets of the records, so the index of the
record finds the code for a method (`native_record_index` in `src/native.h`).
The code for each record is in the `code` table of the `NativeProgram`, as
an offset relative to the table entry, so that the table needs no relocations.

A `NativeProgram` is matched with its `Program` by the uuid of the snapshot it
was compiled from and the length of its records.

## Calls

The compiler uses the propagated types to call methods directly where it can,
and to inline accessors and other small methods.

Virtual calls go through one dispatch table that is part of the generated
code. Its rows overlap, like the interpreter's, so a call site jumps to
`vtable[class_id + selector_offset]` and passes a key for the selector and
arity in `y`. The method's virtual entry checks the key, so the call site
doesn't need to. When the check fails, `NativeRuntime::virtual_fallback`
looks the selector up again in the table's selectors, which are also what
interface checks use, and calls the program's `lookup_failure` if the receiver
doesn't have the method. The empty slots of the table have
`NativeRuntime::virtual_missing`, which spills the top of the stack and does the
same. The program's own dispatch table only has the entry points.

Primitives are called directly, so the primitive tables are not needed, and
only the primitives that a program uses are linked in. The ones that the
platform doesn't have are stubs (`src/native_module_stubs.cc.in`). Calling them
throws `PRIMITIVE_LOOKUP_FAILED`, like it does for bytecodes.

## Types and hot code

The generator gets the types that the compiler propagated through the whole
program (`TypeDatabase`), so it knows which classes each value can have. Native
code trusts them for memory safety. The interpreter still checks its operands, so
a type that is wrong is harmless there, but it can corrupt the memory of a native
program.

The types decide what code we generate:

- Arithmetic and comparisons skip the checks for what the operands can't be,
  and floats stay unboxed within a block.
- Type checks only tell the classes apart that the value can have. Most of
  them are a comparison with null or with a single class id.
- Calls with one possible target are direct. This includes operators on
  classes that aren't built in.

The types also make fast paths unnecessary in many places, but the rest of
them take space, so most are only generated for hot code. Loops are hot, and
so are the blocks and methods they call (`find_hot_methods`). We stop one call
away from the loops, because going further adds a lot of code for little. The
code of the system program is never hot.

Flash is scarce in firmware (`Flags::native_firmware`), so there the loops of
the SDK are hot, but what they call isn't. The calls from the loops of the
program and its packages still count, so its own code is as fast as it is in
executables.

Growing the stack can run out of memory, and the check for it is at the start
of each method. Inlining a call must not remove that check, because then a
method can get further before it fails than it does as bytecodes. That is why
methods with inlined calls reserve the stack for them.

## Stack traces

The `returns` table of the `NativeProgram` maps the return addresses of calls
to the bcis of the original call sites, delta encoded. It's only used for
stack traces, so it is optimized for size.

## Firmware

Containers can be installed in firmware envelopes from source, and the
envelope keeps their sources, unless they are installed with `--strip-sources`. When
the firmware is extracted with `--combine`, these containers are compiled
together with the system program, so they share the code of the libraries.
Without `--combine`, the containers run their snapshots, like any other. With
`--native`, the system program and the containers with sources are compiled to
native code, whether they are combined or not. Containers that aren't combined
are compiled on their own, so they don't share code with the system program,
but their images are still separate, like the images of other containers.
Each of them has the native code of the libraries it uses, so on the
ESP32-C3, there is only room for one or two small ones in the standard app
partition. Combining is what makes native firmware small. See
[native-firmware.md](native-firmware.md) for how to use this and for the sizes.

Native extraction of ESP32 firmware is only for the RISC-V chips, the ESP32-C3
and the ESP32-C6, and it needs an envelope with native support, which `make
esp32c3 ESP32_NATIVE_SUPPORT=1` (or `esp32c6`) builds. `toit tool
firmware show` tells whether an envelope has it. The native support comes from
a second build of the firmware with the native runtime and without generated
code. It has the libraries without debug information, the linker scripts, and
a recipe with the commands to compile the generated code, link it, and make
the firmware image (`toolchains/idf/components/toit/native_support.py`). The
firmware tool runs the recipe with a clang++ for RISC-V, the ESP-IDF linker,
and esptool. ESP-IDF's linker scripts don't work with LLVM's linker.

Native firmware has the bytecode loop too, so it runs the containers without
sources as bytecodes, and containers can still be installed on it. With
`--no-interpreter`, the firmware is linked with the stub instead, which makes it smaller, but then
all its containers must have their sources, and containers that aren't in
the firmware can't be installed. The recipe names the library with the
bytecode loop and the stub that replaces it.

Envelopes can come from anywhere, so extracting native firmware must not run
code from them. The firmware tool therefore rejects recipes with arguments that
it doesn't know (`tools/firmware/native-recipe.toit`). A build that needs a new
argument has to add it there. Linker scripts can read any file, so the scripts and
libraries in the native support are checked too.

The native code of each program registers itself with the runtime, which
matches it with the image of the program by the uuid of its snapshot. A
container that is compiled to native code on its own is in the firmware with
the image of its native snapshot, but it keeps the id it has when it runs its
bytecodes, so installing its bytecodes again finds it in the firmware.

A combined container has the id it would have if it ran from its snapshot:
the image id, which is computed from the uuid of the snapshot and the
assets (`image-id` in `tools/image.toit`). The firmware tool compiles the
sources with `toit compile --snapshot -O2`, so the ids are the same as the
ids of images of the same program that are compiled the same way and
installed in other ways, like with `jag container install -O2`.

The `combined` system asset has a list with a map for each combined container, in
the order the programs are combined with the system program. The maps have the
`flags` and the `id` of the containers, so the system program doesn't compute any
ids. The assets of the containers are system assets of their own, called
`combined-assets-<index>`. Containers use them directly from flash, like the
assets of images, so they don't take up memory.

The compiler gets the system program as the program it compiles, and the others with
`--combine`. Each program has its own package lock file, and they are merged. The
prefixes of a program are only visible to its own files. `--system-root` tells which
files belong to the system program.

Containers in the firmware, bundled or combined, can still be uninstalled, and
installed again with other flags. The firmware doesn't change, so the system
program writes a mark, an allocation in the flash registry with the id of the image:

- `FLASH_ALLOCATION_TYPE_UNINSTALLED`: the image isn't installed.
- `FLASH_ALLOCATION_TYPE_REINSTALLED`: the image is installed with the flags and
  the data in the mark instead of the ones in the firmware.

Marks are written and freed like programs, and like programs, they are stamped with
the uuid of the firmware, so they are valid exactly as long as installed programs
are. If the firmware changes, but keeps its uuid, an image that is in both firmwares
stays uninstalled, and the marks of images that aren't in the new firmware are
freed at boot. Installing an image with the id of an image in the firmware erases
the new image again and uses the one in the firmware.

Firmware without the interpreter doesn't run installed programs that it has no
native code for. It leaves them in flash, because the device can go back to its
previous firmware.

## Where to look

| File | What it has |
|---|---|
| `src/compiler/native_generator.cc` | Turns a program into C++. |
| `src/compiler/native_code_writer.h` | Writes the C++ in a readable layout. |
| `src/compiler/native_build.cc` | Builds executables with the SDK's compiler. |
| `src/native_abi.h` | The interface between generated code and the runtime. |
| `src/native.cc` | The runtime for native code. |
| `src/interpreter_native.cc` | The native engine. |
| `src/interpreter_no_bytecodes.cc` | The stub for executables without the bytecode loop. |
| `src/native_main.cc` | `main` for native executables. |
| `src/native-sdk.cmake` | What the SDK ships for building native code. |
| `toolchains/idf/components/toit/native_support.py` | Packs the native support of firmware builds. |
| `tools/firmware/combine.toit` | Decides how the containers of an envelope run, and compiles the system program with them. |
| `tools/firmware/native.toit` | Builds native firmware with the native support of an envelope. |
| `tools/firmware/sources.toit` | Makes the source archives in envelopes. |
| `tests/native/` | Tests that are compiled to native code. |
