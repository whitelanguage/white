// src/linker/rc_tokens.wl
import "strings"


enum RcKind { Word, Text, Comma, End, Begin, Finish, Pipe }
struct RcToken(kind: RcKind = RcKind.End, text: String = "", line: Int = 1)
struct RcScan(tokens: Vector(RcToken) = [], message: String = "", line: Int = 1)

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
        if (byte == '{' || byte == '}' || byte == '|') {
            let kind = RcKind.Begin;
            if (byte == '}') { kind = RcKind.Finish; }
            if (byte == '|') { kind = RcKind.Pipe; }
            result.tokens.append(RcToken(kind, text.slice(i, i + 1), line));
            i++;
            continue;
        }

        if (byte == ',') {
            result.tokens.append(RcToken(RcKind.Comma, ",", line));
            i++;
            continue;
        }

        if (byte == '"' || (byte == 'L' && i + 1 < text.length() && text[i + 1] == '"')) {
            let builder = strings.Builder(64);
            let closed = false;
            if (byte == 'L') { i++; }
            i++;
            while (i < text.length()) {
                let ch = text[i];
                i++;
                if (ch == Byte(0) || ch == Byte(10) || ch == Byte(13)) {
                    return RcScan(message="NUL or newline in resource string source", line=line);
                }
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
                    else if (ch == '0') {
                        // reject octal/hex escapes in RC strings rather than misinterpreting code-page escapes
                        if (i < text.length() && text[i] >= '0' && text[i] <= '9') {
                            return RcScan(message="Numeric resource string escapes are unsupported except standalone \\0", line=line);
                        }
                        ch = Byte(0);
                    }
                    else if (ch != '\\' && ch != '"') {
                        return RcScan(message="Unsupported resource string escape, use / or doubled backslashes in paths", line=line);
                    }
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

            let word = text.slice(start, i);
            let kind = RcKind.Word;
            let upper = rc_upper(word);
            if (upper == "BEGIN") { kind = RcKind.Begin; }
            if (upper == "END") { kind = RcKind.Finish; }
            result.tokens.append(RcToken(kind, word, line));
            continue;
        }

        return RcScan(message="Unsupported resource syntax, preprocessing and expressions are not supported", line=line);
    }

    result.tokens.append(RcToken(line=line));

    return result;
}

func rc_number(token: RcToken, maximum: UInt32 = 65535U, allow_long: Bool = false) -> Optional(UInt32) {
    if (token.kind != RcKind.Word || token.text.length() == 0) { return null; }

    let end = token.text.length();
    if (allow_long && (token.text[end - 1] == 'L' || token.text[end - 1] == 'l')) { end--; }
    if (end == 0) { return null; }

    let base = 10;
    let start = 0;

    if (end > 1 && token.text[0] == '0') {
        base = 8;
        if (token.text[1] == 'x' || token.text[1] == 'X') {
            base = 16;
            start = 2;
        }
    }

    if (start == end) { return null; }

    let value = 0U;
    for (let i = start; i < end; i++) {
        let digit = Int(token.text[i]) - 48;
        if (token.text[i] >= 'a' && token.text[i] <= 'f') { digit = Int(token.text[i]) - 87; }
        if (token.text[i] >= 'A' && token.text[i] <= 'F') { digit = Int(token.text[i]) - 55; }
        if (digit < 0 || digit >= base || UInt32(digit) > maximum || value > (maximum - UInt32(digit)) / UInt32(base)) { return null; }

        value = value * UInt32(base) + UInt32(digit);
    }

    return value;
}
