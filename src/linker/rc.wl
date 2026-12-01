// src/linker/rc.wl
import "file"
import "sys"
import "strings"
import read_link_input from "inputs.wl"
import PeResource from "pe/model.wl"
import pe_icon_resources from "pe/icons.wl"
import RcKind, RcToken, rc_scan, rc_number, rc_upper from "rc_tokens.wl"
import parse_rc_version from "rc_version.wl"
import LINK_BUFFER_MAX from "limits.wl"


struct RcInput(resource: PeResource, path: String, icon: Bool, line: Int, embedded: Bool = false)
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
        if (kind.kind == RcKind.Word && rc_upper(kind.text) == "VERSIONINFO") {
            if (id != 1U || name.length() != 0) {
                return RcScript(message="VERSIONINFO requires numeric resource identifier 1", line=token.line);
            }

            let version = parse_rc_version(tokens, i + 2);
            if (version.message.length() != 0) { return RcScript(message=version.message, line=version.line); }

            result.inputs.append(RcInput(PeResource(kind=16U, id=id, language=language, bytes=version.bytes), "", false, token.line, true));
            i = version.next;
            continue;
        }

        let icon = kind.kind == RcKind.Word && rc_upper(kind.text) == "ICON";
        let manifest = rc_number(kind);
        if (!icon && (manifest is null || manifest != 24U)) {
            return RcScript(message="Unsupported resource type, this subset accepts ICON, VERSIONINFO and numeric type 24 (manifest)", line=kind.line);
        }

        let path = tokens[i + 2];
        if (path.kind != RcKind.Text || path.text.length() == 0 || path.text.length() > 32767) {
            return RcScript(message="Expected a quoted resource filename", line=path.line);
        }

        for (let byte = 0; byte < path.text.length(); byte++) {
            if (path.text[byte] == Byte(0) || path.text[byte] == Byte(10) || path.text[byte] == Byte(13)) {
                return RcScript(message="Resource filenames cannot contain NUL or line breaks", line=path.line);
            }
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
        if (request.embedded) {
            if (result.resources.length() >= 65535) { return RcResources(message=source + ": PE resource count exceeds 65535"); }

            payload += Long(request.resource.bytes.length());
            if (payload > Long(LINK_BUFFER_MAX)) { return RcResources(message=source + ": Resource payload exceeds the image range"); }

            let resource = request.resource;

            resource.source = source;
            result.resources.append(resource);
            continue;
        }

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
            if (payload > Long(LINK_BUFFER_MAX)) { return RcResources(message=source + ": Resource payload exceeds the image range"); }
            for (let image = 0; image < icons.resources.length(); image++) { result.resources.append(icons.resources[image]); }
            result.next_icon = icons.next_id;
        } else {
            if (loaded.bytes.length() == 0) { return RcResources(message=source + ": Manifest file is empty"); }
            if (result.resources.length() >= 65535) { return RcResources(message=source + ": PE resource count exceeds 65535"); }
            payload += Long(loaded.bytes.length());
            if (payload > Long(LINK_BUFFER_MAX)) { return RcResources(message=source + ": Resource payload exceeds the image range"); }
            resource.bytes = loaded.bytes;
            result.resources.append(resource);
        }
    }

    return result;
}
