"""Link bundled-standard-library programs without target libraries on the build host."""
import hashlib
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile


def check_system(compiler, image, target, opt='-O2', bootstrap=False):
    repo = Path(__file__).resolve().parents[2]
    arm = target == 'aarch64-unknown-linux-gnu'
    assert arm or target == 'x86_64-unknown-linux-gnu', target
    machine = 183 if arm else 62
    platform = 'linux/arm64' if arm else 'linux/amd64'
    libdir = 'aarch64-linux-gnu' if arm else 'x86_64-linux-gnu'
    baseline = 'GLIBC_2.17' if arm else 'GLIBC_2.2.5'
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-system-imports-') as temporary:
        root = Path(temporary)
        env = os.environ.copy()
        env.update(WL_PATH=str(repo), PATH='', TEMP=str(root), TMP=str(root))

        def local(args, success=True, timeout=150):
            child = subprocess.run(list(map(str, args)), cwd=root, env=env, capture_output=True, timeout=timeout)
            text = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, text[:8000])
            return text

        def docker(script, expected=0):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs',
                                    '--mount', f'type=bind,source={repo},target=/repo,readonly',
                                    '--entrypoint', '/bin/sh', image, '-ec', script],
                                   capture_output=True, timeout=600 if arm else 240)
            text = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert child.returncode == expected, (script, child.returncode, text[:8000])
            return text

        flags = ['--backend=machine', '--linker=white', '--target=' + target, opt]

        def build(source, output, extra=(), success=True):
            return local([compiler, source, *flags, *extra, '-o', output], success)

        def execute(output):
            raw = output.read_bytes()
            assert struct.unpack_from('<HH', raw, 16) == (2, machine)
            return docker(f'cp /inputs/{output.name} /tmp/program; chmod 755 /tmp/program; '
                          'cd /inputs; timeout 60 /tmp/program')

        # No SDK is extracted or mounted. These misleading files must not be used implicitly.
        (root / 'libc.so').write_bytes(b'not an ELF library')
        (root / 'libm.so').write_bytes(b'not an ELF library')
        sources = [
            'tests/language/basics/test_print_bytes.wl', 'tests/language/control/test_variadic.wl',
            'tests/language/types/test_wide_division.wl', 'tests/language/types/test_wide_casts.wl',
            'tests/language/types/test_typed_dict.wl', 'tests/language/types/test_union_values.wl',
            'tests/language/memory/test_arc_lifecycle.wl', 'tests/language/memory/test_json_lifetime.wl',
            'tests/integration/os/test_binary_file.wl', 'tests/integration/os/test_file_eof.wl',
            'tests/integration/os/test_buffered_file_write.wl', 'tests/integration/os/test_optional_env.wl',
            'tests/integration/os/test_process_args.wl', 'tests/integration/os/test_process_run.wl',
        ]
        for index, source in enumerate(sources):
            output = root / f'program-{index}'
            build(repo / source, output)
            text = execute(output)
            assert 'PASS:' in text, (source, text)
            checks += 1

        files = root / 'output-files'
        build(repo / 'tests/fixtures/linker/output_files.wl', files)
        assert 'PASS:' in docker('cp /inputs/output-files /tmp/output-files; chmod 755 /tmp/output-files; '
                                 'mkdir /inputs/file-cases; /tmp/output-files /inputs/file-cases; '
                                 'test -z "$(ls -A /inputs/file-cases)"')
        checks += 1

        # Compare declared versions with actual target exports, independently of White's decoder.
        helper = root / 'describe'
        build(repo / 'tests/linker/test_elf_system.wl', helper)
        text = execute(helper)
        declarations = re.findall(r'^IMPORT: (\d+) (\S+) (\S+)$', text, re.M)
        names = {name: version for arch, name, version in declarations if int(arch) == machine}
        posix = (repo / 'std/internal/platform/posix.wl').read_text(encoding='utf-8')
        required = set(re.findall(r'^extern func (\w+)\(', posix, re.M)) - {'__error'}
        assert set(names) == required | {'chmod', '__cxa_finalize', '__libc_start_main'}, names
        symbols = docker(f'readelf --dyn-syms --wide /lib/{libdir}/libc.so.6')
        for name, version in names.items():
            assert version == ('GLIBC_2.34' if name == '__libc_start_main' else baseline)
            assert re.search(r'FUNC\s+(?:GLOBAL|WEAK)\s+DEFAULT\s+\d+\s+' +
                             re.escape(name + '@@' + version) + r'(?:\s|$)', symbols), (name, version)
        checks += 1

        # The real loader sees only libc, no accidental libm or absolute build-host dependency.
        dynamic = docker('readelf -d /inputs/program-0; readelf --version-info /inputs/program-0')
        needed = re.findall(r'\(NEEDED\).*?\[(.*?)\]', dynamic)
        assert needed == ['libc.so.6'], dynamic
        assert 'GLIBC_2.34' in dynamic and baseline in dynamic, dynamic
        checks += 1

        library = root / 'libtest_lib_export.so'
        build(repo / 'tests/integration/ffi/test_lib_export.wl', library, ['--shared'])
        assert 'PASS:' in docker('clang /repo/tests/integration/ffi/test_dll_host.c /inputs/libtest_lib_export.so '
                                '-o /tmp/c-host; LD_LIBRARY_PATH=/inputs /tmp/c-host')
        host = root / 'white-host'
        build(repo / 'tests/integration/ffi/test_dll_host.wl', host, [library])
        assert 'PASS:' in docker('cp /inputs/white-host /tmp/white-host; chmod 755 /tmp/white-host; '
                                'LD_LIBRARY_PATH=/inputs /tmp/white-host')
        checks += 2

        source = root / 'leaf.wl'
        source.write_text('func main() -> Int { print("PASS: no-toolchain leaf"); return 0; }\n', encoding='ascii')
        output = root / 'preserved'
        output.write_bytes(b'previous output')
        (root / 'empty-root').mkdir()
        for extra in (['-L', root], ['--sysroot', root / 'empty-root']):
            text = build(source, output, extra, False)
            assert 'LinkError:' in text and 'InternalCompilerError' not in text, text
            assert output.read_bytes() == b'previous output'
            checks += 1
        unknown = root / 'unknown.wl'
        unknown.write_text('extern func white_missing_system_import() -> Int from "C";\n'
                           'func main() -> Int { return white_missing_system_import(); }\n', encoding='ascii')
        text = build(unknown, output, success=False)
        assert 'Undefined ELF symbol' in text and 'InternalCompilerError' not in text, text
        assert output.read_bytes() == b'previous output'
        checks += 1

        native = root / 'wlc-1'
        print('building SDK-free native driver', target, opt, flush=True)
        build(repo / 'src/wlc.wl', native)
        text = docker('cp /inputs/wlc-1 /tmp/wlc; chmod 755 /tmp/wlc; cd /repo; '
                      'WL_PATH=/repo PATH= /tmp/wlc /inputs/leaf.wl --backend=machine --linker=white '
                      f'{opt} -o /inputs/native-leaf; chmod 755 /inputs/native-leaf; /inputs/native-leaf')
        assert 'PASS:' in text, text
        checks += 1
        if os.name == 'nt':
            docker('cp /inputs/wlc-1 /tmp/wlc; chmod 755 /tmp/wlc; cd /repo; '
                   'WL_PATH=/repo PATH= /tmp/wlc /inputs/leaf.wl --backend=machine '
                   '--linker=white --target=x86_64-pc-windows-msvc '
                   f'{opt} -o /inputs/windows-leaf.exe')
            assert 'PASS:' in local([root / 'windows-leaf.exe'])
            checks += 1
        if bootstrap:
            docker('chmod 755 /inputs/wlc-1')
            for generation in (1, 2):
                print('starting SDK-free native generation', generation + 1, target, flush=True)
                docker('cd /repo; '
                       f'WL_PATH=/repo PATH= /inputs/wlc-{generation} src/wlc.wl --backend=machine '
                       f'--linker=white {opt} -o /inputs/wlc-{generation+1}')
                docker(f'chmod 755 /inputs/wlc-{generation+1}')
            second = (root / 'wlc-2').read_bytes()
            third = (root / 'wlc-3').read_bytes()
            assert second == third
            print('PASS: SDK-free fixed point', target, len(third), hashlib.sha256(third).hexdigest(), flush=True)
            checks += 1
        assert not list(root.glob('wlc_tmp_*')), list(root.iterdir())
    print(f'PASS: SDK-free White linker ({checks} checks, {target}, {opt})')


if __name__ == '__main__':
    check_system(Path(sys.argv[1]).resolve(), sys.argv[2], sys.argv[3],
                 sys.argv[4] if len(sys.argv) > 4 else '-O2', '--bootstrap' in sys.argv[5:])
