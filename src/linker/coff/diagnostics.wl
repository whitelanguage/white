// src/linker/coff/diagnostics.wl
import CoffObject, CoffSpan from "model.wl"
import CoffArchive from "archive_model.wl"
import CoffLinkError from "link_model.wl"


func coff_display_name(bytes: Vector(Byte), name: CoffSpan) -> String {
// sanitize raw object/symbol bytes before formatting diagnostics
    if (name.offset < 0 || name.size < 0 || name.offset > bytes.length() || name.size > bytes.length() - name.offset) {
        return "<invalid name>";
    }

    let text = "";
    let hex = "0123456789abcdef";

    for (let i = 0; i < name.size && i < 120; i++) {
        let byte = Int(bytes[name.offset + i]);
        if (byte >= 32 && byte < 127 && byte != 39 && byte != 92) {
            text += String(Char(byte));
        } else {
            text += "\\x" + String(Char(hex[byte >> 4])) + String(Char(hex[byte & 15]));
        }
    }

    if (name.size > 120) { text += "..."; }
    return text;
}

func coff_archive_source(archive: CoffArchive, member: Int) -> String {
    let path = archive.source;
    if (path.length() == 0) { path = "<archive>"; }

    return path + "(" + coff_display_name(archive.bytes, archive.members[member].name) + ")";
}

func coff_object_source(objects: Vector(CoffObject), id: Int) -> String {
    if (id >= 0 && id < objects.length() && objects[id].source.length() != 0) {
        return "'" + objects[id].source + "'";
    }

    return "Object " + id;
}

func coff_error_location(objects: Vector(CoffObject), id: Int, section: Int, symbol: Int, offset: UInt32, file_offset: Bool = false) -> String {
    let text = coff_object_source(objects, id);
    if (id < 0 || id >= objects.length()) {
        if (offset != 0U) { text += ", offset " + offset; }
        return text;
    }

    let object = objects[id];
    if (section >= 0 && section < object.sections.length()) {
        text += ", section '" + coff_display_name(object.bytes, object.sections[section].name) + "'";
        if (!file_offset) { text += " +" + offset; }
    }

    if file_offset {
        text += ", input byte " + offset;
    } else if (section < 0 && offset != 0U) {
        text += ", offset " + offset;
    }

    if (symbol >= 0 && symbol < object.symbols.length()) {
        text += ", symbol '" + coff_display_name(object.bytes, object.symbols[symbol].name) + "'";
    }

    return text;
}

func coff_link_diagnostic(objects: Vector(CoffObject), diagnostic: CoffLinkError) -> String {
// format link diagnostics using the conflicting object/symbol refs recorded by the resolver
    let text = coff_error_location(objects, diagnostic.object, diagnostic.section, diagnostic.symbol, diagnostic.offset, diagnostic.file_offset) + ": " + diagnostic.message;
    if (diagnostic.other.object >= 0) {
        text += "\n    related: " + coff_error_location(objects, diagnostic.other.object, -1, diagnostic.other.symbol, 0U);
    }

    return text;
}
