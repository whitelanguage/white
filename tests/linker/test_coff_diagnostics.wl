// tests/linker/test_coff_diagnostics.wl
import CoffObject, CoffSpan, CoffSymbol from "../../src/linker/coff/model.wl"
import CoffLinkError, CoffLinkStatus, CoffSymbolRef from "../../src/linker/coff/link_model.wl"
import coff_display_name, coff_link_diagnostic from "../../src/linker/coff/diagnostics.wl"


func main() -> Int {
    let raw: Vector(Byte) = [Byte(39), Byte(255), Byte(10), Byte(92), Byte(65)];
    if (coff_display_name(raw, CoffSpan(0, 5)) != "\\x27\\xff\\x0a\\x5cA") { return 1; }
    if (coff_display_name(raw, CoffSpan(-1, 2)) != "<invalid name>") { return 2; }

    let first = CoffObject(bytes=[Byte(102)], source="one.obj");

    first.symbols.append(CoffSymbol(CoffSpan(0, 1), 0U, 0, 0U, Byte(2), 0, CoffSpan()));
    let second = first;
    second.source = "lib.lib(two.obj)";
    let diagnostic = CoffLinkError(CoffLinkStatus.DuplicateSymbol, 1, symbol=0, other=CoffSymbolRef(0, 0), message="Duplicate definition");
    let text = coff_link_diagnostic([first, second], diagnostic);
    if (text != "'lib.lib(two.obj)', symbol 'f': Duplicate definition\n    related: 'one.obj', symbol 'f'") { return 3; }

    let file_error = CoffLinkError(CoffLinkStatus.InvalidObject, 0, offset=77U, message="Bad directive", file_offset=true);
    if (coff_link_diagnostic([first], file_error) != "'one.obj', input byte 77: Bad directive") { return 4; }

    print("PASS: COFF diagnostic names and origins");

    return 0;
}
