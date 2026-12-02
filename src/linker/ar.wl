// src/linker/ar.wl
import LINK_BUFFER_MAX from "limits.wl"


enum ArFrameError { None, Header, Terminator, Size, Name }

struct ArFrame(
    status: ArFrameError = ArFrameError.None,
    name_size: Int = 0,
    data: Int = 0,
    size: Int = 0
)

func __ar_magic(bytes: Vector(Byte), signature: String) -> Bool {
    if (bytes.length() < signature.length()) { return false; }

    for (let i = 0; i < signature.length(); i++) {
        if (bytes[i] != signature[i]) { return false; }
    }

    return true;
}

func ar_is_regular(bytes: Vector(Byte)) -> Bool {
    return __ar_magic(bytes, "!<arch>\n");
}

func ar_is_thin(bytes: Vector(Byte)) -> Bool {
    return __ar_magic(bytes, "!<thin>\n");
}

func ar_decimal(bytes: Vector(Byte), at: Int, size: Int) -> Int {
// archive size/offset fields are right-padded ASCII decimals.
    let value = 0;
    let digits = 0;
    let padding = false;

    for (let i = 0; i < size; i++) {
        let byte = bytes[at + i];
        if (byte == ' ') {
            padding = true;
        } else {
            if (padding || byte < '0' || byte > '9') { return -1; }
            let digit = Int(byte) - Int('0');
            if (value > (LINK_BUFFER_MAX - digit) / 10) { return -1; }
            value = value * 10 + digit;
            digits++;
        }
    }

    if (digits == 0) { return -1; }

    return value;
}

func ar_read_frame(bytes: Vector(Byte), at: Int) -> ArFrame {
    if (at < 0 || at > bytes.length() - 60) { return ArFrame(status=ArFrameError.Header); }
    if (bytes[at + 58] != '`' || bytes[at + 59] != '\n') {
        return ArFrame(status=ArFrameError.Terminator);
    }

    let size = ar_decimal(bytes, at + 48, 10);
    let data = at + 60;
    if (size < 0 || size > bytes.length() - data) { return ArFrame(status=ArFrameError.Size); }

    let name_size = 16;
    while (name_size > 0 && bytes[at + name_size - 1] == ' ') {
        name_size--;
    }

    if (name_size == 0) { return ArFrame(status=ArFrameError.Name); }

    return ArFrame(name_size=name_size, data=data, size=size);
}

func ar_next_frame(bytes: Vector(Byte), frame: ArFrame) -> Int {
// check odd-byte '\n' padding after the dialect validates the header.
    let end = frame.data + frame.size;
    if ((frame.size & 1) == 0) { return end; }
    if (end == bytes.length() || bytes[end] != '\n') { return -1; }

    return end + 1;
}
