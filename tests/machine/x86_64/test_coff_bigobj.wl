// tests/machine/x86_64/test_coff_bigobj.wl
// keep section numbers above both the signed 16-bit and full 16-bit boundaries
import "file"
import * from "../../../src/compiler/machine/x86_64/model.wl"
import coff_object from "../../../src/compiler/machine/x86_64/coff.wl"
import CoffObject from "../../../src/linker/coff/model.wl"
import read_coff, coff_u16, coff_u32, coff_name_matches from "../../../src/linker/coff/reader.wl"
import coff_is_import from "../../../src/linker/coff/import_object.wl"


func fixture(count: Int) -> X86Object {
    let object = X86Object(sections=[], symbols=[], relocations=[]);
    for (let i = 0; i < count - 2; i++) {
        object.sections.append(X86CodeSection(name=".pad$" + i, bytes=[], alignment=1, executable=false, writable=false));
    }

    object.sections.append(X86CodeSection(name=".text$big.root", bytes=[Byte(184), Byte(42), Byte(0), Byte(0), Byte(0), Byte(195)],
        alignment=16, executable=true, writable=false, comdat=1U));
    object.sections.append(X86CodeSection(name=".rdata$big.assoc", bytes=[Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)],
        alignment=8, executable=false, writable=false, comdat=5U, parent=".text$big.root"));
    object.symbols.append(X86Symbol(name="answer", section=".text$big.root", offset=0U, external=true));
    object.symbols.append(X86Symbol(name="answer_pointer", section=".rdata$big.assoc", offset=0U, external=true));
    object.relocations.append(X86Relocation(section=".rdata$big.assoc", offset=0U, kind=X86RelocationKind.Abs64, symbol="answer", addend=0L));

    return object;
}

func check(count: Int, big: Bool) -> Vector(Byte)? {
    let source = fixture(count);
    let bytes = coff_object(source)?;
    if (coff_is_import(bytes)) { throw Error.InvalidArgument; }
    if big {
        if (coff_u16(bytes, 0) != 0U || coff_u16(bytes, 4) != 2U || coff_u32(bytes, 44) != UInt32(count)) {
            throw Error.InvalidArgument;
        }
    } else if (coff_u16(bytes, 0) != 34404U || coff_u16(bytes, 2) != UInt32(count)) {
        throw Error.InvalidArgument;
    }

    let result = read_coff(bytes);
    if (result.object is null) { print(result.message); throw Error.InvalidArgument; }

    let decoded: CoffObject = result.object;
    let stride = 18;
    if big { stride = 20; }
    if (decoded.sections.length() != count || decoded.symbol_size != stride || decoded.symbol_map.length() != 6 ||
        decoded.symbol_map[1] != -1 || decoded.symbol_map[3] != -1 || decoded.symbols.length() != 4 ||
        decoded.sections[count - 1].parent != count - 2 || decoded.symbols[2].section != count - 1 ||
        decoded.symbols[3].section != count || decoded.symbols[1].aux.size != stride ||
        !coff_name_matches(decoded, decoded.symbols[decoded.sections[count - 1].relocs[0].symbol].name, "answer")) {
        throw Error.InvalidArgument;
    }

    let aux = decoded.symbols[1].aux.offset;
    if (coff_u16(bytes, aux + 12) != (UInt32(count - 1) & 65535U) ||
        coff_u16(bytes, aux + 16) != (UInt32(count - 1) >> 16U)) { throw Error.InvalidArgument; }

    return bytes;
}

func main(argc: Int, ptr argv: String) -> Int {
    check(32767, false)?;
    catch(err) { print("FAIL: ordinary COFF boundary"); return 1; }

    check(32768, true)?;
    catch(err) { print("FAIL: bigobj boundary"); return 1; }

    let bytes = check(65538, true)?;
    catch(err) { print("FAIL: bigobj extended associative section"); return 1; }

    if (argc == 2) {
        let output = file.create(argv[1])?;
        catch(err) { return 1; }

        output.write_bytes(bytes)?;
        catch(err) { output.close(); return 1; }

        output.close();
    }

    print("PASS: bigobj writer, extended section numbers and associative COMDAT");
    return 0;
}
