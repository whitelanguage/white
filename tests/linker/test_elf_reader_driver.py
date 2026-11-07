"""Read independent ELF objects and damaged table records through White."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def object_bytes(machine=62, extra=()):
    sections = [(0, 0, b'', 0, 0, 0, 0),
                (1, 6, b'\0' * 8, 0, 0, 16, 0),
                (3, 0, b'\0target\0entry\0', 0, 0, 1, 0),
                (2, 0, b'\0' * 24 + struct.pack('<IBBHQQ', 1, 16, 0, 0, 0, 0) +
                 struct.pack('<IBBHQQ', 8, 18, 0, 1, 0, 8), 2, 1, 8, 24),
                (4, 0, struct.pack('<QQq', 0, (1 << 32) | (1 if machine == 62 else 257), -4), 3, 1, 8, 24)]
    names = [''] + ['.text', '.strtab', '.symtab', '.rela.text'] + [x[0] for x in extra] + ['.shstrtab']
    sections.extend(x[1:] for x in extra)
    strings = bytearray(b'\0')
    name_offsets = []
    for name in names:
        name_offsets.append(len(strings) if name else 0)
        if name:
            strings += name.encode('ascii') + b'\0'
    sections.append((3, 0, strings, 0, 0, 1, 0))
    data = bytearray(64)
    headers = []
    for i, (kind, flags, payload, link, info, align, stride) in enumerate(sections):
        data += b'\0' * (-len(data) % max(align, 1))
        start = len(data) if i else 0
        if kind != 8:
            data += payload
        headers.append((name_offsets[i], kind, flags, 0, start, len(payload), link, info, align, stride))
    data += b'\0' * (-len(data) % 8)
    shoff = len(data)
    for record in headers:
        data += struct.pack('<IIQQQQIIQQ', *record)
    struct.pack_into('<16sHHIQQQIHHHHHH', data, 0, b'\x7fELF\x02\x01\x01' + b'\0' * 9,
                     1, machine, 1, 0, 0, shoff, 0, 64, 0, 0, 64, len(headers), len(headers) - 1)
    return data


def check_reader(compiler, clang=None):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-reader-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)
        reader = root / 'reader.exe'
        child = subprocess.run([str(compiler), str(repo / 'tests/linker/test_elf_file.wl'),
                                '--backend=machine', '--linker=white', '-O0', '-o', str(reader)],
                               cwd=repo, env=env, capture_output=True, timeout=60)
        assert child.returncode == 0, child.stdout + child.stderr

        def read(data, accepted=True, needle=''):
            nonlocal checks
            path = root / 'fixture.o'
            path.write_bytes(data)
            child = subprocess.run([str(reader), str(path)], env=env, cwd=root,
                                   capture_output=True, timeout=15)
            output = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == accepted, output
            assert ('PASS:' if accepted else 'ELF-ERROR:') in output, output
            assert needle in output, output
            assert 'RuntimeError' not in output and 'InternalCompilerError' not in output, output
            checks += 1

        def changed(data, at, fmt, value):
            result = bytearray(data)
            struct.pack_into(fmt, result, at, value)
            return result

        for machine in (62, 183):
            base = object_bytes(machine)
            read(base, needle=f'ELF: {machine} 6 3 1')
            shoff = struct.unpack_from('<Q', base, 40)[0]
            symoff = struct.unpack_from('<Q', base, shoff + 3 * 64 + 24)[0]
            for at, fmt, value in [(4, '<B', 1), (5, '<B', 2), (6, '<B', 2), (16, '<H', 2),
                                   (18, '<H', 3), (20, '<I', 2), (24, '<Q', 1), (32, '<Q', 1),
                                   (40, '<Q', 2**64 - 1), (48, '<I', 1), (52, '<H', 63), (56, '<H', 1),
                                   (58, '<H', 63), (60, '<H', 65534), (62, '<H', 65534),
                                   (shoff + 64 + 48, '<Q', 3), (shoff + 64 + 16, '<Q', 1),
                                   (shoff + 64 + 24, '<Q', 2**64 - 1),
                                   (shoff + 3 * 64 + 40, '<I', 1), (shoff + 3 * 64 + 44, '<I', 0),
                                   (symoff + 48 + 6, '<H', 100), (symoff + 48 + 8, '<Q', 2**64 - 1)]:
                read(changed(base, at, fmt, value), False)

            # Special symbol sections and large NOBITS never index or allocate section data.
            read(changed(base, symoff + 48 + 6, '<H', 0xFFF1))
            common = changed(base, symoff + 48 + 6, '<H', 0xFFF2)
            read(changed(common, symoff + 48 + 8, '<Q', 16))
            read(changed(common, symoff + 48 + 8, '<Q', 3), False)
            bss = changed(base, shoff + 64 + 4, '<I', 8)
            bss = changed(bss, shoff + 64 + 32, '<Q', 2**40)
            read(changed(bss, shoff + 64 + 24, '<Q', 2**64 - 1))

            # A shared suffix is a valid name, an unterminated string table is not.
            read(changed(base, symoff + 24, '<I', 2))
            strings = struct.unpack_from('<Q', base, shoff + 2 * 64 + 24)[0]
            read(changed(base, strings, '<B', 65), False)
            read(changed(base, strings + 13, '<B', 65), False)

            # Extended table counts use section zero, and symbol indices use a parallel table.
            extended = changed(base, 60, '<H', 0)
            extended = changed(extended, shoff + 32, '<Q', 6)
            extended = changed(extended, 62, '<H', 0xFFFF)
            read(changed(extended, shoff + 40, '<I', 5))
            indices = object_bytes(machine, [('.symtab_shndx', 18, 0, struct.pack('<III', 0, 0, 1), 3, 0, 4, 4)])
            at = struct.unpack_from('<Q', indices, 40)[0]
            syms = struct.unpack_from('<Q', indices, at + 3 * 64 + 24)[0]
            read(changed(indices, syms + 48 + 6, '<H', 0xFFFF))
            read(indices, False, 'Unused ELF extended symbol index')

            # There can be more than one symbol table, r_info is local to sh_link.
            second_symbols = bytes(base[symoff:symoff + 72])
            multi = object_bytes(machine, [('.symtab.second', 2, 0, second_symbols, 2, 1, 8, 24),
                                           ('.rela.second', 4, 0, struct.pack('<QQq', 4, (2 << 32) | 2, -8), 5, 1, 8, 24)])
            read(multi, needle=f'ELF: {machine} 8 6 2')
            multi_headers = struct.unpack_from('<Q', multi, 40)[0]
            read(changed(multi, multi_headers + 5 * 64 + 24, '<Q', symoff), False, 'ranges overlap')
            read(changed(base, shoff + 64 + 24, '<Q', 1), False, 'overlaps a header')
            read(changed(base, shoff + 64 + 24, '<Q', shoff), False, 'overlaps a header')
            read(changed(base, shoff + 64 + 8, '<Q', 2048), False, 'Compressed ELF')
            read(changed(base, shoff + 4 * 64 + 4, '<I', 9), False, 'ELF REL')
            empty_strings = changed(base, shoff + 2 * 64 + 32, '<Q', 0)
            empty_strings = changed(empty_strings, shoff + 3 * 64 + 32, '<Q', 24)
            read(changed(empty_strings, shoff + 4 * 64 + 32, '<Q', 0))

            # Section headers need not follow file-data order.
            reverse = object_bytes(machine, [('.extra', 1, 0, b'\0' * 8, 0, 0, 8, 0)])
            rh = struct.unpack_from('<Q', reverse, 40)[0]
            first_data = struct.unpack_from('<Q', reverse, rh + 64 + 24)[0]
            extra_data = struct.unpack_from('<Q', reverse, rh + 5 * 64 + 24)[0]
            reverse = changed(reverse, rh + 64 + 24, '<Q', extra_data)
            read(changed(reverse, rh + 5 * 64 + 24, '<Q', first_data))

            group = object_bytes(machine, [('.group', 17, 0, struct.pack('<II', 1, 6), 3, 2, 4, 4),
                                           ('.text.group', 1, 514, b'\0' * 8, 0, 0, 8, 0)])
            gh = struct.unpack_from('<Q', group, 40)[0]
            gd = struct.unpack_from('<Q', group, gh + 5 * 64 + 24)[0]
            read(group)
            read(changed(group, gh + 5 * 64 + 8, '<Q', 2), False, 'group has nonzero section flags')
            read(changed(group, gd + 4, '<I', 0), False, 'group member')
            read(changed(group, gd + 4, '<I', 1), False, 'group member')
            read(changed(group, gd, '<I', 2), False, 'group flags')
            read(changed(group, gh + 5 * 64 + 44, '<I', 3), False, 'signature')
            read(changed(group, gh + 6 * 64 + 8, '<Q', 2), False, 'group ownership')
            read(changed(group, gh + 5 * 64 + 4, '<I', 1), False, 'has no group')
            duplicate = object_bytes(machine, [('.group', 17, 0, struct.pack('<III', 1, 6, 6), 3, 2, 4, 4),
                                               ('.text.group', 1, 514, b'\0' * 8, 0, 0, 8, 0)])
            read(duplicate, False, 'group ownership')

        # Exercise an actual section index above the 16-bit reserved range.
        large = object_bytes(extra=[('.symtab_shndx', 18, 0, struct.pack('<III', 0, 0, 65536), 3, 0, 4, 4)])
        lh = struct.unpack_from('<Q', large, 40)[0]
        ls = struct.unpack_from('<Q', large, lh + 3 * 64 + 24)[0]
        large += b'\0' * ((65537 - 7) * 64)
        struct.pack_into('<H', large, 60, 0)
        struct.pack_into('<Q', large, lh + 32, 65537)
        struct.pack_into('<H', large, ls + 48 + 6, 0xFFFF)
        struct.pack_into('<IIQQQQIIQQ', large, lh + 65536 * 64, 0, 8, 0, 0, 0, 8, 0, 0, 8, 0)
        read(large, needle='ELF: 62 65537 3 1')

        if clang:
            source = root / 'source.c'
            source.write_text('extern long external(long);\nstatic long state;\n'
                              'long *pointer = &state;\nlong value(long x) { state = x; return external(state); }\n', encoding='ascii')
            for target in ('x86_64-unknown-linux-gnu', 'aarch64-unknown-linux-gnu'):
                output = root / (target + '.o')
                child = subprocess.run([str(clang), '--target=' + target, '-c', str(source), '-o', str(output)],
                                       capture_output=True, timeout=30)
                assert child.returncode == 0, child.stdout + child.stderr
                read(output.read_bytes())
            assembly = root / 'group.s'
            assembly.write_text('.section .text.answer,"axG",@progbits,answer,comdat\n'
                                '.globl answer\nanswer:\n mov $42,%eax\n ret\n', encoding='ascii')
            output = root / 'group.o'
            child = subprocess.run([str(clang), '--target=x86_64-unknown-linux-gnu', '-c', str(assembly), '-o', str(output)],
                                   capture_output=True, timeout=30)
            assert child.returncode == 0, child.stdout + child.stderr
            read(output.read_bytes())
        print(f'PASS: ELF64 reader driver ({checks} checks)')


if __name__ == '__main__':
    check_reader(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else None)
