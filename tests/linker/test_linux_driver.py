"""Exercise Linux White linking, target-library isolation and native bootstrap."""
import hashlib
import os
from pathlib import Path
import subprocess
import struct
import sys
import tempfile


def check_driver(compiler, image, opt='-O2', bootstrap=False, target='x86_64-unknown-linux-gnu'):
    repo = Path(__file__).resolve().parents[2]
    arm = target == 'aarch64-unknown-linux-gnu'
    assert arm or target == 'x86_64-unknown-linux-gnu', target
    machine = 183 if arm else 62
    platform = 'linux/arm64' if arm else 'linux/amd64'
    libdir = 'aarch64-linux-gnu' if arm else 'x86_64-linux-gnu'
    interpreter = '/lib/ld-linux-aarch64.so.1' if arm else '/lib64/ld-linux-x86-64.so.2'
    other_target = 'x86_64-unknown-linux-gnu' if arm else 'aarch64-unknown-linux-gnu'
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-linux-driver-') as temporary:
        root = Path(temporary)
        env = os.environ.copy()
        env.update(WL_PATH=str(repo), TEMP=str(root), TMP=str(root), PATH='')

        def local(args, success=True):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env, capture_output=True, timeout=150)
            text = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, text[:8000])
            return text

        def docker(script, arguments=(), expected=0):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs',
                                    '--mount', f'type=bind,source={repo},target=/repo,readonly',
                                    '--entrypoint', '/bin/sh', image, '-ec', script, 'driver-test', *arguments],
                                   capture_output=True, timeout=600 if arm else 240)
            text = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert child.returncode == expected, (script, child.returncode, text[:8000])
            return text

        # Keep the real GNU input scripts, including their AS_NEEDED groups and root-relative paths.
        vector_math = '' if arm else f'/lib/{libdir}/libmvec.so.1 '
        docker(f'mkdir -p /inputs/sysroot/lib/{libdir} /inputs/sysroot/usr/lib/{libdir} '
               '/inputs/sysroot/lib64; '
               f'cp -L /lib/{libdir}/libc.so.6 /lib/{libdir}/libm.so.6 '
               f'{vector_math}/inputs/sysroot/lib/{libdir}/; '
               f'cp -L /usr/lib/{libdir}/libc.so /usr/lib/{libdir}/libm.so '
               f'/usr/lib/{libdir}/libc_nonshared.a /inputs/sysroot/usr/lib/{libdir}/; '
               f'cp -L {interpreter} /inputs/sysroot{interpreter}')

        flags = ['--backend=machine', '--linker=white', '--target=' + target,
                 '--sysroot', root / 'sysroot', opt]

        def build(source, output, extra=(), success=True):
            return local([compiler, source, *flags, *extra, '-o', output], success)

        def execute(output, args=(), expected=0):
            raw = output.read_bytes()
            assert struct.unpack_from('<HH', raw, 16) == (2, machine)
            phoff = struct.unpack_from('<Q', raw, 32)[0]
            phnum = struct.unpack_from('<H', raw, 56)[0]
            headers = [struct.unpack_from('<IIQQQQQQ', raw, phoff + i * 56) for i in range(phnum)]
            interp = [p for p in headers if p[0] == 3]
            assert len(interp) == 1
            assert raw[interp[0][2]:interp[0][2]+interp[0][5]] == interpreter.encode() + b'\0'
            text = docker(f'cp /inputs/{output.name} /tmp/white-run; chmod 755 /tmp/white-run; '
                          'cd /inputs; LD_LIBRARY_PATH=/inputs /tmp/white-run "$@"', args, expected)
            assert 'PASS:' in text, (output, text)
            return text

        sources = [
            'tests/integration/os/test_process_args.wl', 'tests/integration/os/test_main_callable.wl',
            'tests/integration/os/test_optional_env.wl', 'tests/integration/os/test_binary_file.wl',
            'tests/integration/os/test_file_eof.wl', 'tests/integration/os/test_buffered_file_write.wl',
            'tests/integration/os/test_process_run.wl', 'tests/language/memory/test_arc_lifecycle.wl',
            'tests/language/memory/test_json_lifetime.wl', 'tests/language/memory/test_union_arc.wl',
            'tests/language/types/test_typed_dict.wl', 'tests/language/types/test_wide_casts.wl',
            'tests/language/types/test_union_values.wl', 'tests/language/types/test_wide_division.wl',
            'tests/language/basics/test_print_bytes.wl',
        ]
        for index, source in enumerate(sources):
            output = root / f'program-{index}'
            assert 'Build success:' in build(repo / source, output)
            text = execute(output)
            if source.endswith('test_print_bytes.wl'):
                assert 'scalar: 0 127 128 255 255\n' in text, text
                assert 'table:' + ''.join(f'{value},' for value in range(256)) + '\n' in text, text
            checks += 1
        execute(root / 'program-0', ('', 'hello world', '你好', 'quote" slash\\ tail'))

        # White source exports and a first-class function must still bind through ELF PIC.
        library = root / 'libwhitepic.so'
        build(repo / 'tests/linker/fixtures/elf_white_pic.wl', library, ['--shared'])
        (root / 'pic_host.c').write_text('''
#include <dlfcn.h>
#include <stdio.h>
int white_state=7;
int white_add(int x){return x+10;}
int main(void){
    for(int i=0;i<2;i++){
        void *p=dlopen("/inputs/libwhitepic.so",RTLD_NOW);
        if(!p){puts(dlerror());return 1;}
        int (*read)(void)=dlsym(p,"white_read");
        void *(*addr)(void)=dlsym(p,"white_address");
        int (*call)(int)=dlsym(p,"white_call");
        int (*value)(int)=dlsym(p,"white_function_value");
        if(!read||!addr||!call||!value||read()!=7||addr()!=&white_state||call(5)!=15||value(5)!=15)return 2;
        if(dlclose(p))return 3;
    }
    puts("PASS: White driver PIC");return 0;
}
''', encoding='ascii')
        assert 'PASS:' in docker('clang /inputs/pic_host.c -rdynamic -ldl -o /tmp/pic-host; /tmp/pic-host')
        checks += 1

        library = root / 'libtest_lib_export.so'
        build(repo / 'tests/integration/ffi/test_lib_export.wl', library, ['--shared'])
        raw = library.read_bytes()
        assert struct.unpack_from('<HH', raw, 16) == (3, machine)
        section_at = struct.unpack_from('<Q', raw, 40)[0]
        count = struct.unpack_from('<H', raw, 60)[0]
        assert section_at and count and struct.unpack_from('<H', raw, 58)[0] == 64
        sections = [struct.unpack_from('<IIQQQQIIQQ', raw, section_at+i*64) for i in range(count)]
        spans = sorted((s[4], s[4]+s[5]) for s in sections if s[1] != 8 and s[5])
        assert all(spans[i][1] <= spans[i+1][0] for i in range(len(spans)-1)), spans
        assert all(s[4]+s[5] <= len(raw) for s in sections if s[1] != 8)
        assert all(not s[8] or s[3] % s[8] == 0 for s in sections if s[2] & 2)
        dynamic = [s for s in sections if s[1] == 11]
        assert len(dynamic) == 1 and dynamic[0][9] == 24 and dynamic[0][7] == 1
        symtab = dynamic[0]
        strings = sections[symtab[6]]
        assert strings[1] == 3
        exports = set()
        for at in range(symtab[4], symtab[4]+symtab[5], 24):
            name, info, other, section, value, size = struct.unpack_from('<IBBHQQ', raw, at)
            if section == 0:
                continue
            assert section < count or section == 65521, section
            if section < count:
                region = sections[section]
                assert region[2] & 2 and region[3] <= value <= region[3]+region[5]
            name_at = strings[4]+name
            exports.add(raw[name_at:raw.index(b'\0', name_at)])
        assert {b'add', b'factorial', b'multiply_float', b'exported_count'} <= exports
        checks += 1
        wl_host = root / 'ffi-host'
        build(repo / 'tests/integration/ffi/test_dll_host.wl', wl_host, [library])
        execute(wl_host)
        assert 'PASS:' in docker('clang /repo/tests/integration/ffi/test_dll_host.c -L/inputs -ltest_lib_export '
                                '-o /tmp/c-host; LD_LIBRARY_PATH=/inputs /tmp/c-host')
        checks += 2

        # -c writes only an object, keep-temps retains it, normal native links never spill .ll/.o to TMP.
        source = root / 'leaf.wl'
        source.write_text('func main() -> Int { print("PASS: driver leaf"); return 0; }\n', encoding='ascii')
        obj = root / 'leaf.o'
        build(source, obj, ['-c'])
        assert obj.read_bytes()[:4] == b'\x7fELF'
        assert struct.unpack_from('<HH', obj.read_bytes(), 16) == (1, machine)
        assert not list(root.glob('wlc_tmp_*')), list(root.iterdir())
        build(source, root / 'leaf', ['--keep-temps'])
        assert obj.exists() and not source.with_suffix('.ll').exists()
        checks += 2

        shared_source = root / 'nested-source.wl'
        shared_source.write_bytes((repo / 'tests/linker/fixtures/elf_white_pic.wl').read_bytes())
        assert 'Build success:' in local([compiler, shared_source, *flags, '--shared'])
        assert (root / 'libnested-source.so').read_bytes()[:4] == b'\x7fELF'
        direct = root / 'direct-libs'
        direct.mkdir()
        for lib in ('c', 'm'):
            (direct / ('lib'+lib+'.so')).write_bytes((root/'sysroot/lib'/libdir/('lib'+lib+'.so.6')).read_bytes())
        assert 'Build success:' in local([compiler, source, '--backend=machine', '--linker=white',
                                         '--target=' + target, '-L', direct, opt,
                                         '-o', root/'explicit-path'])
        execute(root/'explicit-path')
        checks += 2

        # Rejected options and bad inputs must leave an earlier successful image untouched.
        output = root / 'leaf'
        before = output.read_bytes()
        broken = root / 'broken.o'
        broken.write_bytes(b'broken input')
        for extra, message in [
            ([broken], 'LinkError:'), ([root / 'missing.so'], 'Could not open'),
            (['--ldflags', '-z now'], 'Error:'), (['--emit-wir'], 'Error:'),
            (['--backend=llvm'], 'Error:'), (['--target=armv7-unknown-linux-gnueabihf'], 'Error:'),
            (['--sysroot', 'relative-root'], 'absolute host path'),
        ]:
            text = build(source, output, extra, False)
            assert message in text and 'InternalCompilerError' not in text, text
            assert output.read_bytes() == before
            checks += 1

        wrong_object = root / 'wrong-machine.o'
        local([compiler, source, '--backend=machine', '--target=' + other_target, opt, '-c', '-o', wrong_object])
        text = build(source, output, [wrong_object], False)
        assert 'different target machine' in text and 'InternalCompilerError' not in text, text
        assert output.read_bytes() == before
        checks += 1

        # Build the native driver on Windows, then remove PATH in its compile/link invocations.
        native = root / 'wlc-1'
        print('building native driver', target, opt, flush=True)
        build(repo / 'src/wlc.wl', native)
        text = docker('cp /inputs/wlc-1 /tmp/wlc; chmod 755 /tmp/wlc; cd /repo; /tmp/wlc --help; '
               'WL_PATH=/repo PATH= /tmp/wlc /inputs/leaf.wl --backend=machine --linker=white '
               f'{opt} -o /inputs/native-leaf; test -x /inputs/native-leaf; /inputs/native-leaf')
        assert 'Linux x64/AArch64 machine' in text, text
        assert 'PASS:' in docker('/inputs/native-leaf')
        checks += 1

        # Default cross links use bundled imports, explicit roots must never fall back to them.
        isolated = root / 'cross-no-path'
        text = docker('cp /inputs/wlc-1 /tmp/wlc; chmod 755 /tmp/wlc; cd /repo; '
                      'WL_PATH=/repo PATH= /tmp/wlc /inputs/leaf.wl --backend=machine --linker=white '
                      f'--target={other_target} {opt} -o /inputs/cross-no-path')
        other_machine = 62 if arm else 183
        assert struct.unpack_from('<HH', isolated.read_bytes(), 16) == (2, other_machine)
        before_cross = isolated.read_bytes()
        (root / 'empty-sysroot').mkdir()
        text = docker('cp /inputs/wlc-1 /tmp/wlc; chmod 755 /tmp/wlc; cd /repo; '
                      'WL_PATH=/repo PATH= /tmp/wlc /inputs/leaf.wl '
                      '--backend=machine --linker=white --sysroot /inputs/empty-sysroot '
                      f'--target={other_target} {opt} -o /inputs/cross-no-path', expected=1)
        assert 'Could not find ELF library' in text and 'InternalCompilerError' not in text, text
        assert isolated.read_bytes() == before_cross
        checks += 2
        if bootstrap:
            for generation in (1, 2):
                print('starting native bootstrap generation', generation+1, target, flush=True)
                docker(f'cp /inputs/wlc-{generation} /tmp/wlc; chmod 755 /tmp/wlc; cd /repo; '
                       f'WL_PATH=/repo PATH= /tmp/wlc src/wlc.wl --backend=machine --linker=white {opt} '
                       f'-o /inputs/wlc-{generation+1}; test -x /inputs/wlc-{generation+1}')
                print(target, 'CLI bootstrap generation', generation+1, flush=True)
            second = (root / 'wlc-2').read_bytes()
            third = (root / 'wlc-3').read_bytes()
            assert second == third
            print('PASS: Linux CLI fixed point', len(third), hashlib.sha256(third).hexdigest(), flush=True)
            checks += 1
    print(f'PASS: Linux White linker driver ({checks} checks, {target}, {opt})')


if __name__ == '__main__':
    target = next((arg.split('=', 1)[1] for arg in sys.argv[4:] if arg.startswith('--target=')),
                  'x86_64-unknown-linux-gnu')
    check_driver(Path(sys.argv[1]).resolve(), sys.argv[2], sys.argv[3] if len(sys.argv)>3 else '-O2',
                 '--bootstrap' in sys.argv[4:], target)
