# Windows DLLs

Use `--shared` to build a DLL. Mark the functions a host needs to call with
`@ExportLib`. A function without that annotation is not part of the DLL's
public interface.

Save this as `arithmetic.wl`:

```wl
@ExportLib
func add(left: Int, right: Int) -> Int {
    return left + right;
}
```

On Windows x64, the following command writes `arithmetic.dll` and
`arithmetic.lib`:

```powershell
wlc arithmetic.wl --shared --backend=machine --linker=white -o arithmetic.dll
```

The `.lib` is an import library. It is used at link time. The DLL is still
needed at runtime. For example, save this as `host.wl`:

```wl
extern "C" {
    func add(left: Int, right: Int) -> Int;
}

func main() -> Int {
    print(add(20, 22)); // 42
    return 0;
}
```

```powershell
wlc host.wl arithmetic.lib --backend=machine --linker=white -o host.exe
.\host.exe
```

Keep the DLL next to the host executable for this example. A host that loads
the DLL at runtime can use `LoadLibraryW` and `GetProcAddress` instead of the
import library. Keep the argument and return types identical on both sides.
Use C-compatible types at that boundary. A White `String`, for example, is
not a C string pointer.

## Initialization and shutdown

White supplies the DLL entry point. Initial values for its globals are emitted
with the library. If the library needs to open files, start workers, or report
an initialization error, give it an ordinary exported initialization function
and call it after the DLL has loaded.

The matching shutdown function is also up to the library. It should stop its
work and release any resources whose cleanup needs to run outside the Windows
loader lock. Naming a function `shutdown` does not make Windows or White call
it. Call it while the library is still loaded, before releasing the final
`LoadLibraryW` reference.

On a normal dynamic unload, White releases the references still held by its
globals. If a release takes an object's reference count to zero, its
`deinit()` runs there. This happens on actual unload, not on every
`FreeLibrary` call. It is not a substitute for stopping work in the library.
Avoid waiting for workers or loading other DLLs from a destructor that can
run during unload.

The unload cleanup is skipped on process termination. If a resource must be
closed before exit, close it explicitly. Do not use a function pointer or
callback into the DLL after unloading it.

For icons, manifests, and file version information, see
[Windows resources](windows-resources.md).
