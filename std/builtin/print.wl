// std/builtin/print.wl
import "internal/io" as standard_io
import "internal/platform/windows"
import "internal/runtime"
import "internal/runtime/string" as runtime_string
import "sys"


@CompilerIntrinsic
interface __Printable {
/* compiler internal implementation */
}

@CompilerLink("print_bytes")
func write_bytes(data: AnyPtr, length: Int) -> Void {
    if (data is nullptr) {
        let null_text: String = "null";
        standard_io.write_all(
            standard_io.STDOUT,
            runtime_string.data(null_text),
            null_text.length()
        )?;
        catch(err) { return; }
        return;
    }
    standard_io.write_all(standard_io.STDOUT, data, length)?;
    catch(err) { return; }
}

@CompilerLink("print_raw_string")
func write_raw_string(data: AnyPtr) -> Void {
// raw pointers have no length, so the native boundary still needs one scan
    if (data is nullptr) {
        write_bytes(nullptr, 0);
        return;
    }

    if (sys.OS == sys.Os.Windows && sys.ARCH == sys.Arch.X86) {
        // clang can turn the scan into a strlen call, which Win32 links without a CRT
        write_bytes(data, windows.lstrlenA(data));
    } else {
        let ptr bytes: Byte = data;
        let length: Int = 0;
        while (bytes[length] != 0) { length += 1; }
        write_bytes(data, length);
    }
}

@CompilerLink("print_char")
func write_char(c: Char) -> Void {
    let encoded: String = runtime_string.encode_utf8_char(c);
    write_bytes(runtime_string.data(encoded), encoded.length());
}

@CompilerLink("print_int")
func write_int(value: Int) -> Void {
    let formatted: String = runtime.format_int(value);
    write_bytes(runtime_string.data(formatted), formatted.length());
}

@CompilerLink("print_long")
func write_long(value: Long) -> Void {
    let formatted: String = runtime.format_long(value);
    write_bytes(runtime_string.data(formatted), formatted.length());
}

@CompilerLink("print_float")
func write_float(value: Float) -> Void {
    let formatted: String = runtime.format_float(value);
    write_bytes(runtime_string.data(formatted), formatted.length());
}

@CompilerLink("print_bool")
func write_bool(value: Bool) -> Void {
    let s: String = "false";
    if value { s = "true"; }
    write_bytes(runtime_string.data(s), s.length());
}

@CompilerIntrinsic("print")
func print(values: __Printable..., sep: String = " ", end: String = "\n") -> Void {
/* compiler internal implementation */
}
