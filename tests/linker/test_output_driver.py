"""Keep old Windows images and import libraries intact when delivery fails."""
from contextlib import contextmanager
import ctypes
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from test_archive_driver import object_bytes, archive_bytes
from test_comdat_driver import object_bytes as section_object, text as code_section
from test_directives_driver import directive


@contextmanager
def hold_output(path, share_delete=False):
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    kernel.CreateFileW.argtypes = [ctypes.c_wchar_p, ctypes.c_uint32, ctypes.c_uint32,
                                  ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p]
    kernel.CreateFileW.restype = ctypes.c_void_p
    kernel.CloseHandle.argtypes = [ctypes.c_void_p]
    share = 7 if share_delete else 3
    handle = kernel.CreateFileW(str(path), 0x80000000, share, None, 3, 0, None)
    assert handle != ctypes.c_void_p(-1).value, ctypes.get_last_error()
    try:
        yield handle
    finally:
        assert kernel.CloseHandle(handle)


def check_output(compiler):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-output-') as temporary:
        root = Path(temporary) / '输出 files'
        root.mkdir()
        env['TEMP'] = env['TMP'] = str(root)
        source = root / 'export.wl'
        source.write_text('@ExportLib\nfunc answer() -> Int { return 42; }\n', encoding='utf-8')
        flags = ['--backend=machine', '--linker=white']

        def clean_outputs():
            # DeleteFile can wait for a sharing reader to close, keep the leak check bounded.
            deadline = time.monotonic() + 1
            while True:
                leftovers = list(root.glob('*.wlc-*'))
                if not leftovers:
                    return
                assert time.monotonic() < deadline, leftovers
                time.sleep(0.01)

        def build(output, *extra, success=True, cleanup=True):
            nonlocal checks
            child = subprocess.run([str(compiler), str(source), *flags, *map(str, extra), '-o', str(output)],
                                   cwd=repo, env=env, capture_output=True, timeout=120)
            text = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (child.returncode, text)
            assert 'InternalCompilerError' not in text, text
            if cleanup:
                clean_outputs()
            checks += 1
            return text

        dll = root / 'answer.dll'
        lib = dll.with_suffix('.lib')
        for opt in ('-O0', '-O2'):
            build(dll, '--shared', opt)
            before_dll, before_lib = dll.read_bytes(), lib.read_bytes()
            source.write_text('@ExportLib\nfunc answer() -> Int { return 43; }\n', encoding='utf-8')

            # The old writer replaces the DLL before discovering that the .lib is a directory.
            lib.unlink()
            lib.mkdir()
            text = build(dll, '--shared', opt, success=False)
            assert 'LinkError:' in text and str(lib) in text, text
            assert dll.read_bytes() == before_dll
            lib.rmdir()
            lib.write_bytes(before_lib)

            # This lock permits the preflight open, but the second rename must fail.
            # The first image has already been installed and must be restored byte-for-byte.
            with hold_output(lib):
                text = build(dll, '--shared', opt, success=False)
                assert 'Could not save existing output' in text and str(lib) in text, text
            assert dll.read_bytes() == before_dll and lib.read_bytes() == before_lib

            with hold_output(dll):
                build(dll, '--shared', opt, success=False)
            assert dll.read_bytes() == before_dll and lib.read_bytes() == before_lib

            dll.unlink()
            with hold_output(lib):
                build(dll, '--shared', opt, success=False)
            assert not dll.exists() and lib.read_bytes() == before_lib
            lib.unlink()

            # Failure while staging the second file must remove the staged first file as well.
            lib.mkdir()
            build(dll, '--shared', opt, success=False)
            assert not dll.exists() and lib.is_dir()
            lib.rmdir()
            build(dll, '--shared', opt)
            # A reader permitting replacement can retain the old library after a successful link.
            old_bytes = lib.read_bytes()
            with hold_output(lib, share_delete=True) as handle:
                build(dll, '--shared', opt, cleanup=False)
                kernel = ctypes.WinDLL('kernel32', use_last_error=True)
                kernel.ReadFile.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32,
                                             ctypes.POINTER(ctypes.c_uint32), ctypes.c_void_p]
                buffer = ctypes.create_string_buffer(len(old_bytes))
                written = ctypes.c_uint32()
                assert kernel.ReadFile(handle, buffer, len(old_bytes), ctypes.byref(written), None)
                assert written.value == len(old_bytes) and buffer.raw == old_bytes
            clean_outputs()
            loaded = ctypes.WinDLL(str(dll))
            loaded.answer.restype = ctypes.c_int
            assert loaded.answer() == 43
            kernel = ctypes.WinDLL('kernel32', use_last_error=True)
            kernel.FreeLibrary.argtypes = [ctypes.c_void_p]
            assert kernel.FreeLibrary(loaded._handle)
            checks += 1

        source = repo / 'tests/fixtures/linker/output_files.wl'
        helper = root / 'files.exe'
        build(helper)
        child = subprocess.run([str(helper), str(root)], capture_output=True, timeout=15)
        assert child.returncode == 0 and b'PASS:' in child.stdout, child
        checks += 1

        source = repo / 'tests/fixtures/linker/driver_object.wl'
        output = root / 'bad.exe'
        output.write_bytes(b'old executable')

        def save(name, data):
            path = root / name
            path.write_bytes(data)
            return path

        missing = save('missing.obj', object_bytes('answer', b'\xe9\0\0\0\0', [(1, 4, 'lost_function')]))
        text = build(output, missing, success=False)
        assert str(missing) in text and "symbol 'lost_function'" in text and "section '.text' +1" in text, text
        one = save('one.obj', object_bytes('answer', bytes.fromhex('b8 2a000000 c3')))
        two = save('two.obj', one.read_bytes())
        text = build(output, one, two, success=False)
        assert str(one) in text and str(two) in text and "symbol 'answer'" in text and 'related:' in text, text

        archive = save('missing.lib', archive_bytes([('nested-member-with-long-name.obj', missing.read_bytes(), ['answer'])]))
        text = build(output, archive, success=False)
        assert str(archive) + '(nested-member-with-long-name.obj)' in text and 'lost_function' in text, text
        malformed = save('broken.lib', archive_bytes([('broken.obj', b'broken', ['answer'])]))
        text = build(output, malformed, success=False)
        assert str(malformed) + '(broken.obj)' in text and 'at byte' in text, text
        bad_directive = section_object([code_section(value=42, mode=0, name='.text', key='answer'),
                                        directive('/not-supported:here')])
        direct = save('directive.obj', bad_directive)
        text = build(output, direct, success=False)
        assert str(direct) in text and "section '.drectve', input byte " in text, text
        archived = save('directive.lib', archive_bytes([('rule.obj', bad_directive, ['answer'])]))
        text = build(output, archived, success=False)
        assert str(archived) + '(rule.obj)' in text and "section '.drectve', input byte " in text, text
        unsupported = save('token.obj', object_bytes('answer', b'\xb8\0\0\0\0\xc3', [(1, 13, 'answer')]))
        text = build(output, unsupported, success=False)
        assert 'Unsupported AMD64 relocation application' in text and str(unsupported) in text, text
        assert output.read_bytes() == b'old executable'

    print(f'PASS: Windows output and diagnostics ({checks} checks)')


if __name__ == '__main__':
    if sys.platform != 'win32':
        raise SystemExit('This suite uses Windows file sharing and executes PE DLLs.')
    check_output(Path(sys.argv[1]).resolve())
