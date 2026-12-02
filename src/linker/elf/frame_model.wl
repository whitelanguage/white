// src/linker/elf/frame_model.wl

struct ElfFramePart(object: Int, section: Int, size: Int, tail: Int, offset: Int)
struct ElfFde(object: Int, section: Int, offset: Int, encoding: Int, width: Int, range: UInt64)
struct ElfFrames(parts: Vector(ElfFramePart) = [], fdes: Vector(ElfFde) = [], size: Int = 0, message: String = "")
struct ElfCie(encoding: Int = 0, augmented: Bool = false, message: String = "")
struct ElfFrameLeb(end: Int = -1, value: UInt64 = 0UL)
struct ElfFrameEntry(pc: UInt64, end: UInt64, address: UInt64)
struct ElfFrameHeader(bytes: Vector(Byte) = [], message: String = "")
