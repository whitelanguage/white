"""Keep the destructor log in the host so it survives FreeLibrary."""
import ctypes
import mmap
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import uuid


kernel = ctypes.WinDLL('kernel32', use_last_error=True) if os.name == 'nt' else None
if kernel:
    kernel.LoadLibraryW.argtypes = [ctypes.c_wchar_p]
    kernel.LoadLibraryW.restype = ctypes.c_void_p
    kernel.GetProcAddress.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    kernel.GetProcAddress.restype = ctypes.c_void_p
    kernel.FreeLibrary.argtypes = [ctypes.c_void_p]
    kernel.FreeLibrary.restype = ctypes.c_int
    kernel.GetModuleHandleW.argtypes = [ctypes.c_wchar_p]
    kernel.GetModuleHandleW.restype = ctypes.c_void_p
    kernel.ExitProcess.argtypes = [ctypes.c_uint32]
    kernel.TerminateProcess.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    kernel.TerminateProcess.restype = ctypes.c_int
    kernel.GetCurrentProcess.restype = ctypes.c_void_p


class Loaded:
    def __init__(self, path, events):
        self.path = path
        self.handle = kernel.LoadLibraryW(str(path))
        assert self.handle, (path, ctypes.get_last_error())
        self.bind('set_events', None, ctypes.POINTER(ctypes.c_int32))(events)
        self.install = self.bind('install', None, ctypes.c_int32)
        self.shutdown = self.bind('shutdown', None)
        self.defaults = self.bind('check_defaults', ctypes.c_int32)
        assert self.defaults() == 0

    def bind(self, name, result, *args):
        address = kernel.GetProcAddress(self.handle, name.encode('ascii'))
        assert address, name
        return ctypes.WINFUNCTYPE(result, *args)(address)

    def entry(self):
        # Invoke the generated entry in a controlled probe, this does not simulate OS exit.
        image = self.path.read_bytes()
        pe, = struct.unpack_from('<I', image, 60)
        rva, = struct.unpack_from('<I', image, pe + 24 + 16)
        return ctypes.WINFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p)(self.handle + rva)

    def close(self):
        assert kernel.FreeLibrary(self.handle), ctypes.get_last_error()
        assert not kernel.GetModuleHandleW(str(self.path)), 'image still mapped after final FreeLibrary'


def log(events):
    assert events[63] == 0, ('destructor saw an invalid reset', events[63])
    return list(events[1:1 + events[0]])


def child(path, tag, mode):
    mapping = mmap.mmap(-1, 256, tagname=tag)
    events = (ctypes.c_int32 * 64).from_buffer(mapping)
    library = Loaded(path, events)
    library.install(0)
    if mode == 'shutdown':
        library.shutdown()
    if mode == 'forced':
        kernel.TerminateProcess(kernel.GetCurrentProcess(), 0)
    else:
        kernel.ExitProcess(0)
    raise AssertionError('termination returned')


def check_lifecycle(compiler):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PYTHONDONTWRITEBYTECODE='1')
    startup = subprocess.STARTUPINFO()
    startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    startup.wShowWindow = 0
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-dll-lifecycle-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args):
            nonlocal checks
            result = subprocess.run(list(map(str, args)), cwd=repo, env=env, capture_output=True,
                                    startupinfo=startup, timeout=120)
            out = (result.stdout + result.stderr).decode('utf-8', errors='replace')
            assert result.returncode == 0, (args, result.returncode, out)
            checks += 1

        for backend in ('llvm', 'wir', 'machine'):
            for opt in ('-O0', '-O2', '-Oz'):
                output = root / (backend + opt + '.dll')
                flags = ['--backend=' + backend, '--shared', opt]
                if backend == 'machine': flags.append('--linker=white')
                run([compiler, repo / 'tests/fixtures/linker/dll_lifecycle.wl', *flags, '-o', output])
                for mode in (0, 1, 2):
                    for manual in (False, True):
                        events = (ctypes.c_int32 * 64)()
                        library = Loaded(output, events)
                        # No implicit public shutdown export, only the ordinary source export exists.
                        assert not kernel.GetProcAddress(library.handle, b'$dll.cleanup')
                        library.install(mode)
                        assert log(events) == []
                        if manual:
                            library.shutdown()
                            saved = log(events)
                            library.shutdown()
                            assert log(events) == saved and events[60] == 2
                        events[62] = 1
                        library.close()
                        found = log(events)
                        expected = [10, 20] if mode == 0 else [30] if mode == 1 else [40, 50, 51, 60, 70, 80, 90, 100, 110, 111, 120]
                        assert sorted(found) == sorted(expected), (backend, opt, mode, manual, found)
                        if mode == 0 and not manual:
                            assert found == [20, 10], 'same-module globals must be released in reverse declaration order'
                        assert events[60] == (2 if manual else 0), 'shutdown is not an implicit compiler hook'
                        checks += 1

                # Windows module reference count, not each FreeLibrary call, controls actual unload.
                events = (ctypes.c_int32 * 64)()
                library = Loaded(output, events)
                second = kernel.LoadLibraryW(str(output))
                assert second == library.handle
                library.install(0)
                events[62] = 1
                assert kernel.FreeLibrary(second)
                assert log(events) == [] and kernel.GetModuleHandleW(str(output))
                library.close()
                assert log(events) == [20, 10]
                checks += 1

                # A user-named shutdown is not a compiler-wide closed state.
                events = (ctypes.c_int32 * 64)()
                library = Loaded(output, events)
                library.install(0)
                library.shutdown()
                assert log(events) == [10, 20]
                library.install(0)
                events[62] = 1
                library.close()
                assert log(events) == [10, 20, 20, 10] and events[60] == 1
                checks += 1

                # Check reason/reserved dispatch and idempotence without relying on process death.
                events = (ctypes.c_int32 * 64)()
                library = Loaded(output, events)
                library.install(0)
                entry = library.entry()
                for reason, reserved in [(1, None), (2, None), (3, None), (99, None), (0, 1)]:
                    assert entry(library.handle, reason, reserved) == 1
                    assert log(events) == []
                events[62] = 1
                assert entry(library.handle, 0, None) == 1
                assert log(events) == [20, 10] and library.defaults() == 0
                assert entry(library.handle, 0, None) == 1 and log(events) == [20, 10]
                library.close()
                assert log(events) == [20, 10]
                checks += 1

                # The shared log survives the child, unlike its heap and DLL data pages.
                for termination in ('exit', 'forced', 'shutdown'):
                    tag = 'white-dll-' + uuid.uuid4().hex
                    mapping = mmap.mmap(-1, 256, tagname=tag)
                    events = (ctypes.c_int32 * 64).from_buffer(mapping)
                    run([sys.executable, Path(__file__).resolve(), '--child', output, tag, termination])
                    assert log(events) == ([10, 20] if termination == 'shutdown' else [])
                    del events
                    mapping.close()

    print(f'PASS: DLL global ARC cleanup, manual shutdown, unload dispatch and process termination ({checks} checks)')


if __name__ == '__main__':
    if os.name != 'nt': raise SystemExit('This test uses the Windows DLL loader')
    if len(sys.argv) == 5 and sys.argv[1] == '--child':
        child(Path(sys.argv[2]).resolve(), sys.argv[3], sys.argv[4])
    if len(sys.argv) != 2: raise SystemExit('usage: test_dll_lifecycle_driver.py wlc')
    check_lifecycle(Path(sys.argv[1]).resolve())
