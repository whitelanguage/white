// src/linker/elf/format.wl
import link_read_u32 from "../bytes.wl"


const ELF_MAGIC: UInt32 = 0x464C457FU;

const ET_REL: UInt32 = 1U;
const ET_EXEC: UInt32 = 2U;
const ET_DYN: UInt32 = 3U;

const PT_LOAD: UInt32 = 1U;
const PT_DYNAMIC: UInt32 = 2U;
const PT_INTERP: UInt32 = 3U;
const PT_PHDR: UInt32 = 6U;
const PT_GNU_EH_FRAME: UInt32 = 0x6474E550U;
const PT_GNU_STACK: UInt32 = 0x6474E551U;
const PT_GNU_RELRO: UInt32 = 0x6474E552U;

const SHT_NULL: UInt32 = 0U;
const SHT_PROGBITS: UInt32 = 1U;
const SHT_SYMTAB: UInt32 = 2U;
const SHT_STRTAB: UInt32 = 3U;
const SHT_RELA: UInt32 = 4U;
const SHT_HASH: UInt32 = 5U;
const SHT_DYNAMIC: UInt32 = 6U;
const SHT_NOBITS: UInt32 = 8U;
const SHT_REL: UInt32 = 9U;
const SHT_DYNSYM: UInt32 = 11U;
const SHT_INIT_ARRAY: UInt32 = 14U;
const SHT_FINI_ARRAY: UInt32 = 15U;
const SHT_PREINIT_ARRAY: UInt32 = 16U;
const SHT_GROUP: UInt32 = 17U;
const SHT_SYMTAB_SHNDX: UInt32 = 18U;
const SHT_GNU_VERNEED: UInt32 = 0x6FFFFFFEU;
const SHT_GNU_VERSYM: UInt32 = 0x6FFFFFFFU;
const SHT_X86_64_UNWIND: UInt32 = 0x70000001U;

const SHF_EXCLUDE: UInt64 = 0x80000000UL;

// Elf64_Dyn.d_tag is signed, its payload is unsigned.
const DT_NULL: Long = 0L;
const DT_NEEDED: Long = 1L;
const DT_HASH: Long = 4L;
const DT_STRTAB: Long = 5L;
const DT_SYMTAB: Long = 6L;
const DT_RELA: Long = 7L;
const DT_RELASZ: Long = 8L;
const DT_RELAENT: Long = 9L;
const DT_STRSZ: Long = 10L;
const DT_SYMENT: Long = 11L;
const DT_SONAME: Long = 14L;
const DT_DEBUG: Long = 21L;
const DT_BIND_NOW: Long = 24L;
const DT_INIT_ARRAY: Long = 25L;
const DT_FINI_ARRAY: Long = 26L;
const DT_INIT_ARRAYSZ: Long = 27L;
const DT_FINI_ARRAYSZ: Long = 28L;
const DT_FLAGS: Long = 30L;
const DT_PREINIT_ARRAY: Long = 32L;
const DT_PREINIT_ARRAYSZ: Long = 33L;
const DT_GNU_HASH: Long = 0x6FFFFEF5L;
const DT_VERSYM: Long = 0x6FFFFFF0L;
const DT_FLAGS_1: Long = 0x6FFFFFFBL;
const DT_VERDEF: Long = 0x6FFFFFFCL;
const DT_VERDEFNUM: Long = 0x6FFFFFFDL;
const DT_VERNEED: Long = 0x6FFFFFFEL;
const DT_VERNEEDNUM: Long = 0x6FFFFFFFL;

const DF_BIND_NOW: UInt64 = 8UL;
const DF_1_NOW: UInt64 = 1UL;
const DF_1_PIE: UInt64 = 0x08000000UL;

func elf_has_magic(bytes: Vector(Byte)) -> Bool {
    return bytes.length() >= 4 && link_read_u32(bytes, 0) == ELF_MAGIC;
}
