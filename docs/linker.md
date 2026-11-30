# Native linker

`wlc` normally uses Clang to link. With `--backend=machine --linker=white`,
the compiler writes the target object code itself and passes it to White's
linker. These are separate choices: `--backend=machine` by itself does not
select the White linker.

```sh
wlc hello.wl --backend=machine --linker=white
```

Both options are needed for a build that does not invoke Clang or LLD.
Unsupported targets, inputs, and options produce an error. The driver does
not fall back to Clang.

## Targets and inputs

| Target | Native inputs | Output |
| --- | --- | --- |
| `x86_64-pc-windows-msvc` | AMD64 COFF objects, static and import libraries, `.rc` scripts | PE executable or DLL, with a `.lib` for a DLL |
| `x86_64-unknown-linux-gnu` | x86-64 ELF objects, static archives, shared libraries | ELF executable or shared object |
| `aarch64-unknown-linux-gnu` | AArch64 ELF objects, static archives, shared libraries | ELF executable or shared object |

Use `--shared` for a library. To link against a Windows DLL, pass its import
library instead of the DLL itself. To make a Windows executable that does not
open a console automatically, add `-mwindows`. This does not change the White
`main` signature.

Pass extra native inputs after the `.wl` file. They must match the output
architecture. Put an archive after the inputs that refer to it when building
for Linux. On Windows, the linker accepts regular COFF and bigobj, but inputs
such as LLVM bitcode and precompiled `.res` files need a different build path.
The supported source resource format is described in
[Windows resources](windows-resources.md).

White does not forward arbitrary `--ldflags`. Use the Clang path if a build
depends on options or object formats White does not handle.

## Cross builds

This command can be run from another host:

```sh
wlc hello.wl --backend=machine --linker=white --target=aarch64-unknown-linux-gnu -o hello-arm64
```

A program that only needs White's standard-library imports does not need
the target toolchain at build time. The Windows linker knows the system
imports needed by the runtime. On Linux the linker can describe the libc
imports directly. The executable still needs the target's dynamic loader and
libc when it runs. The bundled Linux startup uses `__libc_start_main` from
glibc 2.34 or newer.

For other libraries, supply files for the target, not for the host. Pass a
library by path, or add a search directory with `-L <dir>`. For Linux, use
`--sysroot <dir>` if you have a target filesystem tree. Its path must be
absolute on the host. Giving Linux `-L` or `--sysroot` selects file-based
library resolution, so make sure the required target system libraries can
also be found there. Windows does not accept `--sysroot` with the White linker.

If a cross build reports a missing library, first check the target triple and
the architecture of the files in the search path. `wlc --target-help` lists
all compiler targets, including those that still require the Clang path.
