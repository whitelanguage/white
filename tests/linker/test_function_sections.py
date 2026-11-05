"""Run machine-produced function contributions through White and LLD."""
import ctypes
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def exception_size(data):
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    assert data[pe:pe + 4] == b"PE\0\0"
    return struct.unpack_from("<I", data, pe + 24 + 112 + 3 * 8 + 4)[0]


def check_library(path):
    library = ctypes.WinDLL(str(path))
    try:
        library.Answer.restype = ctypes.c_int
        assert library.Answer() == 42
        # The loader must find the retained caller's own record, not the removed function's record.
        address = ctypes.cast(library.Answer, ctypes.c_void_p).value
        image = ctypes.c_ulonglong()
        lookup = ctypes.windll.ntdll.RtlLookupFunctionEntry
        lookup.argtypes = [ctypes.c_ulonglong, ctypes.POINTER(ctypes.c_ulonglong), ctypes.c_void_p]
        lookup.restype = ctypes.c_void_p
        record = lookup(address, ctypes.byref(image), None)
        assert record and image.value == library._handle
        begin, end, unwind = struct.unpack("<III", ctypes.string_at(record, 12))
        assert image.value + begin <= address < image.value + end and unwind != 0
    finally:
        free = ctypes.windll.kernel32.FreeLibrary
        free.argtypes = [ctypes.c_void_p]
        assert free(library._handle)


def check_sections(compiler, clang=None):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH="")
    checks = 0
    with tempfile.TemporaryDirectory(prefix="white-function-sections-") as temporary:
        root = Path(temporary)
        env["TEMP"] = env["TMP"] = str(root)
        producer = root / "producer.exe"
        obj, small, full, dll = [root / name for name in ("functions.obj", "small.exe", "full.exe", "functions.dll")]

        def invoke(*args):
            result = subprocess.run([str(compiler), *map(str, args)], cwd=repo, env=env,
                                    capture_output=True, timeout=90)
            assert result.returncode == 0, result.stdout + result.stderr

        previous = None
        for opt in ("-O0", "-Os", "-Oz"):
            invoke(repo / "tests/machine/x86_64/test_function_sections.wl", "--backend=machine",
                   "--linker=white", opt, "-o", producer)
            result = subprocess.run([str(producer), str(obj), str(small), str(full), str(dll)],
                                    env=env, capture_output=True, timeout=30)
            assert result.returncode == 0 and b"PASS:" in result.stdout, result
            current = tuple(path.read_bytes() for path in (obj, small, full, dll))
            if previous is not None:
                assert current == previous
            previous = current
            assert len(current[2]) - len(current[1]) > 4096
            assert [exception_size(data) for data in current[1:]] == [24, 36, 12]
            for executable in (small, full):
                child = subprocess.run([str(executable)], capture_output=True, timeout=15)
                assert child.returncode == 42, child
            check_library(dll)
            checks += 7

        # The generated body has static callees and a relocated function pointer in readonly data.
        if clang:
            for shared in (False, True):
                image = root / ("lld.dll" if shared else "lld.exe")
                command = [str(clang), "--target=x86_64-pc-windows-msvc", "-fuse-ld=lld",
                           "-nostdlib", str(obj), "-Xlinker", "/opt:ref", "-o", str(image)]
                if shared:
                    command += ["-shared", "-Xlinker", "/noentry", "-Xlinker", "/export:Answer=relay"]
                else:
                    command += ["-Xlinker", "/entry:main", "-Xlinker", "/subsystem:console"]
                result = subprocess.run(command, capture_output=True, timeout=30)
                assert result.returncode == 0, result.stdout + result.stderr
                assert exception_size(image.read_bytes()) == (12 if shared else 24)
                if shared:
                    check_library(image)
                else:
                    child = subprocess.run([str(image)], capture_output=True, timeout=15)
                    assert child.returncode == 42, child
                checks += 3

        # Exercise the driver policy as well as the pure module API, including startup and recursive calls.
        for opt in ("-Os", "-Oz"):
            source_dll = root / ("source" + opt + ".dll")
            invoke(repo / "tests/integration/ffi/test_lib_export.wl", "--backend=machine", "--linker=white",
                   opt, "--shared", "-o", source_dll)
            library = ctypes.WinDLL(str(source_dll))
            try:
                library.factorial.argtypes = [ctypes.c_int]
                library.factorial.restype = ctypes.c_int
                library.multiply_float.argtypes = [ctypes.c_double, ctypes.c_double]
                library.multiply_float.restype = ctypes.c_double
                library.read_count.restype = ctypes.c_int
                assert library.factorial(6) == 720
                assert library.multiply_float(2.5, 4.0) == 10.0
                assert library.read_count() == 42
            finally:
                assert ctypes.windll.kernel32.FreeLibrary(library._handle)
            assert source_dll.with_suffix(".lib").read_bytes().startswith(b"!<arch>\n")
            checks += 3
    print(f"PASS: Machine function sections ({checks} checks)")


if __name__ == "__main__":
    check_sections(Path(sys.argv[1]).resolve(), sys.argv[2] if len(sys.argv) > 2 else None)
