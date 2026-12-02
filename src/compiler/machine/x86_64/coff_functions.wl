// src/compiler/machine/x86_64/coff_functions.wl
import * from "model.wl"
import x86_unwind_u32 from "unwind.wl"


func x86_function_suffix(index: Int) -> String {
// equal-width decimal suffixes keep COFF's lexical sorting in function emission order
    return String(UInt32(index) | 2147483648U);
}

func x86_function_section(index: Int) -> String {
    return ".text$wl." + x86_function_suffix(index);
}

func x86_function_unwind(ref object: X86Object, index: Int, name: String, size: Int, info: Vector(Byte)) -> Bool {
// code and its unwind records must survive collection together, neither table roots other functions
    if (info.length() == 0) { return true; }
    if (size <= 0 || info.length() % 4 != 0) { return false; }

    let code = x86_function_section(index);
    let suffix = x86_function_suffix(index);
    let table_name = ".pdata$wl." + suffix;
    let info_name = ".xdata$wl." + suffix;
    let anchor = "$wl.unwind." + index;
    let table: Vector(Byte) = [];

    x86_unwind_u32(table, 0U);
    x86_unwind_u32(table, UInt32(size));
    x86_unwind_u32(table, 0U);

    object.symbols.append(X86Symbol(name=anchor, section=info_name, offset=0U, external=false));
    object.sections.append(X86CodeSection(name=table_name, bytes=table, alignment=4, executable=false, writable=false, comdat=5U, parent=code));
    object.sections.append(X86CodeSection(name=info_name, bytes=info, alignment=4, executable=false, writable=false, comdat=5U, parent=code));
    object.relocations.append(X86Relocation(section=table_name, offset=0U, kind=X86RelocationKind.Addr32NB, symbol=name, addend=0L));
    object.relocations.append(X86Relocation(section=table_name, offset=4U, kind=X86RelocationKind.Addr32NB, symbol=name, addend=Long(size)));
    object.relocations.append(X86Relocation(section=table_name, offset=8U, kind=X86RelocationKind.Addr32NB, symbol=anchor, addend=0L));

    return true;
}
