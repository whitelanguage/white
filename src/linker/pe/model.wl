// src/linker/pe/model.wl
import CoffPlacement, CoffLinkError from "../coff/link_model.wl"


const PE_DOS_HEADER_SIZE: Int = 64;
const PE_SIGNATURE_SIZE: Int = 4;
const PE_COFF_HEADER_SIZE: Int = 20;
const PE_OPTIONAL_HEADER_SIZE: Int = 240;
const PE_SECTION_HEADER_SIZE: Int = 40;
const PE_FILE_ALIGN: Int = 512;
const PE_SECTION_ALIGN: Int = 4096;

// image offsets are tracked as Int even though PE encodes RVAs as u32.
const PE_IMAGE_MAX: Long = 2147483647L;

struct PeImport(
    dll: String,
    name: String = "",
    symbol: String = "",
    ordinal: Optional(UInt32) = null,
    hint: UInt32 = 0U,
    is_data: Bool = false,
    is_const: Bool = false
)

struct PeExport(name: String = "", symbol: String = "", ordinal: Optional(UInt32) = null, data: Bool = false, forwarder: String = "")
struct PeExportBinding(name: String, symbol: String, ordinal: UInt32, hint: UInt32, is_data: Bool)

struct PeResource(kind: UInt32, id: UInt32 = 0U, name: String = "", language: UInt32 = 0U, bytes: Vector(Byte) = [], source: String = "")

struct PeOptions(
    entry: String = "mainCRTStartup",
    image_base: UInt64 = 5368709120UL,
    stack_reserve: UInt64 = 1048576UL,
    stack_commit: UInt64 = 4096UL,
    heap_reserve: UInt64 = 1048576UL,
    heap_commit: UInt64 = 4096UL,
    imports: Vector(PeImport) = [],
    exports: Vector(PeExport) = [],
    image_name: String = "white.exe",
    is_dll: Bool = false,
    libraries_ready: Bool = false,
    gc_sections: Bool = false,
    subsystem: UInt32 = 3U,
    resources: Vector(PeResource) = []
)

struct PeInput(object: Int, section: Int)

struct PeSection(
    name: Vector(Byte),
    flags: UInt32,
    alignment: Int = 1,
    size: UInt32 = 0U,
    initialized_size: UInt32 = 0U,
    rva: UInt32 = 0U,
    raw_offset: UInt32 = 0U,
    raw_size: UInt32 = 0U,
    parts: Vector(PeInput) = []
)

struct PeLayout(
    sections: Vector(PeSection) = [],
    placements: Vector(Vector(CoffPlacement)) = [],
    headers_size: UInt32 = 0U,
    image_size: UInt32 = 0U,
    file_size: UInt32 = 0U
)

struct PeLayoutResult(layout: Optional(PeLayout) = null, errors: Vector(CoffLinkError) = [])

struct PeImage(bytes: Vector(Byte), layout: PeLayout, entry_rva: UInt32, fixed_base: Bool, exports: Vector(PeExportBinding) = [])
struct PeImageResult(image: Optional(PeImage) = null, errors: Vector(CoffLinkError) = [])
