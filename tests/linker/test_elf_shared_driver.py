"""Read stripped shared libraries, versioned exports and damaged dynamic tables."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def elf_hash(name):
    value = 0
    for byte in name:
        value = ((value << 4) + byte) & 0xffffffff
        high = value & 0xf0000000
        value ^= high >> 24
        value &= ~high
    return value


def fixture(style='both', versions=True, machine=62):
    data = bytearray(1024)
    base = 0x10000
    strings = b'\0value\0libtest.so\0VER_1\0libdep.so\0DEP_1\0'
    data[512:512 + len(strings)] = strings
    tags = [(5, base + 512), (10, len(strings)), (6, base + 600), (11, 24),
            (14, strings.index(b'libtest')), (1, strings.index(b'libdep'))]
    if style in ('sysv', 'both'):
        tags.append((4, base + 700))
    if style in ('gnu', 'both'):
        tags.append((0x6ffffef5, base + 720))
    if versions:
        tags += [(0x6ffffff0, base + 860), (0x6ffffffc, base + 800), (0x6ffffffd, 1),
                 (0x6ffffffe, base + 880), (0x6fffffff, 1)]
    tags.append((0, 0))
    struct.pack_into('<16sHHIQQQIHHHHHH', data, 0, b'\x7fELF\x02\x01\x01' + b'\0' * 9,
                     3, machine, 1, 0, 64, 0, 0, 64, 56, 2, 0, 0, 0)
    struct.pack_into('<IIQQQQQQ', data, 64, 1, 4, 0, base, base, len(data), len(data) + 64, 4096)
    struct.pack_into('<IIQQQQQQ', data, 120, 2, 4, 176, base + 176, base + 176, len(tags) * 16, len(tags) * 16, 8)
    for i, tag in enumerate(tags):
        struct.pack_into('<qQ', data, 176 + 16 * i, *tag)
    struct.pack_into('<IBBHQQ', data, 624, 1, 0x11, 0, 1, base + 960, 8)
    struct.pack_into('<IIIII', data, 700, 1, 2, 1, 0, 0)
    struct.pack_into('<IIIIQII', data, 720, 1, 1, 1, 5, 1, 1, 1)
    if versions:
        struct.pack_into('<HHHHIII', data, 800, 1, 0, 2, 1, elf_hash(b'VER_1'), 20, 0)
        struct.pack_into('<II', data, 820, strings.index(b'VER_1'), 0)
        struct.pack_into('<HH', data, 860, 0, 2)
        struct.pack_into('<HHIII', data, 880, 1, 1, strings.index(b'libdep'), 16, 0)
        struct.pack_into('<IHHII', data, 896, elf_hash(b'DEP_1'), 2, 3, strings.index(b'DEP_1'), 0)
    return data


def section_symbols(data):
    # Independent oracle uses section headers, White only uses program headers.
    shoff = struct.unpack_from('<Q', data, 40)[0]
    count = struct.unpack_from('<H', data, 60)[0]
    sections = [struct.unpack_from('<IIQQQQIIQQ', data, shoff + 64 * i) for i in range(count)]
    table_index = next(i for i, s in enumerate(sections) if s[1] == 11)
    table = sections[table_index]
    strings = sections[table[6]]
    version_table = next((s for s in sections if s[1] == 0x6fffffff and s[6] == table_index), None)
    symbols = []
    for i in range(table[5] // 24):
        name, info, other, section, value, size = struct.unpack_from('<IBBHQQ', data, table[4] + i * 24)
        name_at = strings[4] + name
        name = data[name_at:data.index(0, name_at)].decode('ascii')
        version = struct.unpack_from('<H', data, version_table[4] + i * 2)[0] if version_table else 1
        symbols.append((i, name, -1 if section == 0xfff1 else section, info >> 4, info & 15,
                        other & 3, value, size, version & 0x7fff, bool(version & 0x8000)))
    return symbols


def check_shared(compiler, clang, docker_image=None, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = 0
    real_libraries = 0
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    with tempfile.TemporaryDirectory(prefix='white-elf-shared-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)
        helper = root / 'shared.exe'
        child = subprocess.run([str(compiler), str(repo / 'tests/linker/test_elf_shared.wl'),
                                '--backend=machine', '--linker=white', opt, '-o', str(helper)],
                               cwd=repo, env=env, capture_output=True, timeout=60)
        assert child.returncode == 0, child.stdout + child.stderr

        def read(data, accepted=True, needle='', oracle=False):
            nonlocal checks
            path = root / 'input.so'
            path.write_bytes(data)
            child = subprocess.run([str(helper), str(path)], cwd=root, env=env, capture_output=True, timeout=30)
            output = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == accepted, output[:3000]
            assert ('PASS:' if accepted else 'ELF-ERROR:') in output, output[:3000]
            assert needle in output, (needle, output[:3000])
            assert 'RuntimeError' not in output and 'InternalCompilerError' not in output, output[:3000]
            if oracle:
                actual = []
                for line in output.splitlines():
                    if not line.startswith('SYMBOL: '):
                        continue
                    fields = line[8:].split(' ')
                    actual.append((int(fields[0]), fields[1], *map(int, fields[2:9]), fields[9] == 'true'))
                assert actual == section_symbols(data), (actual[:10], section_symbols(data)[:10])
            checks += 1
            return output

        def changed(data, at, fmt, value):
            result = bytearray(data)
            struct.pack_into(fmt, result, at, value)
            return result

        def tagged(data, tag, value):
            result = bytearray(data)
            size = struct.unpack_from('<Q', data, 152)[0]
            for at in range(176, 176 + size, 16):
                if struct.unpack_from('<q', data, at)[0] == tag:
                    struct.pack_into('<Q', result, at + 8, value)
                    return result
            raise AssertionError(tag)

        for machine in (62, 183):
            for style in ('sysv', 'gnu', 'both'):
                for versions in (False, True):
                    read(fixture(style, versions, machine), needle=f'SHARED: {machine} 2 libtest.so')
        base = fixture()
        for end in (0, 4, 63, 119, 175, 511, 623, 647, 859, 911):
            read(base[:end], False)
        for at, fmt, value in ((4, '<B', 1), (5, '<B', 2), (6, '<B', 2), (16, '<H', 1), (18, '<H', 3),
                               (20, '<I', 2), (32, '<Q', 2**64 - 1), (52, '<H', 63), (54, '<H', 55),
                               (56, '<H', 65535), (96, '<Q', 1025), (104, '<Q', 1023), (112, '<Q', 3),
                               (136, '<Q', 0x20000), (152, '<Q', 17), (512, '<B', 1),
                               (600, '<B', 1), (624, '<I', 10000), (630, '<H', 65535)):
            read(changed(base, at, fmt, value), False)
        for tag, value in ((5, 0x10400), (10, 0), (10, 2**64 - 1), (6, 0x103f0), (11, 23),
                           (14, 9999), (1, 9999), (4, 0x10400), (0x6ffffef5, 0x10400),
                           (0x6ffffff0, 0x103ff), (0x6ffffffc, 0x10400), (0x6ffffffd, 2**64 - 1),
                           (0x6ffffffe, 0x10400), (0x6fffffff, 2**64 - 1)):
            read(tagged(base, tag, value), False)
        # Hash counts are bounded before decoding symbols, two tables must agree.
        for at, fmt, value in ((700, '<I', 0), (704, '<I', 2**32 - 1), (708, '<I', 2),
                               (720, '<I', 0), (724, '<I', 0), (728, '<I', 3), (744, '<I', 0),
                               (744, '<I', 2**32 - 1), (748, '<I', 0), (712, '<I', 1), (716, '<I', 1)):
            read(changed(base, at, fmt, value), False)
        for at, fmt, value in ((800, '<H', 2), (804, '<H', 0), (806, '<H', 0), (808, '<I', 0),
                               (812, '<I', 0), (816, '<I', 20), (820, '<I', 9999), (824, '<I', 8),
                               (860, '<H', 1), (862, '<H', 7), (880, '<H', 2), (882, '<H', 0), (884, '<I', 9999),
                               (888, '<I', 0), (892, '<I', 16), (896, '<I', 0), (902, '<H', 2),
                               (904, '<I', 9999), (908, '<I', 16)):
            read(changed(base, at, fmt, value), False)
        # A hidden alias is retained with its own version, not lost during name merging.
        read(changed(base, 862, '<H', 0x8002), needle='2 true')
        read(changed(base, 628, '<B', 0x1a), needle='1 1 10 0')  # IFUNC kind
        read(changed(base, 628, '<B', 0x16), needle='1 1 6 0')   # TLS kind
        read(changed(base, 628, '<B', 0xa1), needle='1 10 1 0')  # GNU unique binding
        read(changed(base, 629, '<B', 3), needle='1 1 1 3')     # protected visibility
        read(changed(base, 629, '<B', 2), needle='1 1 1 2')     # hidden visibility
        read(changed(base, 513, '<B', 255))                    # raw names need not be UTF-8
        for tag in (0x6ffffff0, 0x6ffffffc, 0x6ffffffd, 0x6ffffffe, 0x6fffffff):
            incomplete = bytearray(base)
            for at in range(176, 176 + struct.unpack_from('<Q', base, 152)[0], 16):
                if struct.unpack_from('<q', base, at)[0] == tag:
                    struct.pack_into('<q', incomplete, at, 99)
                    break
            read(incomplete, False)
        # Singleton duplicate, missing terminator and a PIE are separate errors.
        dynamic_size = struct.unpack_from('<Q', base, 152)[0]
        end = 176 + dynamic_size - 16
        duplicate = changed(base, end, '<q', 5)
        read(duplicate, False, 'Duplicate')
        read(changed(base, end, '<q', 99), False, 'DT_NULL')
        pie = changed(base, 176, '<q', 0x6ffffffb)
        read(changed(pie, 184, '<Q', 0x8000000), False, 'PIE')
        overlaps = bytearray(base)
        overlaps[256:256 + dynamic_size] = base[176:176 + dynamic_size]
        struct.pack_into('<H', overlaps, 56, 3)
        struct.pack_into('<Q', overlaps, 128, 256)
        struct.pack_into('<Q', overlaps, 136, 0x10100)
        struct.pack_into('<IIQQQQQQ', overlaps, 176, 1, 4, 512, 0x10200, 0x10200, 512, 512, 1)
        read(overlaps)
        read(changed(overlaps, 184, '<Q', 0), False, 'Conflicting')
        read(changed(overlaps, 192, '<Q', 0xffff), False, 'address order')
        long_names = bytearray(base) + bytearray(16384 - len(base))
        struct.pack_into('<QQ', long_names, 96, len(long_names), len(long_names))
        long_names[8192:8192 + 4098] = b'\0' + b'x' * 4096 + b'\0'
        for tag, value in ((5, 0x12000), (10, 4098), (0x6ffffffd, 64), (0x6ffffff0, 0x10fa0)):
            long_names = tagged(long_names, tag, value)
        for at in range(176, 176 + dynamic_size, 16):
            if struct.unpack_from('<q', long_names, at)[0] in (0x6ffffffe, 0x6fffffff):
                struct.pack_into('<q', long_names, at, 99)
        struct.pack_into('<HH', long_names, 4000, 0, 2)
        for index in range(64):
            at = 800 + index * 28
            struct.pack_into('<HHHHIII', long_names, at, 1, 0, index + 2, 1,
                             elf_hash(b'x' * (4096 - index)), 20, 28 if index < 63 else 0)
            struct.pack_into('<II', long_names, at + 20, index + 1, 0)
        read(long_names, False, 'work limit')
        # Repeated references to one long name are cached, rather than consuming the budget again.
        for index in range(64):
            struct.pack_into('<I', long_names, 800 + index * 28 + 8, elf_hash(b'x' * 4096))
            struct.pack_into('<I', long_names, 800 + index * 28 + 20, 1)
        read(long_names)

        source = root / 'exports.c'
        source.write_text('extern int dependency(void);\n'
                          'int old_answer(void) { return 1; }\nint new_answer(void) { return 42; }\n'
                          '__asm__(".symver old_answer,answer@VER_1");\n'
                          '__asm__(".symver new_answer,answer@@VER_2");\n'
                          'int visible(void) { return dependency(); }\n'
                          '__attribute__((weak)) int weak(void) { return 3; }\n'
                          '__attribute__((visibility("protected"))) int guarded(void) { return 4; }\n'
                          '__thread int tls;\nint state = 42;\n'
                          'static void *choose(void) { return new_answer; }\n'
                          'int resolver(void) __attribute__((ifunc("choose")));\n', encoding='ascii')
        dependency = root / 'dep.c'
        dependency.write_text('int dependency(void) { return 7; }\n', encoding='ascii')
        script = root / 'versions.map'
        script.write_text('VER_1 { global: answer; };\n'
                          'VER_2 { global: answer; visible; weak; guarded; tls; state; resolver; local: *; } VER_1;\n', encoding='ascii')

        def run(args):
            child = subprocess.run(list(map(str, args)), capture_output=True, timeout=60,
                                   cwd=repo, env=env if args[0] == compiler else None)
            assert child.returncode == 0, child.stdout + child.stderr
            return child.stdout.decode('utf-8', errors='replace').replace('\r\n', '\n')

        for target, emulation in (('x86_64-unknown-linux-gnu', 'elf_x86_64'), ('aarch64-unknown-linux-gnu', 'aarch64elf')):
            obj = root / 'exports.o'
            dep_obj = root / 'dep.o'
            dep_so = root / 'libdep.so'
            run([clang, '--target=' + target, '-fPIC', '-c', source, '-o', obj])
            run([clang, '--target=' + target, '-fPIC', '-c', dependency, '-o', dep_obj])
            run([linker, '-m', emulation, '-shared', '--soname=libdep.so', dep_obj, '-o', dep_so])
            for style in ('sysv', 'gnu', 'both'):
                output = root / 'exports.so'
                run([linker, '-m', emulation, '-shared', '--hash-style=' + style, '--soname=libexports.so',
                     '--version-script=' + str(script), obj, dep_so, '-o', output])
                data = output.read_bytes()
                message = read(data, oracle=True, needle='NEEDED: libdep.so')
                assert 'VER_1' in message and 'VER_2' in message and 'true' in message
                stripped = bytearray(data)
                struct.pack_into('<Q', stripped, 40, 0)
                struct.pack_into('<HHH', stripped, 58, 0, 0, 0)
                assert read(stripped) == message
                real_libraries += 1

            empty = root / 'empty.so'
            # GNU hash must also count the undefined-only prefix, with no hashed exports.
            hidden = root / 'hidden.c'
            hidden.write_text('extern int absent(void);\n'
                              '__attribute__((visibility("hidden"))) int hidden(void) { return absent(); }\n', encoding='ascii')
            hidden_obj = root / 'hidden.o'
            run([clang, '--target=' + target, '-fPIC', '-c', hidden, '-o', hidden_obj])
            run([linker, '-m', emulation, '-shared', '--hash-style=both', hidden_obj, '-o', empty])
            read(empty.read_bytes(), oracle=True)
            real_libraries += 1

        if docker_image:
            # Use the installed libc/libm, not copies synthesized by our ELF writer.
            arch = run(['docker', 'run', '--rm', '--network', 'none', '--entrypoint', '/bin/sh',
                        docker_image, '-c', 'uname -m']).strip()
            assert arch in ('x86_64', 'aarch64'), arch
            libdir = '/lib/' + ('x86_64' if arch == 'x86_64' else 'aarch64') + '-linux-gnu'
            run(['docker', 'run', '--rm', '--network', 'none', '--entrypoint', '/bin/sh',
                 '--mount', f'type=bind,source={root},target=/out', docker_image, '-c',
                 f'cp {libdir}/libc.so.6 /out/libc.so.6 && cp {libdir}/libm.so.6 /out/libm.so.6'])
            native_expected = ''
            for name in ('libc.so.6', 'libm.so.6'):
                data = (root / name).read_bytes()
                message = read(data, oracle=True, needle=name)
                stripped = bytearray(data)
                struct.pack_into('<Q', stripped, 40, 0)
                struct.pack_into('<HHH', stripped, 58, 0, 0, 0)
                assert read(stripped) == message
                real_libraries += 1
                native_expected += message.replace('\r\n', '\n')
            native = root / 'native-helper.o'
            run([compiler, repo / 'tests/linker/test_elf_shared.wl', '--backend=machine',
                 '--target=' + arch + '-unknown-linux-gnu', opt, '-c', '-o', native])
            native_output = run(['docker', 'run', '--rm', '--network', 'none', '--entrypoint', '/bin/sh',
                                 '--mount', f'type=bind,source={root},target=/inputs,readonly', docker_image, '-c',
                                 'clang /inputs/native-helper.o -lm -o /tmp/shared && '
                                 '/tmp/shared /inputs/libc.so.6 && /tmp/shared /inputs/libm.so.6'])
            assert native_output == native_expected
            checks += 2
        print(f'PASS: ELF shared reader ({checks} checks, {real_libraries} independent libraries, {opt})')


if __name__ == '__main__':
    check_shared(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(),
                 sys.argv[3] if len(sys.argv) > 3 else None, sys.argv[4] if len(sys.argv) > 4 else '-O0')
