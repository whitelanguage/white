// src/linker/rc.wl
import "file"
import "sys"
import "strings"
import read_link_input from "inputs.wl"
import PeResource from "pe/model.wl"
import pe_icon_resources from "pe/icons.wl"


enum RcKind { Word, Text, Comma, End }
struct RcToken(kind: RcKind = RcKind.End, text: String = "", line: Int = 1)
struct RcScan(tokens: Vector(RcToken) = [], message: String = "", line: Int = 1)
struct RcInput(resource: PeResource, path: String, icon: Bool, line: Int)
struct RcScript(inputs: Vector(RcInput) = [], message: String = "", line: Int = 1)
struct RcResources(resources: Vector(PeResource) = [], next_icon: UInt32 = 1U, message: String = "")

func rc_resource_size(resources: Vector(PeResource)) -> Long {
    let size = 0L;
    for (let i = 0; i < resources.length(); i++) { size += Long(resources[i].bytes.length()); }

    return size;
}

func is_rc_name(path: String) -> Bool {
    let len = path.length();
    return len >= 3 && path[len - 3] == '.' && (path[len - 2] == 'r' || path[len - 2] == 'R') &&
        (path[len - 1] == 'c' || path[len - 1] == 'C');
}

func rc_upper(text: String) -> String {
    let builder = strings.Builder(text.length());
    for (let i = 0; i < text.length(); i++) {
        let byte = Int(text[i]);
        if (byte >= 97 && byte <= 122) { byte -= 32; }
        builder.write_byte(Byte(byte))?;
        catch(err) { return ""; }
    }

    let result = builder.build()?;
    catch(err) { return ""; }

    return result;
}

func rc_word(byte: Byte) -> Bool {
    return (byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z') ||
        (byte >= '0' && byte <= '9') || byte == '_';
}

func rc_scan(text: String) -> RcScan {
// tokenize Windows .rc scripts using RC quoting and escape rules
    if (text.length() > 16777216 || !text.is_valid_utf8()) {
        return RcScan(message="Expected a UTF-8 resource script of at most 16 MiB");
    }

    let result = RcScan();
    let i = 0;
    if (text.length() >= 3 && text[0] == Byte(239) && text[1] == Byte(187) && text[2] == Byte(191)) { i = 3; }

    let line = 1;

    while (i < text.length()) {
        let byte = text[i];
        if (byte == '\n') {
            line++;
            i++;
            continue;
        }

        if (byte == ' ' || byte == '\t' || byte == '\r') {
            i++;
            continue;
        }

        if (byte == '/' && i + 1 < text.length()) {
            if (text[i + 1] == '/') {
                while (i < text.length() && text[i] != '\n') { i++; }

                continue;
            }

            if (text[i + 1] == '*') {
                let start = line;
                i += 2;
                while (i + 1 < text.length() && !(text[i] == '*' && text[i + 1] == '/')) {
                    if (text[i] == '\n') { line++; }

                    i++;
                }

                if (i + 1 >= text.length()) { return RcScan(message="Unterminated resource comment", line=start); }

                i += 2;
                continue;
            }
        }

        if (result.tokens.length() >= 262144) { return RcScan(message="Too many resource tokens", line=line); }
        if (byte == ',') {
            result.tokens.append(RcToken(RcKind.Comma, ",", line));
            i++;
            continue;
        }

        if (byte == '"') {
            let builder = strings.Builder(64);
            let closed = false;
            i++;
            while (i < text.length()) {
                let ch = text[i];
                i++;
                if (ch == '"') {
                    if (i < text.length() && text[i] == '"') { i++; }
                    else {
                        closed = true;
                        break;
                    }
                } else if (ch == '\\') {
                    if (i >= text.length()) { break; }
                    ch = text[i];
                    i++;
                    if (ch == 'n') { ch = Byte(10); }
                    else if (ch == 'r') { ch = Byte(13); }
                    else if (ch == 't') { ch = Byte(9); }
                    else if (ch != '\\' && ch != '"') {
                        return RcScan(message="Unsupported resource string escape, use / or doubled backslashes in paths", line=line);
                    }
                }

                if (ch == Byte(0) || ch == Byte(10) || ch == Byte(13)) {
                    return RcScan(message="Resource names and paths cannot contain NUL or newlines", line=line);
                }

                builder.write_byte(ch)?;
                catch(err) { return RcScan(message="Could not allocate resource string", line=line); }
            }

            if (!closed) { return RcScan(message="Unterminated resource string", line=line); }

            let value = builder.build()?;
            catch(err) { return RcScan(message="Invalid UTF-8 resource string", line=line); }

            result.tokens.append(RcToken(RcKind.Text, value, line));
            continue;
        }

        if (rc_word(byte)) {
            let start = i;
            while (i < text.length() && rc_word(text[i])) { i++; }

            if (i - start > 65535) { return RcScan(message="Resource token exceeds 65535 bytes", line=line); }
            result.tokens.append(RcToken(RcKind.Word, text.slice(start, i), line));
            continue;
        }

        return RcScan(message="Unsupported resource syntax, preprocessing and expressions are not supported", line=line);
    }

    result.tokens.append(RcToken(line=line));

    return result;
}

func rc_number(token: RcToken) -> Optional(UInt32) {
    if (token.kind != RcKind.Word || token.text.length() == 0) { return null; }

    let base = 10;
    let start = 0;
    if (token.text.length() > 1 && token.text[0] == '0') {
        base = 8;
        if (token.text[1] == 'x' || token.text[1] == 'X') {
            base = 16;
            start = 2;
        }
    }

    if (start == token.text.length()) { return null; }

    let value = 0U;
    for (let i = start; i < token.text.length(); i++) {
        let digit = Int(token.text[i]) - 48;
        if (token.text[i] >= 'a' && token.text[i] <= 'f') { digit = Int(token.text[i]) - 87; }
        if (token.text[i] >= 'A' && token.text[i] <= 'F') { digit = Int(token.text[i]) - 55; }
        if (digit < 0 || digit >= base || value > (65535U - UInt32(digit)) / UInt32(base)) { return null; }

        value = value * UInt32(base) + UInt32(digit);
    }

    return value;
}

func parse_rc(text: String) -> RcScript {
// parse .rc resource declarations without reading referenced asset files
    let scan = rc_scan(text);
    if (scan.message.length() != 0) { return RcScript(message=scan.message, line=scan.line); }

    let tokens = scan.tokens;
    let result = RcScript();
    let language = 0U;
    let i = 0;
    while (tokens[i].kind != RcKind.End) {
        let token = tokens[i];
        if (token.kind == RcKind.Word && rc_upper(token.text) == "LANGUAGE") {
            if (tokens.length() - i < 4) { return RcScript(message="Expected LANGUAGE primary, sublanguage", line=token.line); }

            let primary = rc_number(tokens[i + 1]);
            let sub = rc_number(tokens[i + 3]);
            if (primary is null || sub is null || tokens[i + 2].kind != RcKind.Comma) {
                return RcScript(message="Expected numeric LANGUAGE primary, sublanguage", line=token.line);
            }
            if (primary > 1023U || sub > 63U) { return RcScript(message="Resource language is out of range", line=token.line); }

            language = primary | (sub << 10U);
            i += 4;
            continue;
        }

        if (tokens.length() - i < 3) { return RcScript(message="Expected resource identifier, type and filename", line=token.line); }

        let id = 0U;
        let name = "";
        let number = rc_number(token);
        if (number is !null) { id = number; }
        else if (token.kind == RcKind.Word && !(token.text[0] >= '0' && token.text[0] <= '9')) {
            name = rc_upper(token.text);
        } else { return RcScript(message="Invalid resource identifier", line=token.line); }

        if (number is null && name.length() == 0) { return RcScript(message="Resource name cannot be empty", line=token.line); }

        let kind = tokens[i + 1];
        let icon = kind.kind == RcKind.Word && rc_upper(kind.text) == "ICON";
        let manifest = rc_number(kind);
        if (!icon && (manifest is null || manifest != 24U)) {
            return RcScript(message="Unsupported resource type, this subset accepts ICON and numeric type 24 (manifest)", line=kind.line);
        }

        let path = tokens[i + 2];
        if (path.kind != RcKind.Text || path.text.length() == 0 || path.text.length() > 32767) {
            return RcScript(message="Expected a quoted resource filename", line=path.line);
        }

        result.inputs.append(RcInput(PeResource(kind=24U, id=id, name=name, language=language), path.text, icon, token.line));
        i += 3;
    }

    return result;
}

func rc_path(script: String, path: String) -> String {
// resolve relative asset paths against the .rc script's directory
    let name = path;
    if (sys.OS != sys.Os.Windows) {
        let builder = strings.Builder(path.length());
        for (let i = 0; i < path.length(); i++) {
            let byte = path[i];
            if (byte == '\\') { byte = Byte(47); }
            builder.write_byte(byte)?;
            catch(err) { return ""; }
        }

        name = builder.build()?;
        catch(err) { return ""; }
    }

    if (name.starts_with("/") || name.starts_with("\\") || (name.length() > 1 && name[1] == ':')) { return name; }

    for (let i = script.length() - 1; i >= 0; i--) {
        if (script[i] == '/' || script[i] == '\\') { return script.slice(0, i + 1) + name; }
    }

    return name;
}

func read_rc(path: String, first_icon: UInt32) -> RcResources {
// parse an .rc script and load all referenced icon/manifest assets into memory
    let input = file.File(path, "rb");
    if (!input.is_open()) { return RcResources(message="Could not open resource script '" + path + "'"); }

    let text = input.read_all()?;
    catch(err) {
        input.close();
        return RcResources(message="Could not read resource script '" + path + "'");
    }

    input.close();
    let script = parse_rc(text);
    if (script.message.length() != 0) { return RcResources(message=path + ":" + script.line + ": " + script.message); }

    let result = RcResources(next_icon=first_icon);
    let payload = 0L;
    for (let i = 0; i < script.inputs.length(); i++) {
        let request = script.inputs[i];
        let source = path + ":" + request.line;
        let loaded = read_link_input(rc_path(path, request.path));
        if (loaded.missing || loaded.message.length() != 0) {
            return RcResources(message=source + ": Could not read resource file '" + request.path + "' (" + loaded.path + ")");
        }

        let resource = request.resource;

        resource.source = source;
        if (request.icon) {
            let icons = pe_icon_resources(loaded.bytes, resource, result.next_icon);
            if (icons.message.length() != 0) { return RcResources(message=source + ": " + icons.message); }
            if (icons.resources.length() > 65535 - result.resources.length()) {
                return RcResources(message=source + ": PE resource count exceeds 65535");
            }
            payload += rc_resource_size(icons.resources);
            if (payload > 2147483647L) { return RcResources(message=source + ": Resource payload exceeds the image range"); }
            for (let image = 0; image < icons.resources.length(); image++) { result.resources.append(icons.resources[image]); }
            result.next_icon = icons.next_id;
        } else {
            if (loaded.bytes.length() == 0) { return RcResources(message=source + ": Manifest file is empty"); }
            if (result.resources.length() >= 65535) { return RcResources(message=source + ": PE resource count exceeds 65535"); }
            payload += Long(loaded.bytes.length());
            if (payload > 2147483647L) { return RcResources(message=source + ": Resource payload exceeds the image range"); }
            resource.bytes = loaded.bytes;
            result.resources.append(resource);
        }
    }

    return result;
}
