"""Link bigobj inputs from an independent encoder, Clang and the White writer."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from test_archive_driver import archive_bytes
from test_comdat_driver import object_bytes, text, unwind
from test_weak_driver import object_bytes as weak_object


MAGIC = bytes.fromhex("c7 a1 ba d1 ee ba a9 4b af 20 fa f6 6a a4 dc b8")


def bigobj(data):
    # Raw symbol indices stay unchanged, each auxiliary still occupies one index.
    machine, count, stamp, offset, total, optional, flags = struct.unpack_from("<HHIIIHH", data)
    assert machine == 0x8664 and optional == 0
    headers = bytearray(data[20:20 + count * 40])
    for section in range(count):
        for field in (20, 24, 28):
            pos = section * 40 + field
            value, = struct.unpack_from("<I", headers, pos)
            if value:
                struct.pack_into("<I", headers, pos, value + 36)
    symbols = bytearray()
    index = 0
    while index < total:
        pos = offset + index * 18
        name, value, section, kind, storage, aux = struct.unpack_from("<8sIhHBB", data, pos)
        symbols += struct.pack("<8sIiHBB", name, value, section, kind, storage, aux)
        for record in range(aux):
            start = pos + (record + 1) * 18
            symbols += data[start:start + 18] + b"\0\0"
        index += aux + 1
    header = struct.pack("<HHHHI16sIIIIIII", 0, 0xffff, 2, machine, stamp, MAGIC,
                         0, 0, 0, 0, count, offset + 36, total)
    return (header + headers + data[20 + count * 40:offset] + symbols + data[offset + total * 18:])


def check_bigobj(compiler, clang, readobj):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH="")
    checks = 0
    with tempfile.TemporaryDirectory(prefix="white-bigobj-") as temporary:
        root = Path(temporary)
        env["TEMP"] = env["TMP"] = str(root)
        source = repo / "tests/fixtures/linker/driver_object.wl"

        def save(name, data):
            path = root / name
            path.write_bytes(data)
            return path

        def run(inputs, opt="-O2", needle=None, caller=source):
            nonlocal checks
            output = root / f"case-{checks}.exe"
            if needle:
                output.write_bytes(b"untouched")
            result = subprocess.run([str(compiler), str(caller), "--backend=machine", "--linker=white",
                                     opt, "-o", str(output), *map(str, inputs)], cwd=repo, env=env,
                                    capture_output=True, timeout=90)
            message = (result.stdout + result.stderr).decode("utf-8", errors="replace")
            assert (result.returncode == 0) == (needle is None), (inputs, message)
            assert "InternalCompilerError" not in message, message
            if needle:
                assert needle in message, message
                assert output.read_bytes() == b"untouched"
            else:
                child = subprocess.run([str(output)], capture_output=True, timeout=15)
                assert child.returncode == 0 and b"PASS:" in child.stdout, child
            checks += 1
            return output

        def inspect(path, sections):
            nonlocal checks
            result = subprocess.run([str(readobj), "--file-headers", str(path)], capture_output=True, timeout=30)
            assert result.returncode == 0, result.stderr
            assert f"SectionCount: {sections}".encode() in result.stdout, result.stdout
            checks += 1

        def reference(path):
            nonlocal checks
            output = root / f"reference-{checks}.exe"
            result = subprocess.run([str(clang), "--target=x86_64-w64-windows-gnu", "-fuse-ld=lld", "-nostdlib",
                                     "-Wl,--entry,answer,--subsystem,console", str(path), "-o", str(output)],
                                    capture_output=True, timeout=40)
            assert result.returncode == 0, result.stderr
            child = subprocess.run([str(output)], capture_output=True, timeout=15)
            assert child.returncode == 42, child
            checks += 1

        plain = bigobj(object_bytes([text(mode=0)]))
        path = save("plain.obj", plain)
        inspect(path, 1)
        for opt in ("-O0", "-O2", "-Oz"):
            run([path], opt)
        reference(path)
        for second in (False, True):
            library = save(f"big-{second}.lib", archive_bytes([("big.obj", plain, ["answer"])], second=second))
            run([library])

        # A bigobj section auxiliary has the same fields, padded to a 20-byte slot.
        ordinary = save("ordinary.obj", object_bytes([text()]))
        duplicate = save("duplicate.obj", bigobj(object_bytes([text(1)])))
        run([ordinary, duplicate])
        largest = save("largest.obj", bigobj(object_bytes([dict(text(mode=6), data=b"\xb8\x2a\0\0\0\xc3\x90")])))
        smaller = save("smaller.obj", object_bytes([text(1, mode=6)]))
        run([smaller, largest])
        exact = save("exact.obj", bigobj(object_bytes([text(mode=4)])))
        run([exact, save("exact-copy.obj", object_bytes([text(mode=4)]))])
        run([exact, save("exact-wrong.obj", object_bytes([text(1, mode=4)]))], needle="COMDAT")

        unwind_path = save("unwind.obj", bigobj(object_bytes(unwind())))
        run([unwind_path])
        reference(unwind_path)

        fallback = save("fallback.obj", bigobj(object_bytes([text(key="fallback", mode=0)])))
        for mode in (1, 2, 3):
            alias = bigobj(weak_object([dict(name="answer", fallback="fallback", search=mode), dict(name="fallback")]))
            alias_path = save(f"weak-{mode}.obj", alias)
            run([alias_path, fallback])
            run([save(f"weak-{mode}.lib", archive_bytes([("weak.obj", alias, ["answer"])])), fallback])

        # Reserved negative sections must survive the 32-bit field conversion.
        special = bigobj(object_bytes([text(mode=0)], extra=[dict(name="absolute", section=-1, value=42),
                                                            dict(name="debug", section=-2, storage=3)]))
        run([save("reserved.obj", special)])

        def changed(data, offset, encoding, value):
            copy = bytearray(data)
            struct.pack_into(encoding, copy, offset, value)
            return copy

        symoff, = struct.unpack_from("<I", plain, 48)
        for name, offset, encoding, value, needle in (
            ("class", 12, "<I", 0, "class identifier"),
            ("machine", 6, "<H", 0x14c, "AMD64"),
            ("version", 4, "<H", 3, "version"),
            ("metadata", 36, "<I", 1, "metadata"),
            ("sections", 44, "<I", 0xffffffff, "section table"),
            ("symoff", 48, "<I", 8, "symbol table range"),
            ("symcount", 52, "<I", 0xffffffff, "symbol table range"),
            ("section", symoff + 12, "<I", 0x80000000, "symbol section"),
            ("aux", symoff + 19, "<B", 255, "auxiliary"),
        ):
            run([save(f"bad-{name}.obj", changed(plain, offset, encoding, value))], needle=needle)
        run([save("truncated-header.obj", plain[:55])], needle="Truncated COFF bigobj header")
        run([save("truncated-symbol.obj", plain[:symoff + 19])], needle="symbol table range")
        bad_member = changed(plain, 12, "<I", 0)
        run([save("bad-member.lib", archive_bytes([("bad.obj", bad_member, ["answer"])]))], needle="class identifier")

        assoc = bigobj(object_bytes(unwind()))
        table, = struct.unpack_from("<I", assoc, 48)
        # First root: definition/aux/key, then the associative section definition/aux.
        assoc_aux = table + 4 * 20
        run([save("bad-parent.obj", changed(assoc, assoc_aux + 16, "<H", 1))], needle="COMDAT parent")
        weak = bigobj(weak_object([dict(name="answer", fallback="fallback"), dict(name="fallback")]))
        table, = struct.unpack_from("<I", weak, 48)
        run([save("bad-tag.obj", changed(weak, table + 20, "<I", 1)), fallback], needle="primary symbol")

        # Clang also emits ordinary objects with positive section numbers above INT16_MAX.
        # Put the definition and its associative child last, a low-numbered entry would miss truncation.
        for padding in (32768, 65536):
            assembly = root / "many.s"
            assembly.write_text(''.join(f'.section .pad${i},"dr"\n' for i in range(padding)) +
                                '.section .text$answer,"xr",discard,answer\n.globl answer\n'
                                'answer:\nmovl $42, %eax\nretq\n'
                                '.section .rdata$ptr,"dr",associative,answer\n.p2align 3\n.quad answer\n',
                                encoding="ascii")
            native = root / f"clang-{padding}.obj"
            result = subprocess.run([str(clang), "--target=x86_64-pc-windows-msvc", "-c", str(assembly), "-o", str(native)],
                                    capture_output=True, timeout=60)
            assert result.returncode == 0, result.stderr
            assert (native.read_bytes()[:4] == b"\0\0\xff\xff") == (padding == 65536)
            inspect(native, padding + 5)
            run([native])
            run([save(f"clang-{padding}.lib", archive_bytes([("clang.obj", native.read_bytes(), ["answer"])]))])
            reference(native)

        producer = root / "producer.exe"
        result = subprocess.run([str(compiler), str(repo / "tests/machine/x86_64/test_coff_bigobj.wl"),
                                 "--backend=machine", "--linker=white", "-O2", "-o", str(producer)],
                                cwd=repo, env=env, capture_output=True, timeout=90)
        assert result.returncode == 0, result.stdout + result.stderr
        produced = root / "white-big.obj"
        result = subprocess.run([str(producer), str(produced)], capture_output=True, timeout=40)
        assert result.returncode == 0 and b"PASS:" in result.stdout, result
        inspect(produced, 65538)
        run([produced], "-Oz")
        run([save("white-big.lib", archive_bytes([("white.obj", produced.read_bytes(), ["answer"])]))], "-Oz")
        reference(produced)

        # Exercise the actual module producer too, the old 10921-function guard packed this into one .text.
        large = root / "large.wl"
        large.write_text('import "process"\n' +
                         ''.join(f'func f{i}() -> Int {{ return process.id(); }}\n' for i in range(10922)) +
                         'func main() -> Int {\n' + ''.join(f'    f{i}();\n' for i in range(10922)) +
                         '    print("PASS: large function-section program"); return 0;\n}\n', encoding="ascii")
        output = root / "large.exe"
        result = subprocess.run([str(compiler), str(large), "--backend=machine", "--linker=white", "-Oz",
                                 "--keep-temps", "-o", str(output)], cwd=root, env=env, capture_output=True, timeout=180)
        assert result.returncode == 0, result.stdout + result.stderr
        object_path = root / "large.obj"
        data = object_path.read_bytes()
        assert data[:4] == b"\0\0\xff\xff", "large module lost function sections"
        sections, = struct.unpack_from("<I", data, 44)
        assert sections > 32767, sections
        inspect(object_path, sections)
        child = subprocess.run([str(output)], capture_output=True, timeout=15)
        assert child.returncode == 0 and b"PASS:" in child.stdout, child
        checks += 1
    print(f"PASS: AMD64 bigobj driver ({checks} checks)")


if __name__ == "__main__":
    check_bigobj(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve())
