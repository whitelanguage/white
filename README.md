# White Language

![License](https://img.shields.io/badge/license-Apache--2.0-red.svg)
![Version](https://img.shields.io/github/v/tag/whitelanguage/white?label=version&color=green&sort=semver)
![Status](https://img.shields.io/badge/status-bootstrapped-success.svg)

White is a statically typed language with a self-hosting compiler. Source files
use the `.wl` extension. By default, `wlc` emits LLVM IR and uses Clang to build
the program. On Windows x64 and Linux x64/AArch64, White can also emit object
code and link it without Clang or LLD.

I'm building White for small native programs and compiler work. I want the
language to stay readable, compile quickly, and catch mistakes like out-of-bounds
accesses. It's still an experimental language. See the
[known limitations](#known-limitations) before depending on it.

## A small program

Save this as `counter.wl`:

```wl
class Counter {
    let value: Int;

    init() {
        self.value = 0;
    }

    func increment() -> Int {
        self.value += 1;
        return self.value;
    }
}

func main() -> Int {
    let counter = Counter();
    let step: Method() -> Int = counter.increment;

    print(step());
    print(step());
    return 0;
}
```

```text
1
2
```

`step` is a bound method. It keeps a reference to `counter`, so both calls work
on the same instance. Class instances are managed by ARC.

## Quick start

`WL_PATH` points to the root of a White installation, which contains `bin/`,
`std/`, and `tools/`.

On Linux and macOS, put the installation's `bin/` on your `PATH`:

```sh
export WL_PATH=/path/to/WhiteLanguage
export PATH="$WL_PATH/bin:$PATH"

wlc counter.wl
./counter
```

On Windows, the installer sets up `PATH` and `WL_PATH`:

```powershell
wlc counter.wl
.\counter.exe
```

### Common compiler options

```text
-o <file>         choose the output path
-O0 ... -O3       set the optimization level
-Os / -Oz         optimize for binary size
-c / -S           emit an object file or assembly
--emit-llvm       emit LLVM IR
--shared          build a shared library
-mwindows         build a Windows GUI executable without a console
--backend=<name>  select llvm, wir, or machine
--linker=<name>   select clang or white
--target=<triple> select the target
--sysroot <dir>   use a target system root
-L <dir>          add a native library search path
```

Run `wlc --help` for the full list, or `wlc --target-help` for supported targets.

### Building without Clang or LLD

On Windows x64 and Linux x64/AArch64, select the machine backend and White
linker together:

```sh
wlc counter.wl --backend=machine --linker=white
```

To build the same program for Linux AArch64 from another host:

```sh
wlc counter.wl --backend=machine --linker=white --target=aarch64-unknown-linux-gnu -o counter-arm64
```

This example does not need a target toolchain. White's linker knows how to
resolve the system imports used by the standard library on these targets.
If your program uses another native library, you may need to supply it for the
target yourself. The generated Linux executable still uses libc at runtime.

## What is implemented

- **Types:** signed and unsigned integers from 8 to 128 bits, floating-point
  types, byte-indexed UTF-8 strings, Unicode scalar `Char`, enums, and unions.
- **Data structures:** value structs, classes with inheritance, interfaces,
  fixed-size arrays, vectors, slices, and dictionaries. Slices can copy their
  elements or share storage through `ref`.
- **Functions:** first-class functions, bound methods, closures, and variadic
  parameters. Interface values use dynamic dispatch.
- **Generics:** compiler-generated instances of generic functions, methods,
  structs, classes, and interfaces, with support for protocol constraints.
- **Safety and errors:** definite initialization, bounds checks, checked integer
  division and remainder, checked shift counts, fallible functions (`T?` and
  `Void?`), `catch`, and user-defined `error` domains. At run time, ordinary
  integer arithmetic wraps at its type's width. Floating-point division by
  zero produces an infinity or NaN, and floating-point remainder by zero
  produces NaN.
- **Native interop:** `extern "C"` and `extern "system"`, shared-library exports
  through `@ExportLib`, and native library search paths.
- **Standard library:** strings, files, processes, environment access, I/O,
  dictionaries, JSON, and generic protocols.

## Rebuilding the compiler

The compiler is written in White. To build it with an installed `wlc`, run this
from the repository root:

```sh
wlc src/wlc.wl -Oz -o wlc_new
```

Use a compiler from a compatible release. The release pipeline starts with the
previous published compiler and builds through the commits in order. Changes
to syntax or ABI sometimes need to land in two steps so the older compiler
can still build the first one.

For changes to the compiler itself, I build two generations and compare their
normalized LLVM IR or deterministic native output. That checks whether the new
compiler can reproduce its own build.

## Documentation

- [Language guide](https://www.white-lang.org/docs/intro)
- [JSON](docs/std/json.md)
- [Windows DLLs](docs/windows-dll.md), including exports, initialization, and unloading
- [Native linker](docs/linker.md), including supported targets and object formats
- [Windows resources](docs/windows-resources.md), including the supported `.rc` syntax

## Platform runtime

On Windows, White provides its own executable and DLL entry points. Programs
using the standard library do not need MSVCRT or UCRT for startup or
standard-library operations. Libraries you link yourself can have their own
runtime dependencies.

On Linux and macOS, White uses libc and POSIX interfaces for allocation,
files, processes, and environment access.

## Repository layout

```text
docs/    language and compiler notes
src/     compiler source
std/     standard library
tests/   language, diagnostics, backend, and integration tests
```

## Editor tooling

- [wlls](https://github.com/whitelanguage/wlls) is the language server. It reuses
  the compiler frontend.
- [vscode-white](https://github.com/whitelanguage/vscode-white) adds diagnostics,
  go-to-definition, symbols, and semantic highlighting in VS Code.

There is no package manager yet. For now, imports come from the standard
library, paths relative to the source, or an installation selected through
`WL_PATH`.

## Known limitations

- ARC does not collect reference cycles, and there are no weak references yet.
- ARC manages lifetimes. If you share mutable data across threads through
  native code, you still have to synchronize access yourself.
- Generic methods are statically dispatched and cannot be called through an
  interface's method table.
- Plain `Dict` holds heterogeneous values. Use `Dict(K, V)` when the key and
  value types are known.
- The standard library does not yet provide networking, threads, async I/O,
  or a full filesystem package.
- Strings support Unicode scalar operations. Normalization and grapheme
  clusters are not implemented.
- Raw pointers and incorrect `extern` declarations can cause undefined behavior.
- The White ABI may change between releases.
- Native ARM hardware coverage is still smaller than the x86 test matrix.

If you hit a bug, a small `.wl` file and the exact `wlc` command are usually
enough to get started. Include the compiler version and target if you can.

## License

White Language is licensed under the [Apache License 2.0](LICENSE).
