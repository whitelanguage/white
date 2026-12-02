"""Check White-produced section records without using White's COFF reader."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_object(data):
    machine, count, timestamp, table, rows, optional, flags = struct.unpack_from("<HHIIIHH", data)
    assert (machine, count, timestamp, rows, optional, flags) == (0x8664, 5, 0, 11, 0, 4)
    strings = table + rows * 18
    length = struct.unpack_from("<I", data, strings)[0]
    assert strings + length == len(data)

    def long_name(offset):
        assert 4 <= offset < length
        start = strings + offset
        return data[start:data.index(b"\0", start, strings + length)].decode("ascii")

    sections = []
    for i in range(count):
        header = struct.unpack_from("<8sIIIIIIHHI", data, 20 + i * 40)
        name = header[0].rstrip(b"\0")
        if name.startswith(b"/"):
            name = long_name(int(name[1:]))
        else:
            name = name.decode("ascii")
        sections.append((name, header))
    assert [name for name, _ in sections] == [
        ".text$answer.function", ".pdata$answer.function", ".xdata$answer.function",
        ".text$unused.function", "/123"]

    # Auxiliary rows consume raw indices, relocation indices must skip them.
    symbols = {}
    raw = 0
    while raw < rows:
        at = table + raw * 18
        name, value, section, kind, storage, aux = struct.unpack_from("<8sIhHBB", data, at)
        if name[:4] == b"\0" * 4:
            name = long_name(struct.unpack_from("<I", name, 4)[0])
        else:
            name = name.rstrip(b"\0").decode("ascii")
        assert raw + aux < rows
        symbols[raw] = (name, section, kind, storage)
        if aux:
            assert aux == 1 and storage == 3 and kind == 0 and value == 0
            size, relocs, lines, checksum, parent, selection, reserved, high = struct.unpack_from(
                "<IHHIHBBH", data, at + 18)
            header = sections[section - 1][1]
            assert size == header[3] and relocs == header[7]
            assert (lines, checksum, reserved, high) == (0, 0, 0, 0)
            assert (parent, selection) == {1: (0, 1), 2: (1, 5), 3: (2, 5), 4: (0, 1)}[section]
            assert header[9] & 0x1000
        raw += 1 + aux
    assert list(symbols) == [0, 2, 4, 6, 8, 9, 10]
    assert symbols[8] == ("answer", 1, 0x20, 2)
    assert symbols[9] == ("$answer.unwind.info", 3, 0, 3)
    assert symbols[10] == ("unused", 4, 0x20, 2)

    pdata = sections[1][1]
    for i, target in enumerate((8, 8, 9)):
        offset, index, kind = struct.unpack_from("<IIH", data, pdata[5] + i * 10)
        assert (offset, index, kind) == (i * 4, target, 3)
    assert struct.unpack_from("<III", data, pdata[4]) == (0, 6, 0)


def check_output(compiler, clang=None):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH="")
    checks = 0
    with tempfile.TemporaryDirectory(prefix="white-coff-output-") as temporary:
        root = Path(temporary)
        env["TEMP"] = env["TMP"] = str(root)
        producer = root / "producer.exe"
        source = repo / "tests/machine/x86_64/test_coff_sections.wl"
        build = subprocess.run([str(compiler), str(source), "--backend=machine", "--linker=white",
                                "-O2", "-o", str(producer)], cwd=repo, env=env,
                               capture_output=True, timeout=90)
        assert build.returncode == 0, build.stdout + build.stderr
        checks += 1
        obj = root / "fixture.obj"
        image = root / "fixture.exe"
        previous = None
        for _ in range(2):
            result = subprocess.run([str(producer), str(obj), str(image)], env=env,
                                    capture_output=True, timeout=30)
            assert result.returncode == 0 and b"PASS:" in result.stdout, result
            current = (obj.read_bytes(), image.read_bytes())
            check_object(current[0])
            if previous is not None:
                assert previous == current
            previous = current
            child = subprocess.run([str(image)], capture_output=True, timeout=15)
            assert child.returncode == 42, child
            checks += 3

        if clang:
            linked = root / "lld.exe"
            result = subprocess.run([str(clang), "--target=x86_64-pc-windows-msvc", "-fuse-ld=lld",
                                     "-nostdlib", str(obj), "-Xlinker", "/entry:answer",
                                     "-Xlinker", "/subsystem:console", "-Xlinker", "/opt:ref",
                                     "-Xlinker", "/export:answer", "-o", str(linked)],
                                    capture_output=True, timeout=30)
            assert result.returncode == 0, result.stdout + result.stderr
            child = subprocess.run([str(linked)], capture_output=True, timeout=15)
            assert child.returncode == 42, child
            checks += 2
    print(f"PASS: White COFF output ({checks} checks)")


if __name__ == "__main__":
    check_output(Path(sys.argv[1]).resolve(), sys.argv[2] if len(sys.argv) > 2 else None)
