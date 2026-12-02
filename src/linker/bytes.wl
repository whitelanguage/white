// src/linker/bytes.wl

func link_read_u16(bytes: Vector(Byte), at: Int) -> UInt32 {
// callers must bounds-check the enclosing record first.
    return UInt32(bytes[at]) | (UInt32(bytes[at + 1]) << 8U);
}

func link_read_u32(bytes: Vector(Byte), at: Int) -> UInt32 {
    return link_read_u16(bytes, at) | (link_read_u16(bytes, at + 2) << 16U);
}

func link_read_u64(bytes: Vector(Byte), at: Int) -> UInt64 {
    return UInt64(link_read_u32(bytes, at)) | (UInt64(link_read_u32(bytes, at + 4)) << 32UL);
}

func link_put_word(bytes: Vector(Byte), at: Int, width: Int, value: UInt64) -> Void {
    for (let b = 0; b < width; b++) {
        bytes[at + b] = Byte((value >> UInt64(b * 8)) & 255UL);
    }
}

func pad_zeros(ref bytes: Vector(Byte), size: Int) -> Void {
    while (bytes.length() < size) {
        bytes.append(Byte(0));
    }
}

func zero_bytes(count: Int) -> Vector(Byte) {
    let bytes: Vector(Byte) = [];
    pad_zeros(ref bytes, count);

    return bytes;
}

func utf8_bom(first: Byte, second: Byte, third: Byte) -> Bool {
    return first == Byte(0xef) && second == Byte(0xbb) && third == Byte(0xbf);
}
