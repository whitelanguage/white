"""Compare the RC subset with llvm-rc/LLD and exercise the Windows resource APIs."""
import ctypes
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import zlib


MANIFEST = b'''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
<assemblyIdentity version="1.2.3.4" processorArchitecture="amd64" name="White.Resource.Test" type="win32"/>
<trustInfo xmlns="urn:schemas-microsoft-com:asm.v3"><security><requestedPrivileges>
<requestedExecutionLevel level="asInvoker" uiAccess="false"/>
</requestedPrivileges></security></trustInfo></assembly>'''


def png(width):
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    header = struct.pack('>IIBBBBB', width, width, 8, 6, 0, 0, 0)
    pixels = (b'\0' + bytes([10, 100, 220, 255]) * width) * width
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) + chunk(b'IDAT', zlib.compress(pixels)) + chunk(b'IEND', b'')


def ico():
    images = []
    for width in (16, 32):
        pixels = bytes([20, 120, 240, 255]) * width * width
        mask = b'\0' * (((width + 31) // 32) * 4 * width)
        header = struct.pack('<IiiHHIIiiII', 40, width, width * 2, 1, 32, 0, len(pixels), 0, 0, 0, 0)
        images.append((width, header + pixels + mask))
    images.append((256, png(256)))
    offset = 6 + len(images) * 16
    directory = struct.pack('<HHH', 0, 1, len(images))
    for width, data in images:
        directory += struct.pack('<BBBBHHII', width & 255, width & 255, 0, 0, 1, 32, len(data), offset)
        offset += len(data)
    return directory + b''.join(data for _, data in images)


def resources(path):
    image = path.read_bytes()
    pe, = struct.unpack_from('<I', image, 60)
    count, = struct.unpack_from('<H', image, pe + 6)
    optional, = struct.unpack_from('<H', image, pe + 20)
    rva, size = struct.unpack_from('<II', image, pe + 24 + 112 + 16)
    if not rva:
        assert not size
        return {}
    table = pe + 24 + optional
    storage = None
    for i in range(count):
        at = table + i * 40
        virtual_size, address, raw_size, raw = struct.unpack_from('<IIII', image, at + 8)
        if address <= rva < address + virtual_size:
            assert image[at:at + 8].rstrip(b'\0') == b'.rsrc'
            assert size <= virtual_size - (rva - address) and size <= raw_size - (rva - address)
            assert struct.unpack_from('<I', image, at + 36)[0] & 0xE0000000 == 0x40000000
            storage = raw + rva - address
    assert storage is not None
    result = {}

    def span(offset, length):
        assert 0 <= offset <= size and 0 <= length <= size - offset
        return storage + offset

    def walk(offset, keys):
        assert len(keys) < 3
        at = span(offset, 16)
        named, numbered = struct.unpack_from('<HH', image, at + 12)
        span(offset + 16, (named + numbered) * 8)
        prior = None
        for i in range(named + numbered):
            name, target = struct.unpack_from('<II', image, at + 16 + i * 8)
            if name & 0x80000000:
                assert i < named
                text_at = name & 0x7fffffff
                length, = struct.unpack_from('<H', image, span(text_at, 2))
                text = span(text_at + 2, length * 2)
                key = image[text:text + length * 2].decode('utf-16le')
                order = (0, struct.unpack('<' + 'H' * length, image[text:text + length * 2]))
            else:
                assert i >= named and name <= 65535
                key, order = name, (1, name)
            assert prior is None or prior < order
            prior = order
            if len(keys) < 2:
                assert target & 0x80000000
                walk(target & 0x7fffffff, (*keys, key))
            else:
                assert not target & 0x80000000 and not named
                entry = span(target, 16)
                data_rva, length, codepage, reserved = struct.unpack_from('<IIII', image, entry)
                assert not reserved and data_rva % 4 == 0
                data_at = span(data_rva - rva, length)
                result[(*keys, key)] = image[data_at:data_at + length]

    walk(0, ())
    return result


def native_resources(path, expected):
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    load = kernel.LoadLibraryExW
    load.argtypes = [ctypes.c_wchar_p, ctypes.c_void_p, ctypes.c_uint32]
    load.restype = ctypes.c_void_p
    module = load(str(path), None, 0x22)  # map resources without executing any DLL code
    assert module, ctypes.get_last_error()
    free = kernel.FreeLibrary
    free.argtypes = [ctypes.c_void_p]
    find = kernel.FindResourceExW
    find.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint16]
    find.restype = ctypes.c_void_p
    kernel.LoadResource.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    kernel.LoadResource.restype = ctypes.c_void_p
    kernel.LockResource.argtypes = [ctypes.c_void_p]
    kernel.LockResource.restype = ctypes.c_void_p
    kernel.SizeofResource.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    kernel.SizeofResource.restype = ctypes.c_uint32
    user = ctypes.WinDLL('user32', use_last_error=True)
    create = user.CreateIconFromResourceEx
    create.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32,
                       ctypes.c_int, ctypes.c_int, ctypes.c_uint32]
    create.restype = ctypes.c_void_p
    user.DestroyIcon.argtypes = [ctypes.c_void_p]
    user.LookupIconIdFromDirectoryEx.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_uint32]
    user.LookupIconIdFromDirectoryEx.restype = ctypes.c_int
    try:
        for (kind, name, language), content in expected.items():
            text = ctypes.create_unicode_buffer(name) if isinstance(name, str) else None
            identifier = ctypes.cast(text, ctypes.c_void_p) if text is not None else ctypes.c_void_p(name)
            entry = find(module, ctypes.c_void_p(kind), identifier, language)
            assert entry, (kind, name, language, ctypes.get_last_error())
            memory = kernel.LoadResource(module, entry)
            address = kernel.LockResource(memory)
            length = kernel.SizeofResource(module, entry)
            assert ctypes.string_at(address, length) == content
            if kind == 3:
                icon = create(address, length, 1, 0x30000, 0, 0, 0)
                assert icon, (kind, name, ctypes.get_last_error())
                assert user.DestroyIcon(icon)
            if kind == 14:
                count, = struct.unpack_from('<H', content, 4)
                ids = {struct.unpack_from('<H', content, 18 + i * 14)[0] for i in range(count)}
                for width in (16, 32, 256):
                    selected = user.LookupIconIdFromDirectoryEx(address, 1, width, width, 0)
                    assert selected in ids and (3, selected, language) in expected
    finally:
        assert free(module)


def activate(path):
    class ActCtx(ctypes.Structure):
        _fields_ = [('size', ctypes.c_uint32), ('flags', ctypes.c_uint32), ('source', ctypes.c_wchar_p),
                    ('arch', ctypes.c_uint16), ('language', ctypes.c_uint16), ('directory', ctypes.c_wchar_p),
                    ('resource', ctypes.c_void_p), ('app', ctypes.c_wchar_p), ('module', ctypes.c_void_p)]
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    create = kernel.CreateActCtxW
    create.argtypes = [ctypes.POINTER(ActCtx)]
    create.restype = ctypes.c_void_p
    record = ActCtx(size=ctypes.sizeof(ActCtx), flags=8, source=str(path), resource=ctypes.c_void_p(1))
    context = create(ctypes.byref(record))
    assert context != ctypes.c_void_p(-1).value, ctypes.get_last_error()
    kernel.ReleaseActCtx.argtypes = [ctypes.c_void_p]
    kernel.ReleaseActCtx(context)


def check_resources(compiler, rc, lld):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='', PYTHONDONTWRITEBYTECODE='1')
    startup = subprocess.STARTUPINFO()
    startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    startup.wShowWindow = 0
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-resources-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)
        assets = root / '资源 files'
        assets.mkdir()
        icon = assets / 'app.ico'
        icon.write_bytes(ico())
        manifest = assets / 'app.manifest'
        manifest.write_bytes(MANIFEST)
        script = assets / 'app.rc'
        script.write_text('/* no SDK headers */\nLANGUAGE 0, 0\n01 24 "app.manifest"\n'
                          '0x65 ICON "app.ico"\nLANGUAGE 011,0x1\n101 ICON "app.ico"\n'
                          '1 24 "app.manifest"\nAPP 24 "app.manifest"\n', encoding='utf-8')
        main = root / 'main.wl'
        main.write_text('func main() -> Int { print("PASS: resource executable"); return 0; }\n', encoding='ascii')

        def run(args, success=True, cwd=root, execute=False):
            nonlocal checks
            result = subprocess.run(list(map(str, args)), cwd=cwd, env=env, startupinfo=startup,
                                    capture_output=True, timeout=90)
            text = (result.stdout + result.stderr).decode('utf-8', errors='replace')
            assert (result.returncode == 0) == success, (args, result.returncode, text)
            assert 'InternalCompilerError' not in text, text
            if execute:
                assert 'PASS:' in text, text
            checks += 1
            return text

        reference_res = root / 'reference.res'
        reference = root / 'reference.dll'
        run([rc, '/no-preprocess', '/C', '65001', '/L', '0', '/FO', reference_res, script], cwd=assets)
        run([lld, '/dll', '/noentry', '/nodefaultlib', '/out:' + str(reference), reference_res])
        expected = resources(reference)
        assert len(expected) == 11, expected.keys()
        native_resources(reference, expected)
        activate(reference)
        checks += 2

        for opt in ('-O0', '-O2', '-Oz'):
            for mode in ('console', 'gui', 'dll'):
                output = root / (mode + opt + ('.dll' if mode == 'dll' else '.exe'))
                args = [compiler, main, script, '--backend=machine', '--linker=white', opt, '-o', output]
                if mode == 'dll': args.append('--shared')
                if mode == 'gui': args.append('-mwindows')
                run(args)
                found = resources(output)
                assert found == expected, (set(found) ^ set(expected), output)
                native_resources(output, found)
                activate(output)
                checks += 2
                original = output.read_bytes()
                run(args)
                assert output.read_bytes() == original
                if mode != 'dll': run([output], execute=True)

        # RC identifiers are case-insensitive, quoted Unicode filenames keep their bytes.
        unicode_rc = assets / 'unicode.RC'
        (assets / '名😀.manifest').write_bytes(MANIFEST)
        unicode_rc.write_text('Mixed 24 "名😀.manifest"\nOther ICON "app.ico"\n', encoding='utf-8-sig')
        named_res = root / 'named.res'
        named_reference = root / 'named-reference.dll'
        run([rc, '/no-preprocess', '/C', '65001', '/L', '0', '/FO', named_res, unicode_rc], cwd=assets)
        run([lld, '/dll', '/noentry', '/nodefaultlib', '/out:' + str(named_reference), named_res])
        named_expected = resources(named_reference)
        named_output = root / 'named-white.dll'
        run([compiler, main, unicode_rc, '--shared', '--backend=machine', '--linker=white', '-o', named_output])
        assert resources(named_output) == named_expected
        native_resources(named_reference, named_expected)
        native_resources(named_output, named_expected)
        checks += 2
        output = root / 'unicode.dll'
        run([compiler, main, script, unicode_rc, '--shared', '--backend=machine', '--linker=white', '-o', output])
        found = resources(output)
        assert found[(24, 'MIXED', 0)] == MANIFEST
        assert found[(14, 'OTHER', 0)]
        native_resources(output, found)
        checks += 1

        # Unsupported syntax and damaged asset containers must leave both output files untouched.
        bad = assets / 'bad.rc'
        output = root / 'protected.dll'
        base_args = [compiler, main, '--shared', '--backend=machine', '--linker=white', '-o', output]
        for content, needle in [('1 VERSIONINFO\n', 'Unsupported resource type'),
                                 ('#include "windows.h"\n', 'Unsupported resource syntax'),
                                 ('LANGUAGE 1024, 0\n', 'out of range'),
                                 ('1 24 "missing.xml"\n', 'Could not read resource file'),
                                 ('1 24 "app.manifest"\n1 24 "app.manifest"', 'Duplicate PE resource'),
                                 ('Mixed 24 "app.manifest"\nMIXED 24 "app.manifest"', 'Duplicate PE resource'),
                                 ('1 24 "app.manifest"\ntrailing', 'identifier, type'),
                                 ('1 ICON "bad.ico"\n', 'ICO'),
                                 ('"Quoted" 24 "app.manifest"\n', 'Invalid resource identifier'),
                                 ('1 24 ""\n', 'quoted resource filename')]:
            (assets / 'bad.ico').write_bytes(ico()[:-1])
            bad.write_text(content, encoding='utf-8')
            output.write_bytes(b'old image')
            output.with_suffix('.lib').write_bytes(b'old library')
            message = run([*base_args, bad], False)
            assert needle in message and str(bad) in message, message
            assert output.read_bytes() == b'old image'
            assert output.with_suffix('.lib').read_bytes() == b'old library'

        valid_icon = ico()
        for position, data in ((0, b'\x01\0'), (2, b'\x02\0'), (4, b'\xff\xff'),
                               (9, b'\x01'), (14, b'\0\0\0\0'), (18, b'\xff\xff\xff\xff'),
                               (18, b'\x01\0\0\0')):
            damaged = bytearray(valid_icon)
            damaged[position:position + len(data)] = data
            (assets / 'bad.ico').write_bytes(damaged)
            bad.write_text('1 ICON "bad.ico"\n', encoding='ascii')
            message = run([*base_args, bad], False)
            assert 'ICO' in message
            assert output.read_bytes() == b'old image'
            assert output.with_suffix('.lib').read_bytes() == b'old library'

        for raw in (b'1 24 "a\0b"', b'//\xff\n', b'\xff\xfe1\0 \0'):
            bad.write_bytes(raw)
            run([*base_args, bad], False)
            assert output.read_bytes() == b'old image'
        # A small ICO can name the same image many times, check its expanded
        # resource size before allocating a separate byte vector for every entry.
        count, length = 32769, 65536
        offset = 6 + count * 16
        entry = struct.pack('<BBBBHHII', 1, 1, 0, 0, 1, 32, length, offset)
        (assets / 'bad.ico').write_bytes(struct.pack('<HHH', 0, 1, count) + entry * count + b'\0' * length)
        bad.write_text('1 ICON "bad.ico"\n', encoding='ascii')
        message = run([*base_args, bad], False)
        assert 'Expanded ICO' in message
        assert output.read_bytes() == b'old image'
        assert output.with_suffix('.lib').read_bytes() == b'old library'
        # No external resource compiler fallback is allowed for unsupported output modes.
        for flags in (['--backend=llvm'], ['--backend=wir'], ['--backend=machine', '--linker=clang'],
                      ['--backend=machine', '--linker=white', '-c'],
                      ['--backend=machine', '--linker=white', '--emit-wir'],
                      ['--backend=machine', '--linker=white', '--target=x86_64-unknown-linux-gnu']):
            message = run([compiler, main, script, *flags, '-o', output], False)
            assert '.rc inputs require' in message
            assert output.read_bytes() == b'old image'
        empty = assets / 'empty.rc'
        empty.write_text('// no resources\n', encoding='ascii')
        outputs = []
        for extras in ([], [empty]):
            target = root / 'empty.exe'
            run([compiler, main, *extras, '--backend=machine', '--linker=white', '-o', target])
            outputs.append(target.read_bytes())
        assert outputs[0] == outputs[1]

    print(f'PASS: RC resources, native Windows APIs and independent llvm-rc/LLD ({checks} checks)')


if __name__ == '__main__':
    check_resources(*(Path(arg).resolve() for arg in sys.argv[1:4]))
