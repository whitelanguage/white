"""Check executable dso handles with the real libc archive wrapper and exit callbacks."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_handles(compiler, clang, docker_image, opt='-O0', arm_image=None):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env['WL_PATH'] = str(repo)
    checks = executions = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-dso-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, success=True):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env, capture_output=True, timeout=90)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        def docker(script, expected=0, image=None, platform='linux/amd64'):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs', '--entrypoint', '/bin/sh',
                                    image or docker_image, '-c', script], capture_output=True, timeout=120)
            assert child.returncode == expected, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout

        helper = root / 'helper.exe'
        source = repo / 'tests/linker/test_elf_startup.wl'
        run([compiler, source, '--backend=machine', '--linker=white', opt, '-o', helper])
        assert 'PASS:' in run([helper])
        start, bare = root / 'start.o', root / 'entry.o'
        run([helper, start])
        run([helper, bare, '--entry-only'])
        docker('cp /lib/x86_64-linux-gnu/libc.so.6 /inputs/; '
               'cd /inputs; ar x /usr/lib/x86_64-linux-gnu/libc_nonshared.a atexit.oS')
        libc, wrapper = root / 'libc.so.6', root / 'atexit.oS'
        interpreter = '/lib64/ld-linux-x86-64.so.2'

        def symbols(path):
            raw = path.read_bytes()
            offset = struct.unpack_from('<Q', raw, 40)[0]
            count = struct.unpack_from('<H', raw, 60)[0]
            sections = [struct.unpack_from('<IIQQQQIIQQ', raw, offset + i * 64) for i in range(count)]
            table = next(s for s in sections if s[1] == 2)
            names = sections[table[6]]
            names = raw[names[4]:names[4] + names[5]]
            result = []
            for at in range(table[4], table[4] + table[5], 24):
                item = struct.unpack_from('<IBBHQQ', raw, at)
                name = names[item[0]:].split(b'\0', 1)[0]
                result.append((name, *item[1:]))
            return raw, sections, result

        raw, sections, entries = symbols(start)
        handle, = [s for s in entries if s[0] == b'__dso_handle']
        assert handle[1] == 0x11 and handle[2] == 2 and handle[3] != 0
        data = sections[handle[3]]
        assert data[2] == 3 and data[5] == 8 and data[8] == 8
        assert raw[data[4]:data[4] + 8] == bytes(8)
        assert not any(s[0] == b'__dso_handle' for s in symbols(bare)[2])
        checks += 1

        def obj(name, text):
            path = root / (name + '.c')
            path.write_text(text, encoding='ascii')
            output = path.with_suffix('.o')
            run([clang, '--target=x86_64-unknown-linux-gnu', '-fPIC', '-fno-addrsig', '-O2',
                 '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '-c', path, '-o', output])
            return output

        def hidden(path):
            # This image has no section table, follow DT_SYMTAB/DT_STRTAB through LOAD mappings.
            raw = path.read_bytes()
            offset = struct.unpack_from('<Q', raw, 32)[0]
            count = struct.unpack_from('<H', raw, 56)[0]
            ph = [struct.unpack_from('<IIQQQQQQ', raw, offset + i * 56) for i in range(count)]
            loads = [p for p in ph if p[0] == 1]
            dynamic = next(p for p in ph if p[0] == 2)
            tags = dict(struct.unpack_from('<QQ', raw, at) for at in
                        range(dynamic[2], dynamic[2] + dynamic[5], 16))

            def file_at(address):
                segment = next(p for p in loads if p[3] <= address < p[3] + p[5])
                return segment[2] + address - segment[3]

            count = struct.unpack_from('<I', raw, file_at(tags[4]) + 4)[0]
            table, strings = file_at(tags[6]), file_at(tags[5])
            for i in range(count):
                name = struct.unpack_from('<I', raw, table + i * 24)[0]
                assert raw[strings + name:].split(b'\0', 1)[0] != b'__dso_handle'

        def link(name, objects, output=b'PASS: handle\n', custom=False, libs=None, error=''):
            nonlocal checks, executions
            libs = libs or [libc]
            image = root / name
            image.write_bytes(b'previous output')
            message = run([helper, image, interpreter, *objects, '--shared', *libs], success=not error)
            assert 'InternalCompilerError' not in message and 'RuntimeError' not in message, message
            if error:
                assert error in message and image.read_bytes() == b'previous output', message
                checks += 1
                return
            hidden(image)
            entry = bare if custom else start
            reference = root / (name + '.lld')
            run([linker, '-m', 'elf_x86_64', '--no-relax', '--export-dynamic', '--eh-frame-hdr', '-e', '_start',
                 '--dynamic-linker=' + interpreter, '-z', 'now', entry, *objects, *libs, '-o', reference])
            inputs = ' '.join('/inputs/' + p.name for p in (entry, *objects, *libs))
            docker('ld -m elf_x86_64 --no-relax --export-dynamic --eh-frame-hdr -e _start --dynamic-linker=' +
                   interpreter + ' -z now ' + inputs + ' -o /inputs/' + name + '.gnu')
            for path in (image, reference, root / (name + '.gnu')):
                result = docker('ulimit -c 0; cp /inputs/' + path.name + ' /tmp/handle-run; chmod 755 /tmp/handle-run; '
                                'LD_LIBRARY_PATH=/inputs /tmp/handle-run', 42)
                assert result == output, (path.name, result, output)
                executions += 1
            checks += 1

        preamble = '''
extern int atexit(void (*)(void));
extern int __cxa_atexit(void (*)(void *), void *, void *);
extern void __cxa_finalize(void *);
extern long write(int,const void*,unsigned long);
extern __attribute__((visibility("hidden"))) void *__dso_handle;
static void cleanup(void) { write(1,"exit\\n",5); }
static void tagged(void *value) { write(1,value,2); }
'''
        main = obj('main', preamble + '''
int main(void) {
    if (__dso_handle || ((unsigned long)&__dso_handle & 7)) return 1;
    if (atexit(cleanup) || __cxa_atexit(tagged,"A\\n",__dso_handle) ||
        __cxa_atexit(tagged,"B\\n",__dso_handle)) return 2;
    write(1,"PASS: handle\\n",13); return 42;
}
''')
        expected = b'PASS: handle\nB\nA\nexit\n'
        link('default', [main, wrapper], output=expected)
        finalize = obj('finalize', preamble + '''
int main(void) {
    if (__dso_handle || atexit(cleanup) || __cxa_atexit(tagged,"A\\n",__dso_handle)) return 1;
    __cxa_finalize(__dso_handle); __cxa_finalize(__dso_handle);
    write(1,"PASS: handle\\n",13); return 42;
}
''')
        link('finalize', [finalize, wrapper], output=b'A\nexit\nPASS: handle\n')
        custom = obj('custom', '__attribute__((visibility("hidden"))) void *__dso_handle=(void*)0x12345678;')
        custom_main = obj('custom-main', preamble + '''
int main(void) {
    if (__dso_handle != (void*)0x12345678 || atexit(cleanup)) return 1;
    __cxa_finalize(__dso_handle); __cxa_finalize(__dso_handle);
    write(1,"PASS: handle\\n",13); return 42;
}
''')
        link('custom-first', [custom, custom_main, wrapper], output=b'exit\nPASS: handle\n', custom=True)
        link('custom-last', [custom_main, wrapper, custom], output=b'exit\nPASS: handle\n', custom=True)
        weak = obj('weak', '__attribute__((weak,visibility("hidden"))) void *__dso_handle=(void*)0x12345678;')
        link('weak', [custom_main, weak, wrapper], output=b'exit\nPASS: handle\n', custom=True)
        local = obj('local', '__attribute__((used)) static void *__dso_handle=(void*)0x12345678;')
        link('local', [local, main, wrapper], output=expected)
        # A definition in a discarded COMDAT cannot suppress the startup's live handle.
        grouped = []
        for name, body in (('group-first', '.quad 0\n'),
                           ('group-second', '.globl __dso_handle\n.hidden __dso_handle\n'
                            '__dso_handle:\n.quad 0x12345678\n')):
            path = root / (name + '.s')
            path.write_text('.section .data.' + name + ',"awG",@progbits,crt_group,comdat\n'
                            '.globl crt_group\ncrt_group:\n' + body, encoding='ascii')
            output = path.with_suffix('.o')
            run([clang, '--target=x86_64-unknown-linux-gnu', '-c', path, '-o', output])
            grouped.append(output)
        link('discarded', [*grouped, main, wrapper], output=expected)
        other = obj('other', '__attribute__((visibility("hidden"))) void *__dso_handle;')
        link('duplicate', [custom_main, custom, other, wrapper], error='defined more than once')

        # A library's handle belongs to that library, it must not satisfy the executable's reference.
        library_obj = obj('library', 'void *__dso_handle=(void*)0x12345678; '
                          'void *library_handle(void){return __dso_handle;}')
        library = root / 'libhandle.so'
        run([linker, '-m', 'elf_x86_64', '-shared', library_obj, '--soname=libhandle.so', '-o', library])
        library_main = obj('library-main', preamble + '''
extern void *library_handle(void);
int main(void) {
    if (__dso_handle || library_handle() != (void*)0x12345678 || atexit(cleanup)) return 1;
    write(1,"PASS: handle\\n",13); return 42;
}
''')
        link('separate', [library_main, wrapper], output=b'PASS: handle\nexit\n', libs=[library, libc])

        hosts = [('x64', 'x86_64-unknown-linux-gnu', docker_image, 'linux/amd64')]
        if arm_image:
            hosts.append(('arm64', 'aarch64-unknown-linux-gnu', arm_image, 'linux/arm64'))
        for label, target, container, platform in hosts:
            native_obj = root / (label + '-helper.o')
            run([compiler, source, '--backend=machine', '--target=' + target, opt, '-c', '-o', native_obj])
            docker('set -eu; clang /inputs/' + native_obj.name + ' -lm -o /tmp/handle-helper; /tmp/handle-helper; '
                   '/tmp/handle-helper /inputs/native-' + label + ' ' + interpreter +
                   ' /inputs/main.o /inputs/atexit.oS --shared /inputs/libc.so.6; '
                   '/tmp/handle-helper /inputs/custom-' + label + ' ' + interpreter +
                   ' /inputs/custom-main.o /inputs/atexit.oS /inputs/custom.o --shared /inputs/libc.so.6',
                   image=container, platform=platform)
            assert (root / ('native-' + label)).read_bytes() == (root / 'default').read_bytes()
            assert (root / ('custom-' + label)).read_bytes() == (root / 'custom-last').read_bytes()
            checks += 1
    print(f'PASS: ELF executable handle {opt}: {checks} checks, {executions} native runs with LLD/GNU ld references')


if __name__ == '__main__':
    check_handles(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3],
                  sys.argv[4] if len(sys.argv) > 4 else '-O0', sys.argv[5] if len(sys.argv) > 5 else None)
