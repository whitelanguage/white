"""Check handler and chained records with the Windows unwinder."""
import ctypes
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from test_comdat_driver import object_bytes
from test_directives_driver import directive


def fixture(flags=0, chain=True, levels=1, save_float=False):
    body = b'\x48\x83\xec\x28\xb8\x2a\0\0\0\xeb\x15'
    body += b'\x90' * (32 - len(body))
    saved = b'\xf3\x0f\x7f\x74\x24\x10' if save_float else b'\x48\x89\x5c\x24\x08'
    body += saved + b'\x90' * 4
    body += b'\xb8\x2a\0\0\0\x48\x83\xc4\x28\xc3'
    end = len(body)
    body += b'\x90' * (80 - len(body)) + b'\xb8\x01\0\0\0\xc3'
    primary = bytearray([1 | flags << 3, 4, 1, 0, 4, 0x42, 0, 0])
    refs = []
    if flags:
        refs.append((8, 3, 'Handler'))
        primary += struct.pack('<II', 0, 0xCAFEBABE)
    secondary = len(primary)
    if chain:
        opcode = 0x68 if save_float else 0x34
        primary += bytes([33, len(saved), 2, 0, len(saved), opcode, 1, 0]) + struct.pack('<III', 0, 32, 0)
        refs += [(secondary + 8, 3, 'Answer'), (secondary + 12, 3, 'Answer'),
                 (secondary + 16, 3, 'Info')]
        if levels == 2:
            middle = len(primary)
            struct.pack_into('<III', primary, secondary + 8, 32, end, middle)
            primary += bytes([33, 0, 0, 0]) + struct.pack('<III', 0, 32, 0)
            refs += [(middle + 4, 3, 'Answer'), (middle + 8, 3, 'Answer'), (middle + 12, 3, 'Info')]
        table = struct.pack('<IIIIII', 0, 32, 0, 32, end, secondary)
        table_refs = [(0, 3, 'Answer'), (4, 3, 'Answer'), (8, 3, 'Info'),
                      (12, 3, 'Answer'), (16, 3, 'Answer'), (20, 3, 'Info')]
    else:
        table = struct.pack('<III', 0, end, 0)
        table_refs = [(0, 3, 'Answer'), (4, 3, 'Answer'), (8, 3, 'Info')]
    return [dict(name='.text', data=body, key='Answer', symbols=[dict(name='Handler', value=80)]),
            dict(name='.xdata', data=primary, key='Info', flags=0x40300040, relocs=refs),
            dict(name='.pdata', data=table, flags=0x40300040, relocs=table_refs),
            directive('/export:Answer /export:Handler')]


def unwind(library, chained, flags, save_float=False):
    address = ctypes.cast(library.Answer, ctypes.c_void_p).value
    pc = address + (38 if chained else 6)
    ntdll = ctypes.WinDLL('ntdll')
    lookup = ntdll.RtlLookupFunctionEntry
    lookup.argtypes = [ctypes.c_uint64, ctypes.POINTER(ctypes.c_uint64), ctypes.c_void_p]
    lookup.restype = ctypes.c_void_p
    image = ctypes.c_uint64()
    record = lookup(pc, ctypes.byref(image), None)
    assert record and image.value == library._handle
    virtual = ntdll.RtlVirtualUnwind
    virtual.argtypes = [ctypes.c_uint32, ctypes.c_uint64, ctypes.c_uint64, ctypes.c_void_p,
                       ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p),
                       ctypes.POINTER(ctypes.c_uint64), ctypes.c_void_p]
    virtual.restype = ctypes.c_void_p
    # CONTEXT starts at a 16-byte boundary, integer offsets are the Win64 ABI offsets.
    memory = ctypes.create_string_buffer(1232 + 16)
    context = (ctypes.addressof(memory) + 15) & ~15
    stack = ctypes.create_string_buffer(256)
    rsp = (ctypes.addressof(stack) + 31) & ~15
    sentinel, saved_rbx = 0x1122334455667788, 0x8899AABBCCDDEEFF
    ctypes.c_uint64.from_address(rsp + 40).value = sentinel
    ctypes.c_uint64.from_address(rsp + 8).value = saved_rbx
    ctypes.c_uint64.from_address(rsp + 16).value = saved_rbx
    ctypes.c_uint64.from_address(rsp + 24).value = sentinel
    ctypes.c_uint32.from_address(context + 48).value = 0x10000B
    ctypes.c_uint64.from_address(context + 152).value = rsp
    ctypes.c_uint64.from_address(context + 248).value = pc
    handler_data, frame = ctypes.c_void_p(), ctypes.c_uint64()
    mode = 1 if flags & 1 else (2 if flags & 2 else 0)
    handler = virtual(mode, image.value, pc, record, context,
                      ctypes.byref(handler_data), ctypes.byref(frame), None)
    assert ctypes.c_uint64.from_address(context + 152).value == rsp + 48
    assert ctypes.c_uint64.from_address(context + 248).value == sentinel
    assert frame.value == rsp
    if chained:
        if save_float:
            assert ctypes.c_uint64.from_address(context + 512).value == saved_rbx
            assert ctypes.c_uint64.from_address(context + 520).value == sentinel
        else:
            assert ctypes.c_uint64.from_address(context + 144).value == saved_rbx
    if flags:
        assert handler == ctypes.cast(library.Handler, ctypes.c_void_p).value
        assert ctypes.c_uint32.from_address(handler_data.value).value == 0xCAFEBABE
    else:
        assert not handler


def check_unwind(compiler, clang=None):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-unwind-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)
        source = root / 'empty.wl'
        source.write_text('func helper() -> Int { return 0; }\n', encoding='ascii')

        def build(sections, success=True, needle='', opt='-O0', native=None):
            nonlocal checks
            obj = root / f'input-{checks}.obj'
            if native is None:
                obj.write_bytes(object_bytes(sections))
            else:
                obj = native
            output = root / f'output-{checks}.dll'
            if not success:
                output.write_bytes(b'old image')
                output.with_suffix('.lib').write_bytes(b'old library')
            result = subprocess.run([str(compiler), str(source), '--backend=machine', '--linker=white',
                                     '--shared', opt, '-o', str(output), str(obj)],
                                    cwd=repo, env=env, capture_output=True, timeout=60)
            message = (result.stdout + result.stderr).decode('utf-8', errors='replace')
            assert (result.returncode == 0) == success, message
            assert needle in message and 'InternalCompilerError' not in message, message
            if not success:
                assert output.read_bytes() == b'old image'
                assert output.with_suffix('.lib').read_bytes() == b'old library'
            checks += 1
            return output

        for opt in ('-O0', '-Os', '-Oz'):
            for chain in (False, True):
                for flags in range(4):
                    dll = build(fixture(flags, chain), opt=opt)
                    library = ctypes.WinDLL(str(dll))
                    try:
                        library.Answer.restype = ctypes.c_int
                        assert library.Answer() == 42
                        unwind(library, chain, flags)
                        checks += 1
                    finally:
                        free = ctypes.windll.kernel32.FreeLibrary
                        free.argtypes = [ctypes.c_void_p]
                        assert free(library._handle)

        for variant, needle in [('cycle', 'cycle'), ('unaligned', 'alignment'), ('frame', 'frame'),
                                ('range', 'range'), ('flags', 'handlers'), ('stack', 'save registers'),
                                ('handler', 'handler RVA'), ('handler-data', 'handler RVA'),
                                ('truncated', 'Truncated')]:
            sections = fixture(1 if variant.startswith('handler') else 0)
            raw = bytearray(sections[1]['data'])
            secondary = 16 if variant.startswith('handler') else 8
            if variant == 'cycle':
                struct.pack_into('<I', raw, secondary + 16, secondary)
            elif variant == 'unaligned':
                struct.pack_into('<I', raw, secondary + 16, 1)
            elif variant == 'frame':
                raw[secondary + 3] = 5
            elif variant == 'range':
                struct.pack_into('<I', raw, secondary + 12, 0)
            elif variant == 'flags':
                raw[secondary] = 41
            elif variant == 'stack':
                raw[secondary + 5] = 0x42
            elif variant in ('handler', 'handler-data'):
                sections[1]['relocs'] = [r for r in sections[1]['relocs'] if r[0] != 8]
                if variant == 'handler-data':
                    sections[1]['relocs'].append((8, 3, 'Info'))
                struct.pack_into('<I', raw, 8, 0)
            elif variant == 'truncated':
                raw = raw[:secondary + 16]
                sections[1]['relocs'] = [r for r in sections[1]['relocs'] if r[0] < len(raw)]
            sections[1]['data'] = raw
            build(sections, False, needle)

        for flags in range(4):
            dll = build(fixture(flags, levels=2))
            library = ctypes.WinDLL(str(dll))
            try:
                unwind(library, True, flags)
                checks += 1
            finally:
                assert ctypes.windll.kernel32.FreeLibrary(library._handle)

        for flags in range(4):
            dll = build(fixture(flags, save_float=True))
            library = ctypes.WinDLL(str(dll))
            try:
                library.Answer.restype = ctypes.c_int
                assert library.Answer() == 42
                unwind(library, True, flags, save_float=True)
                checks += 1
            finally:
                assert ctypes.windll.kernel32.FreeLibrary(library._handle)

        if clang:
            assembly = root / 'independent.s'
            assembly.write_text('''
.text
.globl Answer
.seh_proc Answer
Answer:
  subq $40, %rsp
  .seh_stackalloc 40
  .seh_handler Handler, @except, @unwind
  .seh_endprologue
  movl $42, %eax
  addq $40, %rsp
  retq
  .seh_handlerdata
  .long 0xcafebabe
.text
.seh_endproc
.globl Handler
Handler:
  movl $1, %eax
  retq
.section .drectve,"yn"
.ascii " /export:Answer /export:Handler"
''', encoding='ascii')
            obj = root / 'independent.obj'
            result = subprocess.run([str(clang), '--target=x86_64-pc-windows-msvc', '-c',
                                     str(assembly), '-o', str(obj)], capture_output=True, timeout=30)
            assert result.returncode == 0, result.stdout + result.stderr
            dll = build([], native=obj)
            library = ctypes.WinDLL(str(dll))
            try:
                unwind(library, False, 3)
                checks += 1
            finally:
                assert ctypes.windll.kernel32.FreeLibrary(library._handle)
        print(f'PASS: Handler and chained unwind driver ({checks} checks)')


if __name__ == '__main__':
    check_unwind(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else None)
