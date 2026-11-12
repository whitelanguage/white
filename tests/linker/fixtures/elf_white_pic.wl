// tests/linker/fixtures/elf_white_pic.wl
@ExportLib
let white_state: Int = 1;

@ExportLib
func white_read() -> Int {
    return white_state;
}

@ExportLib
func white_address() -> AnyPtr {
    return AnyPtr(ref white_state);
}

@ExportLib
func white_add(value: Int) -> Int {
    return value + 1;
}

@ExportLib
func white_call(value: Int) -> Int {
    return white_add(value);
}

@ExportLib
func white_function_value(value: Int) -> Int {
    let fn = white_add;
    return fn(value);
}
