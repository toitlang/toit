# Native code

Toit programs can be compiled to C++ and then to machine code, instead of
running as bytecodes. This document describes how that works and where the
pieces are. It is for people who work on the compiler or the runtime.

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

The C++ compiler has to guarantee tail calls, which Clang does since version 13.
`TOIT_CXX` is the path of the compiler to use. Linking also needs zlib and, on
Linux, a static libstdc++.

Native code is supported for 64-bit release builds on the host, except on
Windows. Cross builds, debug builds and the Debian package don't support it. For
SDKs that are built with link-time optimization, like the releases, the
libraries for native code have normal code in them too, because the user's
linker can't read anything else.

## One engine per executable

An executable runs either bytecodes or native code, never both. The two
engines implement the same small interface, declared at the end of the
`Interpreter` class in `src/interpreter.h`:

- `run`: runs the current process until it yields, stops or is preempted.
- `start_address`: the return address that processes and tasks start from.
- `return_bci`: the bci that stack traces show for a return address.
- `method_bci`: the bci that the profiler uses for a method.
- `spawn_image`: the image of a program that is spawned from a snapshot.
- `has_bytecodes`: whether the executable has the bytecode loop.

The bytecode engine is `src/interpreter_run.cc`, and the native engine is
`src/interpreter_native.cc`. The linker picks one: interpreter executables
link `toit_interpreter`, and native executables link `toit_native_main`,
which also has the native runtime (`src/native.cc`) and `main`
(`src/native_main.cc`). Everything else is shared. The bytecode version of
`return_bci` and `method_bci` are weak defaults in `src/objects.cc`, because the
compiler also walks stacks.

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

Some primitives do so little that calling them takes most of the time, like the
ones for the size of a string or for adding to a list. The methods with these have a fast
path in the generated code (`emit_fast_primitive`), and leave everything unusual to
the primitive. If the types say that a call converts, negates or takes the square
root of a number, there is no call at all (`emit_number_primitive`), and floats
stay unboxed.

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

Growing the stack can run out of memory, and the check for it is at the start
of each method. Inlining a call must not remove that check, because then a
method can get further before it fails than it does as bytecodes. That is why
methods with inlined calls reserve the stack for them.

## Stack traces

The `returns` table of the `NativeProgram` maps the return addresses of calls
to the bcis of the original call sites, delta encoded. It's only used for
stack traces, so it is optimized for size.

## Where to look

| File | What it has |
|---|---|
| `src/compiler/native_generator.cc` | Turns a program into C++. |
| `src/compiler/native_code_writer.h` | Writes the C++ in a readable layout. |
| `src/compiler/native_build.cc` | Builds executables with the SDK's compiler. |
| `src/native_abi.h` | The interface between generated code and the runtime. |
| `src/native.cc` | The runtime for native code. |
| `src/interpreter_native.cc` | The native engine. |
| `src/native_main.cc` | `main` for native executables. |
| `src/native-sdk.cmake` | What the SDK ships for building native code. |
| `tests/native/` | Tests that are compiled to native code. |
