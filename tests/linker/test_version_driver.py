"""Check VERSIONINFO bytes against llvm-rc and read the resulting images through Windows."""
import ctypes
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from test_resources_driver import resources, ico, MANIFEST, activate, native_resources


FULL = r'''LANGUAGE 9, 1
1 VERSIONINFO
FILEVERSION 1,2,3,4
PRODUCTVERSION 5,6,7,8
FILEFLAGSMASK 0x3fL
FILEFLAGS 1 | 2
FILEOS 0x40004
FILETYPE 1
FILESUBTYPE 0
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904b0"
    BEGIN
      VALUE "CompanyName", "White"
      VALUE "FileDescription", L"编译器😀" " example\0"
      VALUE "Empty", ""
      VALUE "Fragments", "a", "b"
      VALUE "Escapes", "quote: "" and\t tab\n line"
    END
    BLOCK "080404b0"
    BEGIN
      VALUE "CompanyName", "白语言"
    END
  END
  BLOCK "VarFileInfo"
  BEGIN
    VALUE "Translation", 0x409, 1200, 0x804, 1200
  END
END
'''


def query_version(path):
    version = ctypes.WinDLL('version', use_last_error=True)
    size = version.GetFileVersionInfoSizeW
    size.argtypes = [ctypes.c_wchar_p, ctypes.POINTER(ctypes.c_uint32)]
    size.restype = ctypes.c_uint32
    load = version.GetFileVersionInfoW
    load.argtypes = [ctypes.c_wchar_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p]
    load.restype = ctypes.c_int
    query = version.VerQueryValueW
    query.argtypes = [ctypes.c_void_p, ctypes.c_wchar_p, ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_uint32)]
    query.restype = ctypes.c_int
    ignored = ctypes.c_uint32()
    length = size(str(path), ctypes.byref(ignored))
    assert length, ctypes.get_last_error()
    buffer = ctypes.create_string_buffer(length)
    assert load(str(path), 0, length, buffer), ctypes.get_last_error()

    def get(key):
        pointer, count = ctypes.c_void_p(), ctypes.c_uint32()
        assert query(buffer, key, ctypes.byref(pointer), ctypes.byref(count)), (key, ctypes.get_last_error())
        return pointer.value, count.value

    pointer, count = get('\\')
    assert count == 52
    fixed = struct.unpack('<13I', ctypes.string_at(pointer, count))
    assert fixed == (0xFEEF04BD, 0x10000, 0x10002, 0x30004, 0x50006, 0x70008, 0x3f, 3, 0x40004, 1, 0, 0, 0), fixed
    for key, text in [('CompanyName', 'White'), ('FileDescription', '编译器😀 example'), ('Empty', ''),
                      ('Escapes', 'quote: " and\t tab\n line')]:
        pointer, count = get('\\StringFileInfo\\040904b0\\' + key)
        raw = ctypes.string_at(pointer, count * 2).decode('utf-16le')
        assert raw == text + '\0', (key, raw)
    pointer, count = get('\\VarFileInfo\\Translation')
    assert ctypes.string_at(pointer, count) == struct.pack('<4H', 0x409, 1200, 0x804, 1200)


def check_versions(compiler, rc, lld):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='', PYTHONDONTWRITEBYTECODE='1')
    startup = subprocess.STARTUPINFO()
    startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    startup.wShowWindow = 0
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-version-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, success=True):
            nonlocal checks
            result = subprocess.run(list(map(str, args)), cwd=root, env=env, startupinfo=startup,
                                    capture_output=True, timeout=90)
            text = (result.stdout + result.stderr).decode('utf-8', errors='replace')
            assert (result.returncode == 0) == success, (args, result.returncode, text)
            assert 'InternalCompilerError' not in text, text
            checks += 1
            return text

        script = root / 'app.rc'
        (root / 'app.ico').write_bytes(ico())
        (root / 'app.manifest').write_bytes(MANIFEST)
        main = root / 'main.wl'
        main.write_text('func main() -> Int { print("PASS: version executable"); return 0; }\n', encoding='ascii')
        flags = ['--backend=machine', '--linker=white']
        variants = [FULL, FULL.replace('BEGIN', '{').replace('END', '}'),
                    '1 VERSIONINFO BEGIN END',
                    '1 VERSIONINFO FILEVERSION 65535 PRODUCTVERSION 1,2 FILEFLAGS 0xffffffffL BEGIN END',
                    '1 VERSIONINFO BEGIN BLOCK "VarFileInfo" BEGIN VALUE "Translation", 0,0 END '
                    'BLOCK "StringFileInfo" BEGIN BLOCK "00000000" BEGIN VALUE "A", "a\\0discard" "b" END END END',
                    '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN END BLOCK "VarFileInfo" BEGIN END END',
                    FULL + '\n101 ICON "app.ico"\n1 24 "app.manifest"\nLANGUAGE 0,0\n1 VERSIONINFO BEGIN END']
        for index, content in enumerate(variants):
            script.write_text(content, encoding='utf-8')
            res, reference = root / 'oracle.res', root / 'oracle.dll'
            run([rc, '/no-preprocess', '/C', '65001', '/L', '0', '/FO', res, script])
            run([lld, '/dll', '/noentry', '/nodefaultlib', '/out:' + str(reference), res])
            expected = resources(reference)
            for opt in ('-O0', '-O2'):
                for mode in ('exe', 'gui', 'dll'):
                    output = root / (mode + '.' + ('dll' if mode == 'dll' else 'exe'))
                    args = [compiler, main, script, *flags, opt, '-o', output]
                    if mode == 'dll': args.append('--shared')
                    if mode == 'gui': args.append('-mwindows')
                    run(args)
                    found = resources(output)
                    assert found == expected, (index, output, found, expected)
                    if index == 6:
                        native_resources(output, found)
                        activate(output)
                        checks += 2
                    if index < 2:
                        query_version(output)
                        checks += 1
                    if mode != 'dll': assert 'PASS:' in run([output])
                    if index == 0:
                        original = output.read_bytes()
                        run(args)
                        assert output.read_bytes() == original

        # Syntax errors must not replace either half of an existing DLL/import-library pair.
        bad = ['1 VERSIONINFO', '2 VERSIONINFO BEGIN END', 'APP VERSIONINFO BEGIN END',
               '1 VERSIONINFO FILEVERSION 1,2,3,4,5 BEGIN END',
               '1 VERSIONINFO FILEVERSION 65536 BEGIN END',
               '1 VERSIONINFO FILEFLAGS 4294967296 BEGIN END',
               '1 VERSIONINFO FILEFLAGS 1 | BEGIN END',
               '1 VERSIONINFO FILETYPE SOME_MACRO BEGIN END',
               '1 VERSIONINFO FILEFLAGS 1 FILEFLAGS 2 BEGIN END',
               '1 VERSIONINFO BEGIN BLOCK "Unknown" BEGIN END END',
               '1 VERSIONINFO BEGIN BLOCK "VarFileInfo" BEGIN VALUE "Translation", 1 END END',
               '1 VERSIONINFO BEGIN BLOCK "VarFileInfo" BEGIN VALUE "Translation", 1,2,1,2 END END',
               '1 VERSIONINFO BEGIN BLOCK "VarFileInfo" BEGIN VALUE "Translation", 65536,0 END END',
               '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN BLOCK "040904bX" BEGIN END END END',
               '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN BLOCK "040904b0" BEGIN END BLOCK "040904B0" BEGIN END END END',
               '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN BLOCK "040904b0" BEGIN VALUE "Name", "a" VALUE "Name", "b" END END END',
               '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN BLOCK "040904b0" BEGIN VALUE "N\\0ame", "a" END END END',
               '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN BLOCK "040904b0" BEGIN VALUE "A", 1 END END END',
               '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN END BLOCK "StringFileInfo" BEGIN END END',
               '1 VERSIONINFO BEGIN BLOCK "VarFileInfo" BEGIN END BLOCK "VarFileInfo" BEGIN END END',
               '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN BLOCK "040904b0" BEGIN VALUE "A", "' + 'x' * 32768 + '" END END END',
               '1 VERSIONINFO BEGIN BLOCK "StringFileInfo" BEGIN BLOCK "040904b0" BEGIN VALUE "A", "a\\01b" END END END',
               '1 24 "bad\\0path"', '1 24 "bad\\npath"', FULL + FULL]
        output = root / 'protected.dll'
        library = output.with_suffix('.lib')
        for content in bad:
            output.write_bytes(b'old image')
            library.write_bytes(b'old library')
            script.write_text(content, encoding='utf-8')
            text = run([compiler, main, script, *flags, '--shared', '-o', output], success=False)
            assert '.rc:' in text or 'Duplicate PE resource' in text, text
            assert output.read_bytes() == b'old image' and library.read_bytes() == b'old library'

    print(f'PASS: VERSIONINFO oracle, Windows version APIs and invalid inputs ({checks} checks)')


if __name__ == '__main__':
    if os.name != 'nt': raise SystemExit('This test uses the Windows version APIs')
    if len(sys.argv) != 4: raise SystemExit('usage: test_version_driver.py wlc llvm-rc lld-link')
    check_versions(*(Path(arg).resolve() for arg in sys.argv[1:]))
