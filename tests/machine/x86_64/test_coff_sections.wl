// tests/machine/x86_64/test_coff_sections.wl
// check producer auxiliaries and raw relocation indices independently of the linker fixtures
import "file"
import * from "../../../src/compiler/machine/x86_64/model.wl"
import coff_object from "../../../src/compiler/machine/x86_64/coff.wl"
import coff_plan from "../../../src/compiler/machine/x86_64/coff_layout.wl"
import read_coff, coff_name_matches from "../../../src/linker/coff/reader.wl"
import CoffObject from "../../../src/linker/coff/model.wl"
import write_pe from "../../../src/linker/pe/writer.wl"
import PeOptions, PeExport, PeImage from "../../../src/linker/pe/model.wl"


func rejected(object: X86Object) -> Bool {
    coff_object(object)?;
    catch(err) { return true; }

    return false;
}

func fixture() -> X86Object {
    let body: Vector(Byte) = [Byte(184), Byte(42), Byte(0), Byte(0), Byte(0), Byte(195)];
    let zero: Vector(Byte) = [Byte(0), Byte(0), Byte(0), Byte(0)];
    let table: Vector(Byte) = [];
    for (let i = 0; i < 12; i++) { table.append(Byte(0)); }

    return X86Object(sections=[
        X86CodeSection(name=".text$answer.function", bytes=body, alignment=16, executable=true, writable=false, comdat=1U),
        X86CodeSection(name=".pdata$answer.function", bytes=table, alignment=4, executable=false, writable=false, comdat=5U, parent=".text$answer.function"),
        X86CodeSection(name=".xdata$answer.function", bytes=[Byte(1), Byte(0), Byte(0), Byte(0)], alignment=4, executable=false, writable=false, comdat=5U, parent=".pdata$answer.function"),
        X86CodeSection(name=".text$unused.function", bytes=body, alignment=16, executable=true, writable=false, comdat=1U),
        X86CodeSection(name="/123", bytes=zero, alignment=4, executable=false, writable=false)
    ], symbols=[
        X86Symbol(name="answer", section=".text$answer.function", offset=0U, external=true),
        X86Symbol(name="$answer.unwind.info", section=".xdata$answer.function", offset=0U, external=false),
        X86Symbol(name="unused", section=".text$unused.function", offset=0U, external=true)
    ], relocations=[
        X86Relocation(section=".pdata$answer.function", offset=0U, kind=X86RelocationKind.Addr32NB, symbol="answer", addend=0L),
        X86Relocation(section=".pdata$answer.function", offset=4U, kind=X86RelocationKind.Addr32NB, symbol="answer", addend=6L),
        X86Relocation(section=".pdata$answer.function", offset=8U, kind=X86RelocationKind.Addr32NB, symbol="$answer.unwind.info", addend=0L)
    ]);
}

func main(argc: Int, ptr argv: String) -> Int {
    let object = fixture();
    let bytes = coff_object(object)?;
    catch(err) { print("FAIL: sectioned COFF write"); return 1; }

    let result = read_coff(bytes);
    if (result.object is null) { print("FAIL:", result.message); return 1; }

    let decoded: CoffObject = result.object;
    if (decoded.sections.length() != 5 || decoded.symbols.length() != 7 || decoded.symbol_map.length() != 11 ||
        decoded.sections[0].selection != 1U || decoded.sections[1].selection != 5U ||
        decoded.sections[1].parent != 0 || decoded.sections[2].parent != 1 ||
        !coff_name_matches(decoded, decoded.sections[4].name, "/123")) {
        print("FAIL: section auxiliaries or escaped section name");
        return 1;
    }

    for (let r = 0; r < 3; r++) {
        let target = decoded.sections[1].relocs[r].symbol;
        let expected = "answer";
        if (r == 2) { expected = "$answer.unwind.info"; }
        if (!coff_name_matches(decoded, decoded.symbols[target].name, expected) ||
            decoded.symbols[target].table_index != 8 + (r / 2)) {
            print("FAIL: relocation used a dense index instead of a raw symbol index");
            return 1;
        }
    }

    let image = write_pe([decoded], PeOptions(entry="answer", exports=[PeExport(name="answer")], gc_sections=true));
    if (image.image is null) { print("FAIL: sectioned COFF link"); return 1; }

    let linked: PeImage = image.image;
    let placed = linked.layout.placements[0];
    if (placed[0].section <= 0 || placed[1].section <= 0 || placed[2].section <= 0 || placed[3].section != 0) {
        print("FAIL: code and associative unwind collection");
        return 1;
    }

    let invalid = fixture();
    invalid.sections[0].comdat = 7U;
    if (!rejected(invalid)) { return 1; }

    invalid = fixture();
    invalid.sections[1].parent = "absent";
    if (!rejected(invalid)) { return 1; }

    invalid = fixture();
    invalid.sections[1].parent = invalid.sections[1].name;
    if (!rejected(invalid)) { return 1; }

    invalid = fixture();
    invalid.sections[1].parent = invalid.sections[2].name;
    if (!rejected(invalid)) { return 1; }

    invalid = fixture();
    invalid.sections[1].parent = invalid.sections[4].name;

    if (!rejected(invalid)) { return 1; }

    invalid = fixture();
    invalid.symbols[0].name = "bad\0name";
    if (!rejected(invalid)) { return 1; }

    // reversed relocation input keeps each section's own record order, with no all-section rescans.
    let many = X86Object(sections=[], symbols=[], relocations=[]);
    for (let s = 0; s < 4096; s++) {
        let name = ".text$section." + s;
        let symbol = "function." + s;
        many.sections.append(X86CodeSection(name=name, bytes=[Byte(0), Byte(0), Byte(0), Byte(0)], alignment=4, executable=true, writable=false, comdat=1U));
        many.symbols.append(X86Symbol(name=symbol, section=name, offset=0U, external=true));
    }

    for (let back = 4095; back >= 0; back--) {
        many.relocations.append(X86Relocation(section=".text$section." + back, offset=0U, kind=X86RelocationKind.Rel32, symbol="function." + ((back + 1) % 4096), addend=0L));
    }

    let plan = coff_plan(many)?;
    catch(err) { return 1; }

    let stress = coff_object(many)?;
    catch(err) { return 1; }

    let check = read_coff(stress);
    if (check.object is null) { return 1; }

    let checked_object: CoffObject = check.object;
    if (checked_object.sections.length() != 4096) { return 1; }

    for (let sec = 0; sec < 4096; sec++) {
        if (plan.counts[sec] != 1 || plan.heads[sec] != 4095 - sec ||
            !coff_name_matches(checked_object, checked_object.symbols[checked_object.sections[sec].relocs[0].symbol].name, "function." + ((sec + 1) % 4096))) {
            print("FAIL: indexed section relocation groups");
            return 1;
        }
    }

    if (argc == 3) {
        let output = file.create(argv[1])?;
        catch(err) { return 1; }

        output.write_bytes(bytes)?;
        catch(err) { output.close(); return 1; }

        output.close();
        let executable = file.create(argv[2])?;
        catch(err) { return 1; }

        executable.write_bytes(linked.bytes)?;
        catch(err) { executable.close(); return 1; }

        executable.close();
    }

    print("PASS: indexed COFF sections, long names and COMDAT auxiliaries");
    return 0;
}
