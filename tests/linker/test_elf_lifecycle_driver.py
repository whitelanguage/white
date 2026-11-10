"""Compare executable initializer arrays with LLD and GNU ld, including loader fixups."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_lifecycle(compiler, clang, docker_image, opt='-O0', arm_image=None):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env.update(WL_PATH=str(repo))
    checks = executions = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-arrays-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, success=True, timeout=90):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env,
                                   capture_output=True, timeout=timeout)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        def docker(script, expected=0, image=None, platform='linux/amd64'):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs',
                                    '--entrypoint', '/bin/sh', image or docker_image, '-c', script],
                                   capture_output=True, timeout=120)
            assert child.returncode == expected, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout

        helper = root / 'startup.exe'
        run([compiler, repo / 'tests/linker/test_elf_startup.wl', '--backend=machine', '--linker=white', opt, '-o', helper])
        assert 'PASS:' in run([helper])
        start = root / 'start.o'
        run([helper, start])
        docker('cp /lib/x86_64-linux-gnu/libc.so.6 /inputs/')
        libc = root / 'libc.so.6'
        interpreter = '/lib64/ld-linux-x86-64.so.2'

        def c_object(name, source):
            path = root / (name + '.c')
            path.write_text(source, encoding='ascii')
            obj = path.with_suffix('.o')
            run([clang, '--target=x86_64-unknown-linux-gnu', '-fPIC', '-fno-stack-protector', '-fno-builtin',
                 '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '-fno-addrsig', '-c', path, '-o', obj])
            return obj

        def sections(raw):
            at = struct.unpack_from('<Q', raw, 40)[0]
            count = struct.unpack_from('<H', raw, 60)[0]
            return [(at + i * 64, struct.unpack_from('<IIQQQQIIQQ', raw, at + i * 64)) for i in range(count)]

        def inspect(path, sizes):
            nonlocal checks
            raw = path.read_bytes()
            ph_at = struct.unpack_from('<Q', raw, 32)[0]
            ph_num = struct.unpack_from('<H', raw, 56)[0]
            ph = [struct.unpack_from('<IIQQQQQQ', raw, ph_at + i * 56) for i in range(ph_num)]
            loads = [p for p in ph if p[0] == 1]
            assert all((p[1] & 3) != 3 for p in loads), loads
            dynamic = next(p for p in ph if p[0] == 2)
            relro = next(p for p in ph if p[0] == 0x6474e552)
            tags = dict(struct.unpack_from('<QQ', raw, at) for at in range(dynamic[2], dynamic[2] + dynamic[5], 16))

            def file_at(address):
                segment = next(p for p in loads if p[3] <= address < p[3] + p[5])
                return segment[2] + address - segment[3]

            for pair, size in zip(((32, 33), (25, 27), (26, 28)), sizes):
                if size == 0:
                    assert pair[0] not in tags and pair[1] not in tags, tags
                    continue
                assert tags[pair[1]] == size and tags[pair[0]] % 8 == 0, tags
                assert relro[3] <= tags[pair[0]] and tags[pair[0]] + size <= relro[3] + relro[6], tags
                file_at(tags[pair[0]] + size - 1)
            runtime = [struct.unpack_from('<QQq', raw, at) for at in
                       range(file_at(tags[7]), file_at(tags[7]) + tags[8], 24)] if tags[8] else []
            checks += 1
            return tags, runtime

        def link(name, objects, libraries=(), sizes=(8, 40, 40), expected=b'', error=''):
            nonlocal checks, executions
            image = root / name
            image.write_bytes(b'previous output')
            message = run([helper, image, interpreter, *objects, '--shared', *libraries, libc], success=not error)
            assert 'InternalCompilerError' not in message and 'RuntimeError' not in message, message
            if error:
                assert error in message and image.read_bytes() == b'previous output', message
                checks += 1
                return None
            info = inspect(image, sizes)
            reference = root / (name + '.lld')
            run([linker, '-m', 'elf_x86_64', '--no-relax', '--export-dynamic', '-e', '_start',
                 '--dynamic-linker=' + interpreter, '-z', 'now', start, *objects, *libraries, libc, '-o', reference])
            gnu = root / (name + '.gnu')
            inputs = ' '.join('/inputs/' + obj.name for obj in (start, *objects, *libraries, libc))
            docker('ld -m elf_x86_64 --no-relax --export-dynamic -e _start --dynamic-linker=' + interpreter +
                   ' -z now ' + inputs + ' -o /inputs/' + gnu.name)
            for candidate in (image, reference, gnu):
                output = docker('ulimit -c 0; cp /inputs/' + candidate.name + ' /tmp/arrays-run; chmod 755 /tmp/arrays-run; '
                                'LD_LIBRARY_PATH=/inputs /tmp/arrays-run', 42)
                assert output == expected, (candidate.name, output, expected)
                executions += 1
            checks += 1
            return info

        prefix = 'extern long write(int,const void*,unsigned long);\n'
        first = c_object('first', prefix + '''
static void pre(void) { write(1,"pre\\n",4); }
void (*pre_slot)(void) __attribute__((section(".preinit_array"),used)) = pre;
__attribute__((constructor(100))) static void low(void) { write(1,"low\\n",4); }
__attribute__((constructor(200))) static void equal(void) { write(1,"first\\n",6); }
__attribute__((constructor)) static void late(void) { write(1,"late\\n",5); }
__attribute__((destructor(100))) static void low_end(void) { write(1,"low-end\\n",8); }
__attribute__((destructor(200))) static void equal_end(void) { write(1,"first-end\\n",10); }
__attribute__((destructor)) static void late_end(void) { write(1,"late-end\\n",9); }
''')
        second = c_object('second', prefix + '''
__attribute__((constructor(200))) static void equal(void) { write(1,"second\\n",7); }
__attribute__((constructor(300))) static void high(void) { write(1,"high\\n",5); }
__attribute__((destructor(200))) static void equal_end(void) { write(1,"second-end\\n",11); }
__attribute__((destructor(300))) static void high_end(void) { write(1,"high-end\\n",9); }
''')
        main = c_object('main', prefix + '''
extern void (*pre_slot)(void);
int main(void) { if (!pre_slot) return 1; write(1,"main\\n",5); return 42; }
void group_message(void) { write(1,"group\\n",6); }
''')
        link('ordered', [first, second, main], expected=
             b'pre\nlow\nfirst\nsecond\nhigh\nlate\nmain\nlate-end\nhigh-end\nsecond-end\nfirst-end\nlow-end\n')
        link('reversed', [second, first, main], expected=
             b'pre\nlow\nsecond\nfirst\nhigh\nlate\nmain\nlate-end\nhigh-end\nfirst-end\nsecond-end\nlow-end\n')

        dso_object = c_object('dso', prefix + '''
__attribute__((constructor)) static void begin(void) { write(1,"dso\\n",4); }
__attribute__((destructor)) static void end(void) { write(1,"dso-end\\n",8); }
void imported_init(void) { write(1,"imported\\n",9); }
void imported_fini(void) { write(1,"imported-end\\n",13); }
''')
        dso = root / 'libarrays.so'
        run([linker, '-m', 'elf_x86_64', '-shared', dso_object, '--soname=libarrays.so', '-o', dso])
        imported = c_object('imported', '''
extern void imported_init(void), imported_fini(void);
void (*i)(void) __attribute__((section(".init_array.150"),used)) = imported_init;
void (*f)(void) __attribute__((section(".fini_array.150"),used)) = imported_fini;
''')
        tags, relocs = link('imported', [first, second, imported, main], [dso], sizes=(8, 48, 48), expected=
             b'pre\ndso\nlow\nimported\nfirst\nsecond\nhigh\nlate\nmain\nlate-end\nhigh-end\nsecond-end\nfirst-end\nimported-end\nlow-end\ndso-end\n')
        assert sum(r[1] & 0xffffffff == 1 and any(tags[t] <= r[0] < tags[t] + tags[n]
                   for t, n in ((25, 27), (26, 28))) for r in relocs) == 2, relocs
        checks += 1

        # The function and callback pointer share a COMDAT signature, only one input survives.
        grouped = root / 'group.s'
        grouped.write_text('.section .text.array_dup,"axG",@progbits,shared_array,comdat\n'
                           '.globl shared_array\n.type shared_array,@function\nshared_array:\njmp group_message\n'
                           '.section .init_array.250,"awG",@init_array,shared_array,comdat\n.quad shared_array\n', encoding='ascii')
        grouped_o = grouped.with_suffix('.o')
        run([clang, '--target=x86_64-unknown-linux-gnu', '-c', grouped, '-o', grouped_o])
        duplicate = root / 'duplicate.o'
        duplicate.write_bytes(grouped_o.read_bytes())
        link('grouped', [first, second, grouped_o, duplicate, main], sizes=(8, 48, 40), expected=
             b'pre\nlow\nfirst\nsecond\ngroup\nhigh\nlate\nmain\nlate-end\nhigh-end\nsecond-end\nfirst-end\nlow-end\n')

        # Empty arrays do not add dynamic tags or require a dummy callback.
        empty = root / 'empty.s'
        empty.write_text('.section .init_array,"aw",@init_array\n.section .fini_array,"aw",@fini_array\n', encoding='ascii')
        empty_o = empty.with_suffix('.o')
        run([clang, '--target=x86_64-unknown-linux-gnu', '-c', empty, '-o', empty_o])
        leaf = c_object('leaf', 'int main(void) { return 42; }')
        link('empty', [empty_o, leaf], sizes=(0, 0, 0), expected=b'')

        # Patch one valid input, failures must leave an existing output untouched.
        original = first.read_bytes()
        array_at, array = next((at, s) for at, s in sections(original) if s[1] == 14)
        changes = ((8, '<Q', 6, 'Invalid ELF initializer array storage'),
                   (48, '<Q', 16, 'Invalid ELF initializer array storage'),
                   (56, '<Q', 4, 'Invalid ELF initializer array storage'),
                   (32, '<Q', 7, 'Invalid ELF initializer array storage'))
        for number, (offset, fmt, value, error) in enumerate(changes):
            raw = bytearray(original)
            struct.pack_into(fmt, raw, array_at + offset, value)
            bad = root / ('bad-' + str(number) + '.o')
            bad.write_bytes(raw)
            link('bad-output-' + str(number), [bad, main], error=error)
        target_index = (array_at - struct.unpack_from('<Q', original, 40)[0]) // 64
        rela = next(s for _, s in sections(original) if s[1] == 4 and s[7] == target_index)
        raw = bytearray(original)
        info = struct.unpack_from('<Q', raw, rela[4] + 8)[0]
        struct.pack_into('<Q', raw, rela[4] + 8, (info & ~0xffffffff) | 2)
        bad = root / 'bad-reloc.o'
        bad.write_bytes(raw)
        link('bad-reloc-output', [bad, main], error='requires aligned 64-bit pointer relocations')
        raw = bytearray(original)
        at = raw.index(b'.init_array.100\0')
        raw[at + len('.init_array.'):at + len('.init_array.') + 3] = b'abc'
        bad = root / 'bad-priority.o'
        bad.write_bytes(raw)
        link('bad-priority-output', [bad, main], error='Invalid ELF initializer array priority')
        for name in ('.init', '.fini', '.ctors', '.dtors'):
            legacy = c_object('legacy-' + name[1:], 'void (*legacy)(void) __attribute__((section("' + name + '"),used)) = 0;')
            link('legacy-output', [legacy, leaf], error='Legacy ELF initializer sections are not supported yet')

        hosts = [('x64', 'x86_64-unknown-linux-gnu', docker_image, 'linux/amd64')]
        if arm_image:
            hosts.append(('arm64', 'aarch64-unknown-linux-gnu', arm_image, 'linux/arm64'))
        for label, target, container, platform in hosts:
            native_obj = root / (label + '-helper.o')
            run([compiler, repo / 'tests/linker/test_elf_startup.wl', '--backend=machine', '--target=' + target,
                 opt, '-c', '-o', native_obj])
            # Both hosts write the same x64 target image, this does not add AArch64 startup support.
            docker('set -eu; clang /inputs/' + native_obj.name + ' -lm -o /tmp/array-helper; /tmp/array-helper; '
                   '/tmp/array-helper /inputs/native-' + label + ' ' + interpreter +
                   ' /inputs/first.o /inputs/second.o /inputs/imported.o /inputs/main.o --shared '
                   '/inputs/libarrays.so /inputs/libc.so.6', image=container, platform=platform)
            assert (root / ('native-' + label)).read_bytes() == (root / 'imported').read_bytes()
            output = docker('cp /inputs/native-' + label + ' /tmp/native-run; chmod 755 /tmp/native-run; '
                            'LD_LIBRARY_PATH=/inputs /tmp/native-run', 42)
            assert output == b'pre\ndso\nlow\nimported\nfirst\nsecond\nhigh\nlate\nmain\nlate-end\nhigh-end\nsecond-end\nfirst-end\nimported-end\nlow-end\ndso-end\n'
            executions += 1
            checks += 1
    print(f'PASS: ELF initializer arrays {opt}: {checks} checks, {executions} native runs with LLD/GNU ld references')


if __name__ == '__main__':
    check_lifecycle(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3],
                    sys.argv[4] if len(sys.argv) > 4 else '-O0', sys.argv[5] if len(sys.argv) > 5 else None)
