// src/linker/rc_version.wl
import "strings"
import RcKind, RcToken, rc_number, rc_upper from "rc_tokens.wl"
import PeVersionInfo, PeVersionTable, PeVersionString, pe_version_data, pe_version_cut, pe_version_locale from "pe/version.wl"


struct RcVersion(bytes: Vector(Byte) = [], next: Int = 0, message: String = "", line: Int = 1)
struct RcVersionState(tokens: Vector(RcToken), at: Int, info: PeVersionInfo = PeVersionInfo(), message: String = "", line: Int = 1)

func rc_version_token(state: RcVersionState) -> RcToken {
    if (state.at >= state.tokens.length()) { return RcToken(line=state.line); }

    return state.tokens[state.at];
}

func rc_version_error(ref state: RcVersionState, message: String) -> Void {
    if (state.message.length() != 0) { return; }

    state.line = rc_version_token(state).line;
    state.message = message;
}

func rc_version_expect(ref state: RcVersionState, kind: RcKind, message: String) -> Bool {
    if (rc_version_token(state).kind != kind) {
        rc_version_error(ref state, message);
        return false;
    }

    state.at++;
    return true;
}

func rc_version_int(ref state: RcVersionState, maximum: UInt32) -> UInt32 {
    let value = rc_number(rc_version_token(state), maximum, true);
    if (value is null) {
        rc_version_error(ref state, "Expected a VERSIONINFO integer within its field range");
        return 0U;
    }

    state.at++;
    return value;
}

func rc_version_text(ref state: RcVersionState) -> String {
    let token = rc_version_token(state);
    if (token.kind != RcKind.Text) {
        rc_version_error(ref state, "Expected quoted VERSIONINFO text");
        return "";
    }

    state.at++;
    return token.text;
}

func rc_version_word(ref state: RcVersionState, word: String) -> Bool {
    let token = rc_version_token(state);
    if (token.kind != RcKind.Word || rc_upper(token.text) != word) {
        rc_version_error(ref state, "Expected " + word + " in VERSIONINFO");
        return false;
    }

    state.at++;
    return true;
}

func rc_version_value(ref state: RcVersionState) -> PeVersionString {
// join adjacent RC string fragments while preserving comma-separated NUL delimiters
    let key = rc_version_text(ref state);
    let values: Vector(String) = [];
    if (!rc_version_expect(ref state, RcKind.Comma, "Expected ',' after VERSIONINFO VALUE key")) { return PeVersionString(key, values); }

    while (state.message.length() == 0) {
        let builder = strings.Builder(64);
        if (rc_version_token(state).kind != RcKind.Text) {
            rc_version_error(ref state, "Expected quoted VERSIONINFO VALUE text");
            break;
        }

        while (rc_version_token(state).kind == RcKind.Text) {
            let text = pe_version_cut(rc_version_text(ref state));
            builder.write(text)?;
            catch(err) {
                rc_version_error(ref state, "Could not allocate VERSIONINFO string");
                break;
            }
        }

        let text = builder.build()?;
        catch(err) {
            rc_version_error(ref state, "Could not allocate VERSIONINFO string");
            break;
        }

        values.append(text);
        if (rc_version_token(state).kind != RcKind.Comma) { break; }

        state.at++;
    }

    return PeVersionString(key, values);
}

func rc_version_strings(ref state: RcVersionState) -> Void {
// cap BLOCK nesting depth to prevent stack growth on malformed scripts
    if (state.info.has_strings) {
        rc_version_error(ref state, "Duplicate StringFileInfo block");
        return;
    }

    state.info.has_strings = true;
    if (!rc_version_expect(ref state, RcKind.Begin, "Expected BEGIN after StringFileInfo")) { return; }

    let locales: Dict(UInt32, Bool) = Dict();

    while (state.message.length() == 0 && rc_version_token(state).kind != RcKind.Finish) {
        if (!rc_version_word(ref state, "BLOCK")) { return; }

        let key = rc_version_text(ref state);
        let locale = pe_version_locale(key);
        if (locale is null) {
            rc_version_error(ref state, "String table key must contain eight hexadecimal digits");
            return;
        }

        if (locales.contains_key(locale)) {
            rc_version_error(ref state, "Duplicate VERSIONINFO string table");
            return;
        }

        locales.put(locale, true);
        if (!rc_version_expect(ref state, RcKind.Begin, "Expected BEGIN after string table key")) { return; }

        let table = PeVersionTable(key);
        let keys: Dict(String, Bool) = Dict();

        while (state.message.length() == 0 && rc_version_token(state).kind != RcKind.Finish) {
            if (!rc_version_word(ref state, "VALUE")) { return; }

            let value = rc_version_value(ref state);
            if (state.message.length() != 0) { return; }
            if (value.key.length() == 0 || value.key != pe_version_cut(value.key) || keys.contains_key(value.key)) {
                rc_version_error(ref state, "Empty, NUL-containing or duplicate VERSIONINFO string key");
                return;
            }

            keys.put(value.key, true);
            table.strings.append(value);
        }

        if (!rc_version_expect(ref state, RcKind.Finish, "Expected END after VERSIONINFO string table")) { return; }

        state.info.tables.append(table);
    }

    rc_version_expect(ref state, RcKind.Finish, "Expected END after StringFileInfo");
}

func rc_version_vars(ref state: RcVersionState) -> Void {
    if (state.info.has_vars) {
        rc_version_error(ref state, "Duplicate VarFileInfo block");
        return;
    }

    state.info.vars_first = !state.info.has_strings;
    state.info.has_vars = true;
    if (!rc_version_expect(ref state, RcKind.Begin, "Expected BEGIN after VarFileInfo")) { return; }
    if (rc_version_token(state).kind != RcKind.Finish) {
        if (!rc_version_word(ref state, "VALUE")) { return; }

        let key = rc_version_text(ref state);
        if (key != "Translation") {
            rc_version_error(ref state, "Expected Translation in VarFileInfo");
            return;
        }

        if (!rc_version_expect(ref state, RcKind.Comma, "Expected ',' after Translation")) { return; }

        state.info.has_translation = true;
        let known: Dict(UInt32, Bool) = Dict();

        while (state.message.length() == 0) {
            let language = rc_version_int(ref state, 65535U);
            if (!rc_version_expect(ref state, RcKind.Comma, "Expected language, codepage translation pair")) { return; }

            let codepage = rc_version_int(ref state, 65535U);
            if (state.message.length() != 0) { return; }

            let pair = language | (codepage << 16U);
            if (known.contains_key(pair)) {
                rc_version_error(ref state, "Duplicate VERSIONINFO translation pair");
                return;
            }

            known.put(pair, true);
            state.info.translations.append(pair);
            if (rc_version_token(state).kind != RcKind.Comma) { break; }

            state.at++;
        }
    }

    rc_version_expect(ref state, RcKind.Finish, "Expected END after VarFileInfo Translation");
}

func rc_version_fixed(ref state: RcVersionState) -> Void {
    let seen: Dict(String, Bool) = Dict();
    while (state.message.length() == 0 && rc_version_token(state).kind != RcKind.Begin) {
        let token = rc_version_token(state);
        let name = rc_upper(token.text);
        if (token.kind != RcKind.Word || seen.contains_key(name)) {
            rc_version_error(ref state, "Expected an unrepeated fixed VERSIONINFO field or BEGIN");
            return;
        }

        state.at++;
        seen.put(name, true);
        if (name == "FILEVERSION" || name == "PRODUCTVERSION") {
            let parts: Vector(UInt32) = [0U, 0U, 0U, 0U];
            parts[0] = rc_version_int(ref state, 65535U);
            for (let count = 1; count < 4 && rc_version_token(state).kind == RcKind.Comma && state.message.length() == 0; count++) {
                state.at++;
                parts[count] = rc_version_int(ref state, 65535U);
            }
            let index = 0;
            if (name == "PRODUCTVERSION") { index = 2; }
            state.info.fixed[index] = (parts[0] << 16U) | parts[1];
            state.info.fixed[index + 1] = (parts[2] << 16U) | parts[3];
        } else {
            let index = -1;
            if (name == "FILEFLAGSMASK") { index = 4; }
            if (name == "FILEFLAGS") { index = 5; }
            if (name == "FILEOS") { index = 6; }
            if (name == "FILETYPE") { index = 7; }
            if (name == "FILESUBTYPE") { index = 8; }
            if (index < 0) {
                rc_version_error(ref state, "Unsupported fixed VERSIONINFO field '" + token.text + "'");
                return;
            }
            let value = rc_version_int(ref state, 4294967295U);
            while (rc_version_token(state).kind == RcKind.Pipe && state.message.length() == 0) {
                state.at++;
                value |= rc_version_int(ref state, 4294967295U);
            }
            state.info.fixed[index] = value;
        }
    }
}

func parse_rc_version(tokens: Vector(RcToken), start: Int) -> RcVersion {
// parse a VERSIONINFO fixed-header and BLOCK tree
    if (start < 0 || start >= tokens.length()) { return RcVersion(message="Missing VERSIONINFO body"); }

    let state = RcVersionState(tokens=tokens, at=start, line=tokens[start].line);
    rc_version_fixed(ref state);
    if (state.message.length() == 0 && rc_version_expect(ref state, RcKind.Begin, "Expected BEGIN in VERSIONINFO")) {
        while (state.message.length() == 0 && rc_version_token(state).kind != RcKind.Finish) {
            if (!rc_version_word(ref state, "BLOCK")) { break; }

            let key = rc_version_text(ref state);
            if (key == "StringFileInfo") { rc_version_strings(ref state); }
            else if (key == "VarFileInfo") { rc_version_vars(ref state); }
            else { rc_version_error(ref state, "Unsupported VERSIONINFO block '" + key + "'"); }
        }

        rc_version_expect(ref state, RcKind.Finish, "Expected END in VERSIONINFO");
    }

    if (state.message.length() != 0) { return RcVersion(message=state.message, line=state.line); }

    let encoded = pe_version_data(state.info);

    return RcVersion(bytes=encoded.bytes, next=state.at, message=encoded.message, line=tokens[start].line);
}
