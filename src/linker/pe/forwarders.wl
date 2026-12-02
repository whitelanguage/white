// src/linker/pe/forwarders.wl

func pe_forwarder_valid(target: String) -> Bool {
// validate a DLL.Export or DLL.#Ordinal export forwarder string
    let dot = -1;
    for (let i = 0; i < target.length(); i++) {
        let byte = target[i];
        if (byte < Byte(32) || byte > Byte(126) || byte == '/' || byte == '\\' || byte == ':') { return false; }
        if (byte == '.') { dot = i; }
    }

    if (dot <= 0 || dot > 255 || dot + 1 >= target.length()) { return false; }
    if (target[dot + 1] != '#') { return true; }

    let ordinal = 0U;
    if (dot + 2 == target.length()) { return false; }

    for (let digit = dot + 2; digit < target.length(); digit++) {
        let byte = UInt32(target[digit]);
        if (byte < 48U || byte > 57U || ordinal > (65535U - (byte - 48U)) / 10U) { return false; }

        ordinal = ordinal * 10U + byte - 48U;
    }

    return ordinal != 0U;
}
