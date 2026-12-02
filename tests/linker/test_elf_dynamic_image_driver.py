"""Check dynamic ELF metadata, then run White and LLD images in Linux."""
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
        if high:
            value ^= high >> 24
        value &= ~high
    return value


def inspect_dynamic_sections(data, headers, tags):
    """Check the section-table view against the loader's view of the same bytes."""
    shoff = struct.unpack_from('<Q', data, 40)[0]
    entsize, count, shstrndx = struct.unpack_from('<HHH', data, 58)
    assert entsize == 64 and 0 < shstrndx < count
    assert shoff + entsize * count <= len(data)
    sections = [struct.unpack_from('<IIQQQQIIQQ', data, shoff + i * entsize) for i in range(count)]
    assert sections[0] == (0,) * 10
    strings = sections[shstrndx]
    assert strings[1] == 3 and strings[4] + strings[5] <= shoff

    def name(index):
        start = strings[4] + sections[index][0]
        assert start < strings[4] + strings[5]
        return data[start:data.index(0, start, strings[4] + strings[5])]

    def section(key):
        indices = [i for i in range(1, count) if name(i) == key]
        assert len(indices) == 1, (key, indices)
        return indices[0], sections[indices[0]]

    def span(header, entry):
        assert header[2] == entry[4] and header[3] == entry[3] and header[5] == entry[5], (header, entry)

    for tag, key, size_tag in (
        (4, b'.hash', None), (5, b'.dynstr', 10), (6, b'.dynsym', None), (7, b'.rela.dyn', 8),
        (0x6ffffff0, b'.gnu.version', None), (0x6ffffffe, b'.gnu.version_r', None),
        (32, b'.preinit_array', 33), (25, b'.init_array', 27), (26, b'.fini_array', 28),
    ):
        _, sec = section(key)
        if tag in tags:
            assert tags[tag] == sec[3], (key, tags[tag], sec)
            if size_tag is not None:
                assert tags[size_tag] == sec[5], (key, tags[size_tag], sec)
        elif key != b'.gnu.version':
            # Without VERNEED the version table can exist, but glibc must not read it.
            assert sec[5] == 0 and (size_tag is None or size_tag not in tags), (key, sec)

    str_index, dynstr = section(b'.dynstr')
    sym_index, dynsym = section(b'.dynsym')
    assert dynstr[1] == 3
    assert (dynsym[1], dynsym[6], dynsym[7], dynsym[9]) == (11, str_index, 1, 24)
    for key, kind, link, info, size in (
        (b'.hash', 5, sym_index, 0, 4),
        (b'.gnu.version', 0x6fffffff, sym_index, 0, 2),
        (b'.gnu.version_r', 0x6ffffffe, str_index, tags.get(0x6fffffff, 0), 0),
        (b'.rela.dyn', 4, sym_index, 0, 24),
        (b'.dynamic', 6, str_index, 0, 16),
    ):
        _, sec = section(key)
        assert (sec[1], sec[6], sec[7], sec[9]) == (kind, link, info, size), (key, sec)

    for offset in range(dynsym[4] + 24, dynsym[4] + dynsym[5], 24):
        index, address, size = struct.unpack_from('<HQQ', data, offset + 6)
        if index in (0, 0xfff1):
            continue
        assert index < count and sections[index][2] & 2, (index, address)
        sec = sections[index]
        assert sec[3] <= address and address + size <= sec[3] + sec[5], (index, address, size, sec)

    _, dynamic = section(b'.dynamic')
    span(next(p for p in headers if p[0] == 2), dynamic)
    relro = next(p for p in headers if p[0] == 0x6474e552)
    assert (relro[2], relro[3]) == (dynamic[4], dynamic[3])
    relro_end = relro[3] + relro[6]
    for key in (b'.dynamic', b'.got', b'.preinit_array', b'.init_array', b'.fini_array', b'.relro.padding'):
        _, sec = section(key)
        assert relro[3] <= sec[3] and sec[3] + sec[5] <= relro_end, (key, sec)
    _, padding = section(b'.relro.padding')
    assert padding[3] + padding[5] == relro_end

    interp = [p for p in headers if p[0] == 3]
    _, interp_sec = section(b'.interp')
    if interp:
        assert len(interp) == 1
        span(interp[0], interp_sec)
    else:
        assert interp_sec[5] == 0

    frames = [p for p in headers if p[0] == 0x6474e550]
    _, frame = section(b'.eh_frame')
    _, frame_header = section(b'.eh_frame_hdr')
    if frames:
        assert len(frames) == 1
        span(frames[0], frame_header)
        assert frame_header[5] >= 12 and frame[5] > 0
        assert frame[3] + frame[5] <= frame_header[3]
        address = frame_header[3] + 4 + struct.unpack_from('<i', data, frame_header[4] + 4)[0]
        assert address == frame[3]
    else:
        assert frame_header[5] == 0


def inspect_image(data, machine=62):
    assert data[:7] == b'\x7fELF\x02\x01\x01'
    assert struct.unpack_from('<HH', data, 16) == (2, machine)
    phoff = struct.unpack_from('<Q', data, 32)[0]
    phnum = struct.unpack_from('<H', data, 56)[0]
    headers = [struct.unpack_from('<IIQQQQQQ', data, phoff + p * 56) for p in range(phnum)]
    loads = [p for p in headers if p[0] == 1]
    assert headers[0][0] == 6 and headers[0][5] == phnum * 56
    assert headers[1][0] == 3, 'interpreter must precede LOAD headers'
    interpreter = b'/lib64/ld-linux-x86-64.so.2\0'
    page, abs64, glob_dat = 4096, 1, 6
    if machine == 183:
        interpreter = b'/lib/ld-linux-aarch64.so.1\0'
        page, abs64, glob_dat = 65536, 257, 1025
    assert data[headers[1][2]:headers[1][2] + headers[1][5]] == interpreter
    assert not any(p[1] & 3 == 3 for p in loads), 'writable executable segment'
    for p in loads:
        assert p[5] <= p[6] and p[2] + p[5] <= len(data)
        assert p[2] % p[7] == p[3] % p[7]
        assert p[7] == page
    assert next(p for p in headers if p[0] == 0x6474e551)[1] == 6
    relro = next(p for p in headers if p[0] == 0x6474e552)
    assert relro[3] % page == 0 and relro[6] % page == 0

    def offset(address, size=1):
        spans = [p for p in loads if p[3] <= address and address + size <= p[3] + p[5]]
        assert len(spans) == 1, (address, size, spans)
        p = spans[0]
        return p[2] + address - p[3]

    dynamic = next(p for p in headers if p[0] == 2)
    assert relro[3] <= dynamic[3] and dynamic[3] + dynamic[6] <= relro[3] + relro[6]
    entries = [struct.unpack_from('<QQ', data, dynamic[2] + i) for i in range(0, dynamic[5], 16)]
    assert entries[-1] == (0, 0) and all(e[0] for e in entries[:-1])
    tags = dict(entries)
    inspect_dynamic_sections(data, headers, tags)
    assert tags[11] == 24 and tags[9] == 24 and tags[30] == 8 and tags[0x6ffffffb] == 1
    assert 24 in tags and 21 in tags and 22 not in tags and 23 not in tags
    strings = offset(tags[5], tags[10])

    def text(at):
        assert 0 <= at < tags[10]
        end = data.index(0, strings + at, strings + tags[10])
        return data[strings + at:end]

    needed = [text(value) for tag, value in entries if tag == 1]
    hash_at = offset(tags[4], 8)
    buckets, count = struct.unpack_from('<II', data, hash_at)
    assert buckets > 0 and count > 0
    offset(tags[4], 8 + (buckets + count) * 4)
    symbols = offset(tags[6], count * 24)
    versym = offset(tags[0x6ffffff0], count * 2) if 0x6ffffff0 in tags else None
    versions = {}
    if 0x6ffffffe in tags:
        at = offset(tags[0x6ffffffe])
        for n in range(tags[0x6fffffff]):
            revision, aux_count, owner, aux, step = struct.unpack_from('<HHIII', data, at)
            assert revision == 1 and aux_count > 0
            record = at + aux
            for a in range(aux_count):
                hashed, flags, index, name, following = struct.unpack_from('<IHHII', data, record)
                assert hashed == elf_hash(text(name)) and flags in (0, 2) and 2 <= index < 0x8000
                assert (following == 16) == (a + 1 < aux_count)
                assert index not in versions
                versions[index] = (text(name), text(owner), flags)
                record += following
            assert (step != 0) == (n + 1 < tags[0x6fffffff])
            at += step
    result = []
    assert data[symbols:symbols + 24] == bytes(24)
    for s in range(1, count):
        name, info, visibility, section, value, size = struct.unpack_from('<IBBHQQ', data, symbols + s * 24)
        version = struct.unpack_from('<H', data, versym + s * 2)[0] if versym is not None else 1
        assert not version & 0x8000
        raw_name = text(name)
        assert raw_name and info >> 4 in (1, 2)
        if not section:
            assert value == 0 and visibility == 0 and (version == 1 or version in versions)
        else:
            assert version == 1
        # Follow exactly the loader's bucket chain, not a linear name scan.
        head = struct.unpack_from('<I', data, hash_at + 8 + (elf_hash(raw_name) % buckets) * 4)[0]
        chain = []
        while head:
            assert head < count and head not in chain
            chain.append(head)
            head = struct.unpack_from('<I', data, hash_at + 8 + buckets * 4 + head * 4)[0]
        assert s in chain
        result.append((raw_name, versions.get(version, (b'', b'', 0)), info >> 4, section, value, size))
    relas = []
    at = offset(tags[7], tags[8]) if tags[8] else 0
    assert tags[8] % 24 == 0
    for r in range(0, tags[8], 24):
        address, info, addend = struct.unpack_from('<QQq', data, at + r)
        assert info & 0xffffffff in (abs64, glob_dat) and 0 < info >> 32 < count
        assert any(p[1] & 2 and p[3] <= address and address + 8 <= p[3] + p[6] for p in loads)
        if info & 0xffffffff == glob_dat:
            assert addend == 0 and relro[3] <= address and address + 8 <= relro[3] + relro[6]
        relas.append((address, info >> 32, info & 0xffffffff, addend))
    return needed, result, relas


def check_images(compiler, clang, docker_image=None, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = references = executions = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-dynamic-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, local=False, success=True):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env if local else None,
                                   capture_output=True, timeout=90)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        helper = root / 'image.exe'
        source = repo / 'tests/linker/test_elf_dynamic_image.wl'
        run([compiler, source, '--backend=machine', '--linker=white', opt, '-o', helper], local=True)
        assert 'PASS:' in run([helper], local=True)
        checks += 1

        def assemble(name, source):
            path = root / (name + '.s')
            path.write_text(source, encoding='ascii')
            obj = path.with_suffix('.o')
            run([clang, '--target=x86_64-unknown-linux-gnu', '-c', path, '-o', obj])
            return obj

        def shared(name, source, version_map=None, soname=True):
            path = root / (name + '.c')
            path.write_text(source, encoding='ascii')
            obj = path.with_suffix('.o')
            output = path.with_suffix('.so')
            run([clang, '--target=x86_64-unknown-linux-gnu', '-fPIC', '-c', path, '-o', obj])
            command = [linker, '-m', 'elf_x86_64', '-shared', obj, '-o', output]
            if soname:
                command += ['--soname=' + output.name]
            if version_map:
                script = path.with_suffix('.map')
                script.write_text(version_map, encoding='ascii')
                command += ['--version-script=' + str(script)]
            run(command)
            return output

        def execute(program, expected):
            nonlocal executions
            if not docker_image:
                return
            child = subprocess.run(['docker', 'run', '--rm', '--platform', 'linux/amd64', '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                    '--entrypoint', '/bin/sh', docker_image, '-c',
                                    f'ulimit -c 0; cp /inputs/{program.name} /tmp/elf-test && chmod 755 /tmp/elf-test && LD_LIBRARY_PATH=/inputs /tmp/elf-test'],
                                   capture_output=True, timeout=30)
            assert child.returncode == expected, (program.name, child.returncode, child.stdout, child.stderr)
            executions += 1

        def build(name, objects, libs=(), expected=42, error='', interpreter='/lib64/ld-linux-x86-64.so.2'):
            nonlocal checks, references
            output = root / name
            output.write_bytes(b'old image')
            args = [helper, output, interpreter, *objects]
            if libs:
                args += ['--shared', *libs]
            message = run(args, local=True, success=not error)
            assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
            if error:
                assert error in message and output.read_bytes() == b'old image'
                checks += 1
                return None
            needed, symbols, relas = inspect_image(output.read_bytes())
            assert needed == list(dict.fromkeys(p.name.encode('ascii') for p in libs))
            reference = root / (name + '.lld')
            # With no DSO input LLD leaves out PT_DYNAMIC in ET_EXEC, despite PT_INTERP.
            # PIE forces a real dynamic reference image for these import-free cases.
            options = ['--pie'] if not libs else []
            run([linker, '-m', 'elf_x86_64', '--no-relax', '--export-dynamic', '-e', '_start',
                 '--dynamic-linker=' + interpreter, '-z', 'now', *options, *objects, *libs, '-o', reference])
            references += 1
            execute(output, expected)
            execute(reference, expected)
            checks += 1
            return symbols, relas

        exit_code = 'mov %eax,%edi\nmov $60,%eax\nsyscall\n'
        leaf = assemble('leaf', '.globl _start\n.text\n_start:\nmov $42,%eax\n' + exit_code)
        build('leaf-image', [leaf])
        # A zero-length RELA at a LOAD boundary needs no readable table byte.
        long_name = 'x' * 3940
        page = assemble('page-end', f'.globl {long_name}\n.set {long_name},42\n')
        build('empty-rela-at-page-end', [leaf, page])
        library = shared('libanswer', 'int payload=42; int answer(void){return 42;} int add(int a,int b){return a+b;}')
        call = assemble('call', '.globl _start\n.text\n_start:\ncall answer\n' + exit_code)
        build('call-image', [call], [library])
        args = assemble('args', '.globl _start\n.text\n_start:\nmov $17,%edi\nmov $25,%esi\ncall add\n' + exit_code)
        build('args-image', [args], [library])
        got = assemble('got', '.globl _start\n.text\n_start:\nmov payload@GOTPCREL(%rip),%rax\nmov (%rax),%eax\n' + exit_code)
        symbols, relas = build('got-image', [got], [library])
        assert any(s[0] == b'payload' and s[3] == 0 for s in symbols)
        assert len(relas) == 1 and relas[0][2] == 6
        identity = assemble('identity', '.globl _start\n.text\n_start:\nmov answer@GOTPCREL(%rip),%rax\n'
                            'cmp pointer(%rip),%rax\njne bad\ncall *%rax\n' + exit_code +
                            'bad: mov $1,%eax\n' + exit_code + '.data\npointer: .quad answer\n')
        _, relas = build('identity-image', [identity], [library])
        assert sorted(r[2] for r in relas) == [1, 6]
        addend = assemble('addend', '.globl _start\n.text\n_start:\nmov pointer(%rip),%rax\nsub $4,%rax\nmov (%rax),%eax\n' +
                          exit_code + '.data\npointer: .quad payload+4\n')
        _, relas = build('addend-image', [addend], [library])
        assert relas[0][2:] == (1, 4)
        bss = assemble('bss', '.globl _start\n.text\n_start:\ncall answer\nmov %eax,storage(%rip)\n'
                       'mov storage(%rip),%eax\n' + exit_code + '.bss\n.p2align 12\nstorage: .zero 4096\n')
        build('bss-image', [bss], [library])
        protect = assemble('protect', '.globl _start\n.text\n_start:\nlea answer@GOTPCREL(%rip),%rax\nmovq $0,(%rax)\n'
                           'mov $1,%eax\n' + exit_code)
        build('relro-image', [protect], [library], expected=139)
        override = shared('liboverride', 'int payload=1; int answer(void){return payload;}')
        definition = assemble('definition', '.globl payload\n.type payload,@object\n.data\npayload: .long 42\n.size payload,4\n')
        symbols, _ = build('override-image', [call, definition], [override])
        assert any(s[0] == b'payload' and s[3] != 0 and s[4] for s in symbols)
        common = assemble('common', '.globl _start\n.comm payload,8,16\n.text\n_start:\nmovl $42,payload(%rip)\ncall answer\n' + exit_code)
        build('common-image', [common], [override])
        hidden = assemble('hidden', '.globl payload\n.hidden payload\n.data\npayload: .long 42\n')
        build('hidden-image', [call, hidden], [override], expected=1)
        versions = shared('libversions', 'int old(void){return 41;} int newer(void){return 42;}\n'
                          '__asm__(".symver old,answer@OLD"); __asm__(".symver newer,answer@@NEW");',
                          'OLD {}; NEW {} OLD;')
        symbols, _ = build('default-version', [call], [versions])
        assert next(s for s in symbols if s[0] == b'answer')[1][:2] == (b'NEW', b'libversions.so')
        old_call = assemble('old-call', '.symver imported,answer@OLD\n.globl _start\n.text\n_start:\ncall imported\n' + exit_code)
        symbols, _ = build('old-version', [old_call], [versions], expected=41)
        assert next(s for s in symbols if s[0] == b'answer')[1][:2] == (b'OLD', b'libversions.so')
        weak = assemble('weak', '.weak answer\n.globl _start\n.text\n_start:\nmov answer@GOTPCREL(%rip),%rax\n'
                        'test %rax,%rax\nje absent\ncall *%rax\n' + exit_code + 'absent: mov $42,%eax\n' + exit_code)
        symbols, _ = build('weak-version', [weak], [versions])
        assert next(s for s in symbols if s[0] == b'answer')[1][2] == 2
        declaration = assemble('strong-declaration', '.globl answer\n')
        symbols, _ = build('merged-strong-version', [weak, declaration], [versions])
        version = next(s for s in symbols if s[0] == b'answer')
        assert version[2] == 1 and version[1][2] == 0
        second = shared('libsecond', 'int second(void){return 1;}', 'NEW { global: second; };')
        two_calls = assemble('two-calls', '.symver imported,answer@OLD\n.globl _start\n.text\n_start:\n'
                             'call imported\nmov %eax,%ebx\ncall second\nadd %ebx,%eax\n' + exit_code)
        symbols, _ = build('two-version-owners', [two_calls], [versions, second])
        assert next(s for s in symbols if s[0] == b'answer')[1][:2] == (b'OLD', b'libversions.so')
        assert next(s for s in symbols if s[0] == b'second')[1][:2] == (b'NEW', b'libsecond.so')
        two_versions = assemble('two-versions', '.symver older,answer@OLD\n.globl _start\n.text\n_start:\n'
                                'call older\nmov %eax,%ebx\ncall answer\nadd %ebx,%eax\n' + exit_code)
        symbols, _ = build('two-version-aliases', [two_versions], [versions], expected=83)
        assert sorted(s[1][0] for s in symbols if s[0] == b'answer') == [b'NEW', b'OLD']
        build('weak-absent', [weak])
        # An unused library stays in DT_NEEDED, repeated SONAMEs do not add dependencies.
        extra = shared('libextra', 'int unused(void){return 0;}')
        build('ordered-needed', [call], [library, extra, library])
        no_name = shared('no-name', 'int answer(void){return 42;}', soname=False)
        build('no-soname', [call], [no_name], error='requires a shared-library SONAME')
        build('relative-interpreter', [call], [library], error='absolute path', interpreter='ld.so')
        build('missing-symbol', [call], error='Undefined ELF symbol')
        build('duplicate-definition', [leaf, leaf], error='defined more than once')
        version_export = assemble('version-export', '.globl answer\n.symver answer,answer@@NEW\n.text\nanswer: ret\n')
        build('export-version', [leaf, version_export], error='Versioned executable ELF exports')

        if docker_image:
            run(['docker', 'run', '--rm', '--platform', 'linux/amd64', '--network', 'none',
                 '--mount', f'type=bind,source={root},target=/output', '--entrypoint', '/bin/sh', docker_image,
                 '-c', 'cp /lib/x86_64-linux-gnu/libc.so.6 /output/libc.so.6'])
            pid = assemble('pid', '.globl _start\n.text\n_start:\ncall getpid\ntest %eax,%eax\njle bad\n'
                           'mov $42,%eax\n' + exit_code + 'bad: mov $1,%eax\n' + exit_code)
            symbols, _ = build('libc-image', [pid], [root / 'libc.so.6'])
            assert next(s for s in symbols if s[0] == b'getpid')[1][0].startswith(b'GLIBC_')
            # Build a native reader/writer helper too, host-to-target success alone is insufficient.
            native_obj = root / 'native-helper.o'
            run([compiler, source, '--backend=machine', '--target=x86_64-unknown-linux-gnu', opt,
                 '-c', '-o', native_obj], local=True)
            run(['docker', 'run', '--rm', '--platform', 'linux/amd64', '--network', 'none',
                 '--mount', f'type=bind,source={root},target=/inputs,readonly', '--entrypoint', '/bin/sh', docker_image,
                 '-c', 'clang /inputs/native-helper.o -lm -o /tmp/helper && /tmp/helper && '
                 '/tmp/helper /tmp/white-native /lib64/ld-linux-x86-64.so.2 /inputs/call.o --shared /inputs/libanswer.so && '
                 'chmod 755 /tmp/white-native && LD_LIBRARY_PATH=/inputs /tmp/white-native; result=$?; test "$result" = 42'])
            checks += 1
    print(f'PASS: {checks} dynamic image checks, {references} LLD links, {executions} native executions')


if __name__ == '__main__':
    check_images(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(),
                 sys.argv[3] if len(sys.argv) > 3 else None,
                 sys.argv[4] if len(sys.argv) > 4 else '-O0')
