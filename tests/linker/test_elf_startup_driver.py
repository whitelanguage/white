"""Run ordinary machine objects with White's glibc entry and ELF writer."""
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_startup(compiler, clang, docker_image, opt='-O0', bootstrap=False, target='x86_64-unknown-linux-gnu'):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    arm = target == 'aarch64-unknown-linux-gnu'
    assert arm or target == 'x86_64-unknown-linux-gnu', target
    platform = 'linux/arm64' if arm else 'linux/amd64'
    emulation = 'aarch64elf' if arm else 'elf_x86_64'
    libdir = 'aarch64-linux-gnu' if arm else 'x86_64-linux-gnu'
    interpreter = '/lib/ld-linux-aarch64.so.1' if arm else '/lib64/ld-linux-x86-64.so.2'
    helper_args = ['--aarch64'] if arm else []
    checks = executions = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-startup-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, local=False, success=True, timeout=90):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env if local else None,
                                   capture_output=True, timeout=timeout)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        def docker(script, expected=0, arguments=(), source=False):
            mounts = ['--mount', f'type=bind,source={root},target=/inputs']
            if source:
                mounts += ['--mount', f'type=bind,source={repo},target=/repo,readonly']
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    *mounts,
                                    '--entrypoint', '/bin/sh', docker_image, '-c', script, 'startup-test', *arguments],
                                   capture_output=True, timeout=120 if source else 60)
            assert child.returncode == expected, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout

        helper = root / 'startup.exe'
        helper_source = repo / 'tests/linker/test_elf_startup.wl'
        run([compiler, helper_source, '--backend=machine', '--linker=white', opt, '-o', helper], local=True)
        assert 'PASS:' in run([helper, *helper_args], local=True)
        start = root / 'start.o'
        run([helper, *helper_args, start], local=True)
        run([helper, *helper_args, root / 'entry-only.o', '--entry-only'], local=True)

        # Read the generated RELA independently, including the offsets inside the entry.
        raw = start.read_bytes()
        table = struct.unpack_from('<Q', raw, 40)[0]
        count = struct.unpack_from('<H', raw, 60)[0]
        sections = [struct.unpack_from('<IIQQQQIIQQ', raw, table + i * 64) for i in range(count)]
        relas = [s for s in sections if s[1] == 4]
        assert struct.unpack_from('<HH', raw, 16) == (1, 183 if arm else 62)
        expected_relocs = [(32, 275, 0), (36, 277, 0), (40, 311, 0), (44, 312, 0)] if arm else [(39, 2, -4), (45, 9, -4)]
        assert len(relas) == 1 and relas[0][5] == len(expected_relocs) * 24
        reloc = [struct.unpack_from('<QQq', raw, relas[0][4] + i * 24) for i in range(len(expected_relocs))]
        assert [(r[0], r[1] & 0xffffffff, r[2]) for r in reloc] == expected_relocs
        text = raw[sections[1][4]:sections[1][4] + sections[1][5]]
        if arm:
            # Assemble the contract independently, production startup uses the White encoder.
            assembly = root / 'entry-reference.s'
            assembly.write_text('''.text
.globl _start
.symver libc_start, __libc_start_main@GLIBC_2.34
_start:
mov x29, #0
mov x30, #0
mov x5, x0
ldr x1, [sp]
add x2, sp, #8
mov x6, sp
mov x3, #0
mov x4, #0
adrp x0, main
add x0, x0, :lo12:main
adrp x16, :got:libc_start
ldr x16, [x16, :got_lo12:libc_start]
blr x16
brk #0
''', encoding='ascii')
            reference = assembly.with_suffix('.o')
            run([clang, '--target=' + target, '-c', assembly, '-o', reference])
            other = reference.read_bytes()
            header = struct.unpack_from('<Q', other, 40)[0]
            other_count = struct.unpack_from('<H', other, 60)[0]
            other_sections = [struct.unpack_from('<IIQQQQIIQQ', other, header + i * 64) for i in range(other_count)]
            executable = [section for section in other_sections if section[1] == 1 and section[2] & 4]
            assert len(executable) == 1
            other_text = executable[0]
            assert text == other[other_text[4]:other_text[4] + other_text[5]], text.hex()
        else:
            assert text[:2] == b'\x31\xed'
        checks += 1

        docker(f'cp /lib/{libdir}/libc.so.6 /inputs/; cp /lib/{libdir}/libm.so.6 /inputs/')
        libraries = [root / 'libc.so.6', root / 'libm.so.6']

        def link(name, objects, libs=libraries, error=''):
            nonlocal checks
            image = root / name
            image.write_bytes(b'previous output')
            message = run([helper, *helper_args, image, interpreter, *objects, '--shared', *libs], local=True, success=not error)
            assert 'InternalCompilerError' not in message and 'RuntimeError' not in message, message
            if error:
                assert error in message and image.read_bytes() == b'previous output'
                checks += 1
                return None
            assert image.read_bytes()[:7] == b'\x7fELF\x02\x01\x01'
            assert struct.unpack_from('<HH', image.read_bytes(), 16) == (2, 183 if arm else 62)
            reference = root / (name + '.lld')
            run([linker, '-m', emulation, '--no-relax', '--export-dynamic', '-e', '_start',
                 '--dynamic-linker=' + interpreter, '-z', 'now', start, *objects, *libs, '-o', reference])
            # This third image uses system crt1/crtbegin, no White entry object.
            native = root / (name + '.system')
            inputs = ' '.join('/inputs/' + p.name for p in [*objects, *libs])
            docker(f'clang -no-pie -Wl,--export-dynamic -Wl,-z,now -Wl,--no-relax {inputs} -o /inputs/{native.name}')
            checks += 1
            return image, reference, native

        def execute(images, expected=0, arguments=(), contains=b'PASS:', exact=None):
            nonlocal executions
            outputs = []
            for image in images:
                output = docker('ulimit -c 0; cp /inputs/' + image.name + ' /tmp/startup-run; '
                                'chmod 755 /tmp/startup-run; LD_LIBRARY_PATH=/inputs /tmp/startup-run "$@"',
                                expected, arguments)
                assert contains in output, (image.name, output)
                if exact is not None:
                    assert output == exact, (image.name, output)
                outputs.append(output)
                executions += 1
            assert all(output == outputs[0] for output in outputs), outputs

        def c_object(name, source):
            path = root / (name + '.c')
            path.write_text(source, encoding='ascii')
            obj = path.with_suffix('.o')
            # Keep startup fixtures independent of unwind-table coverage.
            run([clang, '--target=' + target, '-fno-stack-protector', '-fno-builtin',
                 '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '-fno-addrsig',
                 '-c', path, '-o', obj])
            return obj

        # libc must own argv/envp setup and the atexit path, a syscall exit would lose this text.
        probe = c_object('contract', '''
extern long write(int, const void *, unsigned long);
extern char *getenv(const char *);
extern int __cxa_atexit(void (*)(void *), void *, void *);
static void cleanup(void *unused) { write(1, "exit\\n", 5); }
int main(int argc, char **argv, char **envp) {
    if (argc != 3 || argv[3] || !envp || !*envp) return 1;
    if (argv[1][0] || argv[2][0] != 'x' || argv[2][1]) return 2;
    char *value = getenv("WHITE_STARTUP_CHECK");
    if (!value || value[0] != 'y' || value[1]) return 3;
    if (__cxa_atexit(cleanup, 0, 0)) return 4;
    write(1, "PASS: libc entry\\n", 17);
    return 42;
}
''')
        images = link('contract', [probe])
        # Environment reaches libc without going through the White String adapter.
        for image in images:
            result = docker('cp /inputs/' + image.name + ' /tmp/contract; chmod 755 /tmp/contract; '
                            'WHITE_STARTUP_CHECK=y LD_LIBRARY_PATH=/inputs /tmp/contract "" x', 42)
            assert result == b'PASS: libc entry\nexit\n', result
            executions += 1

        # Inspect SP before main's prologue, the call ABI differs between x64 and ARM.
        assembly = root / 'alignment.s'
        aligned_main = '.globl main\n.text\nmain:\nmov %rsp,%rax\nand $15,%eax\n' \
                       'cmp $8,%eax\njne bad\nmov $42,%eax\nret\nbad: mov $1,%eax\nret\n'
        if arm:
            aligned_main = '.globl main\n.text\nmain:\nmov x9,sp\nand x9,x9,#15\n' \
                           'cbnz x9,bad\nmov w0,#42\nret\nbad: mov w0,#1\nret\n'
        assembly.write_text(aligned_main, encoding='ascii')
        aligned = assembly.with_suffix('.o')
        run([clang, '--target=' + target, '-c', assembly, '-o', aligned])
        execute(link('alignment', [aligned]), 42, contains=b'')

        # The entry callback belongs to ld.so, preserving it runs DSO finalizers.
        library_c = root / 'lifecycle.c'
        library_c.write_text('extern long write(int,const void*,unsigned long);\n'
                             '__attribute__((constructor)) static void begin(void){write(1,"begin\\n",6);}\n'
                             '__attribute__((destructor)) static void end(void){write(1,"end\\n",4);}\n', encoding='ascii')
        library_o = library_c.with_suffix('.o')
        library_so = root / 'liblifecycle.so'
        run([clang, '--target=' + target, '-fPIC', '-c', library_c, '-o', library_o])
        run([linker, '-m', emulation, '-shared', library_o, '--soname=liblifecycle.so', '-o', library_so])
        leaf = c_object('leaf', 'int main(void){return 42;}')
        execute(link('lifecycle', [leaf], [library_so, *libraries]), 42, contains=b'begin', exact=b'begin\nend\n')
        executable_init = c_object('executable-init', '''
extern long write(int,const void*,unsigned long);
extern int __cxa_atexit(void (*)(void *),void *,void *);
static int state;
static void pre(int argc,char **argv,char **envp) { state=1; write(1,"pre\\n",4); }
__attribute__((section(".preinit_array"),used)) static void (*pre_entry)(int,char **,char **)=pre;
__attribute__((constructor)) static void begin(void) { if(state==1) state=2; write(1,"init\\n",5); }
__attribute__((destructor)) static void end(void) { write(1,"fini\\n",5); }
static void cleanup(void *unused) { write(1,"exit\\n",5); }
int main(void) {
    if(state!=2 || __cxa_atexit(cleanup,0,0)) return 1;
    write(1,"main\\n",5);
    return 42;
}
''')
        execute(link('executable-init', [executable_init]), 42,
                exact=b'pre\ninit\nmain\nexit\nfini\n', contains=b'main')
        link('missing-libc', [leaf], [], error='Undefined ELF symbol')
        link('missing-main', [], error='Undefined ELF symbol')
        link('duplicate-start', [start, leaf], error='defined more than once')
        old_libc = c_object('old-libc', 'int __libc_start_main(void){return 0;}')
        old_map = root / 'old.map'
        old_version = 'GLIBC_2.17' if arm else 'GLIBC_2.2.5'
        old_map.write_text(old_version + ' { global: __libc_start_main; };', encoding='ascii')
        old_so = root / 'libold.so'
        run([linker, '-m', emulation, '-shared', old_libc, '--soname=libold.so',
             '--version-script=' + str(old_map), '-o', old_so])
        link('old-entry-version', [leaf], [old_so], error='Undefined ELF symbol')

        # A broken provider that returns must hit the final trap, never adjacent data.
        returning_map = root / 'returning.map'
        returning_map.write_text('GLIBC_2.34 { global: __libc_start_main; };', encoding='ascii')
        returning_so = root / 'libreturning.so'
        run([linker, '-m', emulation, '-shared', old_libc, '--soname=libreturning.so',
             '--version-script=' + str(returning_map), '-o', returning_so])
        returning = root / 'returning'
        assert 'PASS:' in run([helper, *helper_args, returning, interpreter, leaf, '--shared',
                               returning_so, *libraries], local=True)
        docker('ulimit -c 0; cp /inputs/returning /tmp/returning; chmod 755 /tmp/returning; '
               'LD_LIBRARY_PATH=/inputs /tmp/returning', 133 if arm else 132)
        checks += 1
        executions += 1

        cases = [
            'tests/integration/os/test_process_args.wl',
            'tests/integration/os/test_main_callable.wl',
            'tests/integration/os/test_optional_env.wl',
            'tests/integration/os/test_binary_file.wl',
            'tests/integration/os/test_file_eof.wl',
            'tests/integration/os/test_buffered_file_write.wl',
            'tests/integration/os/test_process_run.wl',
            'tests/language/memory/test_arc_lifecycle.wl',
            'tests/language/memory/test_json_lifetime.wl',
            'tests/language/memory/test_union_arc.wl',
            'tests/language/types/test_typed_dict.wl',
            'tests/language/types/test_wide_casts.wl',
            'tests/language/types/test_union_values.wl',
        ]
        for i, source in enumerate(cases):
            obj = root / ('white-' + str(i) + '.o')
            run([compiler, repo / source, '--backend=machine', '--target=' + target,
                 opt, '-c', '-o', obj], local=True)
            images = link('white-' + str(i), [obj])
            execute(images)
            print('checked', source, opt, flush=True)
            if source.endswith('test_process_args.wl'):
                execute(images, arguments=('hello world', '你好'))
                execute(images, arguments=('', 'hello world', '你好', 'quote" slash\\ tail'))
                for image in images:
                    message = docker('cp /inputs/' + image.name + ' /tmp/invalid-args; chmod 755 /tmp/invalid-args; '
                                     '/tmp/invalid-args "$(printf \'\\377\')" 2>&1', 127)
                    assert b'Invalid UTF-8 process argument' in message and b'PASS:' not in message, message
                    executions += 1

        # The native helper itself is now White-linked, it writes another White executable.
        native_obj = root / 'native-helper.o'
        run([compiler, helper_source, '--backend=machine', '--target=' + target,
             opt, '-c', '-o', native_obj], local=True)
        link('native-helper', [native_obj])
        mode = '--aarch64 ' if arm else ''
        docker('cp /inputs/native-helper /tmp/native-helper; chmod 755 /tmp/native-helper; '
               f'/tmp/native-helper {mode}/inputs/native-leaf {interpreter} /inputs/leaf.o '
               '--shared /inputs/libc.so.6 /inputs/libm.so.6')
        native_leaf = root / 'native-leaf'
        # Compare the same input on both hosts, independent of a native toolchain.
        host_leaf, *_ = link('host-leaf', [leaf])
        assert native_leaf.read_bytes() == host_leaf.read_bytes()
        execute((native_leaf, host_leaf), 42, contains=b'')
        checks += 1

        if bootstrap:
            first_obj = root / 'wlc-1.o'
            run([compiler, repo / 'src/wlc.wl', '--backend=machine', '--target=' + target,
                 '-Oz', '-c', '-o', first_obj], local=True, timeout=120)
            link('wlc-1', [first_obj])
            for generation in (1, 2):
                docker('cp /inputs/wlc-' + str(generation) + ' /tmp/wlc; chmod 755 /tmp/wlc; cd /repo; '
                       'WL_PATH=/repo PATH= /tmp/wlc src/wlc.wl --backend=machine -Oz -c '
                       '-o /inputs/wlc-' + str(generation + 1) + '.o', source=True)
                link('wlc-' + str(generation + 1), [root / ('wlc-' + str(generation + 1) + '.o')])
                print('Linux native bootstrap generation', generation + 1, flush=True)
            assert (root / 'wlc-2.o').read_bytes() == (root / 'wlc-3.o').read_bytes()
            assert (root / 'wlc-2').read_bytes() == (root / 'wlc-3').read_bytes()
            checks += 1
            final = (root / 'wlc-3').read_bytes()
            print('PASS: White-linked Linux WLC fixed point', len(final), hashlib.sha256(final).hexdigest(), flush=True)

    print(f'PASS: {checks} startup checks, {executions} Linux executions ({target}, {opt})')


if __name__ == '__main__':
    target = next((arg.split('=', 1)[1] for arg in sys.argv[5:] if arg.startswith('--target=')),
                  'x86_64-unknown-linux-gnu')
    check_startup(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3],
                  sys.argv[4] if len(sys.argv) > 4 else '-O0', '--bootstrap' in sys.argv[5:], target)
