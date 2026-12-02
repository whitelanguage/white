// src/linker/limits.wl

// max backing buffer / file offset (indexed by 32-bit Int).
const LINK_BUFFER_MAX: Int = 2147483647;

// range of a signed 32-bit relocation field.
const LINK_SIGNED_I32_MIN: Long = -2147483648L;
const LINK_SIGNED_I32_MAX: Long = 2147483647L;
