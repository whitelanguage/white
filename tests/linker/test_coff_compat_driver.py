"""Compare practical AMD64 COFF inputs with LLD and the Windows loader/unwinder."""
import ctypes
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from test_comdat_driver import object_bytes, text
from test_weak_driver import alias, definition


def sections(data):
    count, = struct.unpack_from('<H', data, 2)
    return [(data[20 + i * 40:28 + i * 40].rstrip(b'\0'),
             *struct.unpack_from('<III', data, 36 + i * 40),
             struct.unpack_from('<H', data, 52 + i * 40)[0]) for i in range(count)]


def machine_frame(library, name, error, stack, pc_offset):
    address = ctypes.cast(getattr(library, name), ctypes.c_void_p).value
    pc = address + pc_offset
    ntdll = ctypes.WinDLL('ntdll')
    lookup = ntdll.RtlLookupFunctionEntry
    lookup.argtypes = [ctypes.c_uint64, ctypes.POINTER(ctypes.c_uint64), ctypes.c_void_p]
    lookup.restype = ctypes.c_void_p
    base = ctypes.c_uint64()
    record = lookup(pc, ctypes.byref(base), None)
    assert record and base.value == library._handle

    memory = ctypes.create_string_buffer(1248)
    context = (ctypes.addressof(memory) + 15) & ~15
    storage = ctypes.create_string_buffer(512)
    rsp = (ctypes.addressof(storage) + 31) & ~15
    old_rsp = rsp + 384
    allocation = (8 if pc_offset == 1 else 40) if stack else 0
    saved_rbx = 0x8877665544332211
    if stack:
        ctypes.c_uint64.from_address(rsp + allocation - 8).value = saved_rbx
    frame = rsp + allocation + (8 if error else 0)
    rip = 0x1122334455667788
    for offset, value in ((0, rip), (8, 0x33), (16, 0x202), (24, old_rsp), (32, 0x2B)):
        ctypes.c_uint64.from_address(frame + offset).value = value
    ctypes.c_uint32.from_address(context + 48).value = 0x10000B
    ctypes.c_uint64.from_address(context + 152).value = rsp
    ctypes.c_uint64.from_address(context + 248).value = pc
    handler_data, establisher = ctypes.c_void_p(), ctypes.c_uint64()
    unwind = ntdll.RtlVirtualUnwind
    unwind.argtypes = [ctypes.c_uint32, ctypes.c_uint64, ctypes.c_uint64, ctypes.c_void_p,
                       ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p),
                       ctypes.POINTER(ctypes.c_uint64), ctypes.c_void_p]
    unwind.restype = ctypes.c_void_p
    handler = unwind(0, base.value, pc, record, context,
                     ctypes.byref(handler_data), ctypes.byref(establisher), None)
    assert not handler
    assert ctypes.c_uint64.from_address(context + 152).value == old_rsp
    assert ctypes.c_uint64.from_address(context + 248).value == rip
    if stack:
        assert ctypes.c_uint64.from_address(context + 144).value == saved_rbx
    info_rva = ctypes.c_uint32.from_address(record + 8).value
    info = base.value + info_rva
    slots = ctypes.c_ubyte.from_address(info + 2).value
    return ctypes.string_at(info, 4 + ((slots + 1) & ~1) * 2)


def relocated_fields(library, path):
    target = ctypes.cast(library.Target, ctypes.c_void_p).value
    fields = ctypes.cast(library.Fields, ctypes.c_void_p).value
    base = library._handle
    image = path.read_bytes()
    pe, = struct.unpack_from('<I', image, 60)
    count, = struct.unpack_from('<H', image, pe + 6)
    header_size, = struct.unpack_from('<H', image, pe + 20)
    table = pe + 24 + header_size
    matches = []
    for i in range(count):
        at = table + i * 40
        size, rva = struct.unpack_from('<II', image, at + 8)
        if base + rva <= target < base + rva + size:
            matches.append((i + 1, target - base - rva))
    assert len(matches) == 1
    index, offset = matches[0]
    assert ctypes.c_uint64.from_address(fields).value == target + 1
    assert ctypes.c_uint32.from_address(fields + 8).value == 43
    assert ctypes.c_uint32.from_address(fields + 12).value + base == target + 2
    assert ctypes.c_uint16.from_address(fields + 16).value == index
    assert ctypes.c_uint32.from_address(fields + 18).value == offset + 3
    library.Address.restype = ctypes.c_void_p
    assert library.Address() == target
    for name, field, tail in (('Rel8', 2, 1), ('Rel16', 3, 2), ('Rel32', 2, 4)):
        code = ctypes.cast(getattr(library, name), ctypes.c_void_p).value
        displacement = ctypes.c_int32.from_address(code + field).value
        assert code + field + 4 + tail + displacement == target


def check_compat(compiler, clang, lld, readobj):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-coff-compat-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)
        source = root / 'empty.wl'
        source.write_text('func helper() -> Int { return 0; }\n', encoding='ascii')

        def run(args, success=True):
            nonlocal checks
            startup = subprocess.STARTUPINFO()
            startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
            startup.wShowWindow = 0
            result = subprocess.run(list(map(str, args)), cwd=repo, env=env, startupinfo=startup,
                                    capture_output=True, timeout=90)
            output = (result.stdout + result.stderr).decode('utf-8', errors='replace')
            assert (result.returncode == 0) == success, (args, result.returncode, output)
            assert 'InternalCompilerError' not in output, output
            checks += 1
            return output

        def assemble(name, content):
            assembly = root / (name + '.s')
            assembly.write_text(content, encoding='ascii')
            obj = root / (name + '.obj')
            run([clang, '--target=x86_64-pc-windows-msvc', '-c', assembly, '-o', obj])
            return obj

        def link(inputs, tool='white', success=True, needle='', opt='-O0'):
            output = root / f'{tool}-{checks}.dll'
            if tool == 'white':
                if not success:
                    output.write_bytes(b'old image')
                    output.with_suffix('.lib').write_bytes(b'old library')
                args = [compiler, source, '--backend=machine', '--linker=white', '--shared',
                        opt, '-o', output, *inputs]
            else:
                args = [lld, '/dll', '/noentry', '/nodefaultlib', '/opt:noref', '/opt:noicf',
                        '/out:' + str(output), *inputs]
            message = run(args, success)
            assert needle in message, (inputs, needle, message)
            if tool == 'white' and not success:
                assert output.read_bytes() == b'old image'
                assert output.with_suffix('.lib').read_bytes() == b'old library'
            return output

        def load(path, inspect):
            nonlocal checks
            library = ctypes.WinDLL(str(path))
            try:
                result = inspect(library)
                checks += 1
                return result
            finally:
                free = ctypes.windll.kernel32.FreeLibrary
                free.argtypes = [ctypes.c_void_p]
                assert free(library._handle)

        obj = root / 'native.obj'
        run([clang, '--target=x86_64-pc-windows-msvc', '-c',
             repo / 'tests/fixtures/linker/coff_compat.s', '-o', obj])
        absolute = assemble('absolute', '.globl AbsoluteTarget\n.set AbsoluteTarget, 42\n')
        description = run([readobj, '--relocations', '--unwind', obj])
        for name in ('ADDR64', 'ADDR32 ', 'ADDR32NB', 'SECTION', 'SECREL', 'REL32'):
            assert 'IMAGE_REL_AMD64_' + name in description
        assert description.count('PUSH_MACHFRAME errcode=no') == 2
        assert description.count('PUSH_MACHFRAME errcode=yes') == 2

        def inspect(library, path):
            relocated_fields(library, path)
            records = []
            for name, error, stack in (('FramePlain', False, False), ('FrameError', True, False),
                                       ('FrameStack', False, True), ('FrameStackError', True, True)):
                for pc in ((1, 5, 6) if stack else (1,)):
                    records.append(machine_frame(library, name, error, stack, pc))
            return records

        reference = link([obj, absolute], 'lld')
        expected = load(reference, lambda lib: inspect(lib, reference))
        for opt in ('-O0', '-O2', '-Oz'):
            output = link([obj, absolute], opt=opt)
            assert load(output, lambda lib: inspect(lib, output)) == expected

        # Clang uses REL32 with a negative addend for trailing immediates. Exercise
        # the alternative REL32_n representation using LLD as an independent oracle.
        original = obj.read_bytes()
        code = next(row for row in sections(original) if row[0] == b'.text')
        first_reloc = code[3]
        position, _, kind = struct.unpack_from('<IIH', original, first_reloc)
        assert kind == 4 and code[4] == 4
        for i, addend in enumerate((0, -1, -2, -4)):
            field, _, kind = struct.unpack_from('<IIH', original, first_reloc + i * 10)
            assert kind == 4 and struct.unpack_from('<i', original, code[2] + field)[0] == addend
        for n in range(1, 6):
            changed = bytearray(original)
            struct.pack_into('<H', changed, first_reloc + 8, 4 + n)
            addend, = struct.unpack_from('<i', changed, code[2] + position)
            struct.pack_into('<i', changed, code[2] + position, addend + n)
            variant = root / f'rel32-{n}.obj'
            variant.write_bytes(changed)
            for tool in ('white', 'lld'):
                output = link([variant, absolute], tool)
                assert load(output, lambda lib: inspect(lib, output)) == expected

        for kind in (12, 13):
            changed = bytearray(original)
            struct.pack_into('<H', changed, first_reloc + 8, kind)
            unsupported = root / f'unsupported-reloc-{kind}.obj'
            unsupported.write_bytes(changed)
            for tool in ('white', 'lld'):
                link([unsupported, absolute], tool, False, 'Unsupported AMD64 relocation' if tool == 'white' else '')

        # Damage Clang's actual record, the output pair must survive every rejection.
        xdata = next(row for row in sections(original) if row[0] == b'.xdata')
        for name, byte, value, needle in (('opinfo', 5, 0x2A, 'machine-frame'),
                                          ('offset', 4, 1, 'descending'),
                                          ('chain', 0, 33, 'only save'),
                                          ('version', 0, 2, 'version'),
                                          ('version3', 0, 3, 'version'),
                                          ('opcode', 5, 6, 'Unsupported')):
            changed = bytearray(original)
            changed[xdata[2] + byte] = value
            if name == 'opcode':
                changed[xdata[2] + 1] = changed[xdata[2] + 4] = 1
            damaged = root / (name + '.obj')
            damaged.write_bytes(changed)
            link([damaged, absolute], success=False, needle=needle)

        # These are producer-supported selection directives, not patched mode numbers.
        def comdat(name, mode, value=42, padding=''):
            return assemble(name, f'.section .text$answer,"xr",{mode},answer\n.globl answer\n'
                            f'answer:\n movl ${value}, %eax\n{padding} retq\n'
                            '.section .drectve,"yn"\n.ascii " /export:answer"\n')

        def answer(library):
            library.answer.restype = ctypes.c_int
            return library.answer()

        for mode in ('one_only', 'discard', 'same_size', 'same_contents', 'largest'):
            left = comdat(mode + '-left', mode)
            right = comdat(mode + '-right', mode, 13 if mode != 'same_contents' else 42,
                           ' nop\n' if mode == 'largest' else '')
            for order in ((left, right), (right, left)):
                for tool in ('white', 'lld'):
                    output = link(order, tool, success=mode != 'one_only',
                                  needle='Conflicting COMDAT' if tool == 'white' and mode == 'one_only' else '')
                    if mode != 'one_only':
                        expected_value = 13 if mode == 'largest' or (order[0] == right and mode != 'same_contents') else 42
                        assert load(output, answer) == expected_value
            if mode in ('same_size', 'same_contents'):
                mismatch = comdat(mode + '-mismatch', mode, 13, ' nop\n' if mode == 'same_size' else '')
                for tool in ('white', 'lld'):
                    link([left, mismatch], tool, False, 'Conflicting COMDAT' if tool == 'white' else '')

        newest = root / 'newest.obj'
        newest.write_bytes(object_bytes([text(mode=7)]))
        for tool in ('white', 'lld'):
            link([newest], tool, False, 'COMDAT selection' if tool == 'white' else '')

        discard = comdat('mixed-discard', 'discard')
        sized = comdat('mixed-sized', 'same_size')
        for order in ((discard, sized), (sized, discard)):
            link(order, success=False, needle='Conflicting COMDAT')

        # A strong definition bypasses both fallbacks. Without it White rejects
        # conflicting aliases regardless of input order, rather than choosing one.
        first, second, fallback, other, strong = [root / (n + '.obj') for n in
                                                ('first', 'second', 'fallback', 'other', 'strong')]
        first.write_bytes(alias())
        second.write_bytes(alias(fallback='other'))
        fallback.write_bytes(definition('fallback', 42))
        other.write_bytes(definition('other', 13))
        strong.write_bytes(definition('answer', 42))
        exported = assemble('export', '.section .drectve,"yn"\n.ascii " /export:answer"\n')
        native_weak = assemble('weak', '.text\n.weak answer\n.set answer, fallback\n'
                               '.globl fallback\nfallback:\n movl $42, %eax\n retq\n')
        for tool in ('white', 'lld'):
            assert load(link([native_weak, exported], tool), answer) == 42

        for pair in ((first, second), (second, first)):
            for tool in ('white', 'lld'):
                link([*pair, fallback, other, exported], tool, False,
                     'Conflicting weak external fallbacks' if tool == 'white' else '')
            for order in ([*pair, fallback, other, strong, exported], [strong, *pair, fallback, other, exported]):
                assert load(link(order), answer) == 42
            # LLD diagnoses conflicting weak definitions as it reads them. A later
            # strong definition cannot undo that error, White registers strongs first.
            link([*pair, fallback, other, strong, exported], 'lld', False, 'duplicate symbol')
            assert load(link([strong, *pair, fallback, other, exported], 'lld'), answer) == 42

        second.write_bytes(alias(search=2))
        for pair in ((first, second), (second, first)):
            link([*pair, fallback, exported], success=False, needle='Conflicting weak external library search modes')
            for tool in ('white', 'lld'):
                assert load(link([strong, *pair, fallback, exported], tool), answer) == 42

    print(f'PASS: AMD64 producer/LLD/Windows compatibility ({checks} checks)')


if __name__ == '__main__':
    check_compat(*(Path(arg).resolve() for arg in sys.argv[1:5]))
