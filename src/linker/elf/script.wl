// src/linker/elf/script.wl
import * from "input_model.wl"


func elf_script_space(byte: Byte) -> Bool {
    return byte == Byte(32) || (byte >= Byte(9) && byte <= Byte(13));
}

func elf_script_tokens(text: String) -> ElfScriptTokens {
// parse GNU ld linker script tokens (INPUT, GROUP, AS_NEEDED)
    if (text.length() > 1048576) { return ElfScriptTokens(message="ELF input script exceeds 1 MiB"); }

    for (let i = 0; i < text.length(); i++) {
        if (text[i] == Byte(0)) { return ElfScriptTokens(message="NUL byte in ELF input script"); }
    }

    let result = ElfScriptTokens();
    let at = 0;
    while (at < text.length()) {
        let byte = text[at];
        if (elf_script_space(byte)) {
            at++;
            continue;
        }

        if (at + 1 < text.length() && byte == '/' && text[at + 1] == '*') {
            at += 2;
            while (at + 1 < text.length() && !(text[at] == '*' && text[at + 1] == '/')) {
                at++;
            }

            if (at + 1 >= text.length()) { return ElfScriptTokens(message="Unterminated ELF script comment"); }

            at += 2;
            continue;
        }

        let token = "";
        let quoted = byte == Byte(34) || byte == Byte(39);
        if quoted {
            let begin = at + 1;
            at = begin;
            while (at < text.length() && text[at] != byte) {
                at++;
            }
            if (at == text.length()) { return ElfScriptTokens(message="Unterminated ELF script filename"); }
            token = text.slice(begin, at);
            at++;
            if (at < text.length() && !elf_script_space(text[at]) && text[at] != '(' &&
                text[at] != ')' && text[at] != ',' && text[at] != ';' &&
                !(at + 1 < text.length() && text[at] == '/' && text[at + 1] == '*')) {
                return ElfScriptTokens(message="Expected a separator after ELF script filename");
            }
        } else if (byte == '(' || byte == ')' || byte == ',' || byte == ';') {
            token = text.slice(at, at + 1);
            at++;
        } else {
            let begin = at;
            while (at < text.length() && !elf_script_space(text[at]) && text[at] != '(' &&
                text[at] != ')' && text[at] != ',' && text[at] != ';') {
                if (text[at] == Byte(34) || text[at] == Byte(39)) { return ElfScriptTokens(message="Quote inside unquoted ELF script filename"); }
                if (at + 1 < text.length() && text[at] == '/' && text[at + 1] == '*') { break; }
                at++;
            }
            token = text.slice(begin, at);
        }

        if (token.length() == 0) { return ElfScriptTokens(message="Empty ELF script filename"); }
        if (result.items.length() >= 16384) { return ElfScriptTokens(message="Too many ELF script tokens"); }

        result.items.append(ElfScriptToken(token, quoted));
    }

    return result;
}

func elf_script_word(tokens: Vector(ElfScriptToken), at: Int, word: String) -> Bool {
    return at < tokens.length() && !tokens[at].quoted && tokens[at].text == word;
}

func elf_script_list(tokens: Vector(ElfScriptToken), ref at: Int, items: Vector(ElfScriptRef), group: Bool, needed: Bool, depth: Int) -> String {
// parse an INPUT/GROUP/AS_NEEDED linker script into ordered ElfInput requests
    if (depth > 64) { return "ELF script nesting exceeds 64 levels"; }
    if (!elf_script_word(tokens, at, "(")) { return "Expected '(' in ELF input script"; }

    at++;
    if group { items.append(ElfScriptRef(group=1)); }

    while (at < tokens.length() && !elf_script_word(tokens, at, ")")) {
        if (elf_script_word(tokens, at, ",")) {
            at++;
            continue;
        }

        if (elf_script_word(tokens, at, "AS_NEEDED")) {
            at++;
            let message = elf_script_list(tokens, ref at, items, false, true, depth + 1);
            if (message.length() != 0) { return message; }

            continue;
        }

        if (elf_script_word(tokens, at, "(") || elf_script_word(tokens, at, ";") ||
            elf_script_word(tokens, at, "GROUP") || elf_script_word(tokens, at, "INPUT")) {
            return "Unsupported nested command in ELF input script";
        }

        items.append(ElfScriptRef(name=tokens[at].text, as_needed=needed));
        at++;
    }

    if (at == tokens.length()) { return "Expected ')' in ELF input script"; }

    at++;
    if group { items.append(ElfScriptRef(group=2)); }

    return "";
}

func parse_elf_script(text: String, machine: UInt32) -> ElfScript {
// expand nested GNU ld scripts like libc.so while preserving GROUP/AS_NEEDED scopes
    if (machine != 62U && machine != 183U) { return ElfScript(message="ELF script requires an x64 or AArch64 target"); }

    let scanned = elf_script_tokens(text);
    if (scanned.message.length() != 0) { return ElfScript(message=scanned.message); }

    let tokens = scanned.items;
    let result = ElfScript();
    let at = 0;
    while (at < tokens.length()) {
        if (elf_script_word(tokens, at, ";")) {
            at++;
            continue;
        }

        if (elf_script_word(tokens, at, "INPUT") || elf_script_word(tokens, at, "GROUP")) {
            let group = elf_script_word(tokens, at, "GROUP");
            at++;
            let message = elf_script_list(tokens, ref at, result.items, group, false, 0);
            if (message.length() != 0) { return ElfScript(message=message); }
        } else if (elf_script_word(tokens, at, "OUTPUT_FORMAT")) {
            at++;
            if (!elf_script_word(tokens, at, "(")) { return ElfScript(message="Expected '(' after OUTPUT_FORMAT"); }
            at++;
            let formats: Vector(String) = [];
            while (at < tokens.length() && !elf_script_word(tokens, at, ")")) {
                if (formats.length() != 0) {
                    if (!elf_script_word(tokens, at, ",")) { return ElfScript(message="Expected ',' in OUTPUT_FORMAT"); }
                    at++;
                }
                if (at == tokens.length() || elf_script_word(tokens, at, ")") || elf_script_word(tokens, at, "(")) {
                    return ElfScript(message="Expected an ELF output format");
                }
                formats.append(tokens[at].text);
                at++;
            }
            if (at == tokens.length() || (formats.length() != 1 && formats.length() != 3)) {
                return ElfScript(message="OUTPUT_FORMAT requires one or three formats");
            }
            at++;
            let chosen = formats[formats.length() - 1];
            if ((machine == 62U && chosen != "elf64-x86-64") ||
                (machine == 183U && chosen != "elf64-littleaarch64")) {
                return ElfScript(message="ELF script output format does not match the target");
            }
        } else {
            return ElfScript(message="Unsupported ELF input script command '" + tokens[at].text + "'");
        }
    }

    if (result.items.length() == 0) { return ElfScript(message="ELF input script has no inputs"); }

    return result;
}
