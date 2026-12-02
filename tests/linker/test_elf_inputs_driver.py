"""Check ELF file discovery without flattening archive groups or optional DSOs."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def check_inputs(compiler, clang, x64_image, arm_image, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    suffix = '.exe' if os.name == 'nt' else ''
    linker = clang.with_name('ld.lld' + suffix)
    archiver = clang.with_name('llvm-ar' + suffix)
    source = repo / 'tests/linker/test_elf_inputs.wl'
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-inputs-') as temporary:
        root = Path(temporary)
        env = os.environ.copy()
        env.update(WL_PATH=str(repo), PATH='', TEMP=str(root), TMP=str(root))

        def run(args, local=False, success=True, timeout=90, cwd=None):
            child = subprocess.run(list(map(str, args)), cwd=repo if cwd is None else cwd, env=env if local else None,
                                   capture_output=True, timeout=timeout)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        def docker(image, platform, script, arguments=()):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs',
                                    '--entrypoint', '/bin/sh', image, '-ec', script, 'inputs-test', *arguments],
                                   capture_output=True, timeout=180)
            assert child.returncode == 0, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout.decode('utf-8', errors='replace')

        helper = root / ('inputs' + suffix)
        flags = ['--linker=white'] if os.name == 'nt' else []
        run([compiler, source, '--backend=machine', *flags, opt, '-o', helper], local=True)
        assert 'PASS:' in run([helper], local=True)

        def discover(args, expected=None, error='', cwd=None):
            nonlocal checks
            message = run([helper, *args], local=True, success=not error, cwd=cwd)
            assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
            if error:
                assert error in message and 'INPUT:' not in message, message
                rows = []
            else:
                assert 'PASS:' in message, message
                rows = [line.split(' ', 3)[1:] for line in message.splitlines() if line.startswith('INPUT: ')]
                rows = [(kind, needed, Path(path).as_posix()) for kind, needed, path in rows]
                if expected is not None:
                    assert rows == [(k, n, Path(p).as_posix()) for k, n, p in expected], (rows, expected)
            checks += 1
            return rows

        def obj(name, target='x86_64-unknown-linux-gnu'):
            c = root / (name + '.c')
            c.write_text('int provider(void) { return 42; }\n', encoding='ascii')
            output = root / (name + '.o')
            run([clang, '--target=' + target, '-fPIC', '-fno-addrsig', '-c', c, '-o', output])
            return output

        ordinary = obj('ordinary')
        arm = obj('arm', 'aarch64-unknown-linux-gnu')
        first = root / 'first'
        second = root / 'second'
        first.mkdir()
        second.mkdir()
        archive = first / 'libchoice.a'
        run([archiver, 'rcs', archive, ordinary])
        shared = second / 'libchoice.so'
        run([linker, '-m', 'elf_x86_64', '-shared', '--hash-style=both', '-soname', shared.name,
             ordinary, '-o', shared])
        discover(['-L', first, '-L', second, '-lchoice'], [('archive', 'false', archive)])
        shutil.copyfile(shared, first / shared.name)
        discover(['-L', first, '-L', second, '-lchoice'], [('shared', 'false', first / shared.name)])
        exact = first / 'libchoice.so.7'
        shutil.copyfile(shared, exact)
        discover(['-L', first, '-l:libchoice.so.7'], [('shared', 'false', exact)])
        discover(['-L', first, '-l:libchoice.a'], [('archive', 'false', archive)])
        discover(['-lchoice'], error='Could not find ELF library')
        discover(['-L', first, '-l../choice'], error='must not contain a path')
        discover([ordinary, ordinary], [('object', 'false', ordinary)] * 2)
        discover([arm], error='different target machine')
        discover(['--aarch64', arm], [('object', 'false', arm)])
        discover(['--aarch64', shared], error='different target machine')

        odd = root / '非标准 名称.data'
        shutil.copyfile(ordinary, odd)
        script = root / 'ordered.so'
        script.write_text(f'GROUP ("{odd.name}" AS_NEEDED("{shared.as_posix()}") '
                          f'"{archive.as_posix()}") INPUT ("{ordinary.name}")', encoding='utf-8')
        discover([script], [('begin', 'false', script), ('object', 'false', odd),
                           ('shared', 'true', shared), ('archive', 'false', archive),
                           ('end', 'false', script), ('object', 'false', ordinary)])
        outer = root / 'outer.so'
        outer.write_text('INPUT (AS_NEEDED(ordered.so) ordinary.o)', encoding='ascii')
        nested = discover([outer])
        assert [row[1] for row in nested] == ['true'] * 6 + ['false'], nested

        (first / shared.name).write_text('SECTIONS {}', encoding='ascii')
        discover(['-L', first, '-L', second, '-lchoice'], error='Unsupported ELF input script command')
        (first / shared.name).write_bytes(b'\x7fELFbroken')
        discover(['-L', first, '-L', second, '-lchoice'], error='Truncated ELF identification')
        for name, text, error in [
            ('bad-comment', b'/* not closed', 'Unterminated ELF script comment'),
            ('bad-nul', b'/*\0*/ INPUT(ordinary.o)', 'NUL byte'),
            ('bad-utf8', b'INPUT(\xff)', 'UTF-8 script'),
            ('bad-quote', b'INPUT("ordinary.o)', 'Unterminated ELF script filename'),
            ('bad-target', b'OUTPUT_FORMAT(elf64-littleaarch64) INPUT(ordinary.o)', 'does not match'),
            ('bad-command', b'SEARCH_DIR(/usr/lib) INPUT(ordinary.o)', 'Unsupported ELF input script command'),
        ]:
            path = root / (name + '.so')
            path.write_bytes(text)
            discover([path], error=error)
        cycle = root / 'cycle.so'
        (root / 'sub').mkdir()
        local = root / 'sub/ordinary.o'
        shutil.copyfile(shared, local)
        relative = root / 'sub/relative.so'
        relative.write_text('INPUT (ordinary.o)', encoding='ascii')
        discover([relative], [('shared', 'false', local)], cwd=root)
        local.unlink()
        discover([relative], [('object', 'false', 'ordinary.o')], cwd=root)
        fallback = first / 'only-in-search.o'
        shutil.copyfile(ordinary, fallback)
        relative.write_text('INPUT (only-in-search.o)', encoding='ascii')
        discover(['-L', first, relative], [('object', 'false', fallback)], cwd=root)
        cycle.write_text(f'INPUT ("{cycle.as_posix()}")', encoding='ascii')
        discover([cycle], error='script cycle')
        cycle.write_text('INPUT (sub/../cycle.so)', encoding='ascii')
        # Windows may hit its native path limit before 64 expanding aliases.
        discover([cycle], error='LinkError:')
        deep = root / 'deep.so'
        deep.write_text('INPUT(' + 'AS_NEEDED(' * 66 + 'ordinary.o' + ')' * 67 + ')', encoding='ascii')
        discover([deep], error='nesting exceeds')
        huge = root / 'huge.so'
        huge.write_bytes(b' ' * (1048576 + 1))
        discover([huge], error='exceeds 1 MiB')
        huge.write_text('INPUT(' + 'ordinary.o ' * 16385 + ')', encoding='ascii')
        discover([huge], error='Too many ELF script tokens')

        sysroot = root / 'sysroot'
        lib = sysroot / 'usr/lib/x86_64-linux-gnu'
        lib.mkdir(parents=True)
        shutil.copyfile(ordinary, lib / 'system.o')
        shutil.copyfile(shared, lib / 'libsystem.so')
        system_script = lib / 'libscript.so'
        system_script.write_text('INPUT(/usr/lib/x86_64-linux-gnu/system.o)', encoding='ascii')
        discover(['--sysroot', sysroot, '-lscript'], [('object', 'false', lib / 'system.o')])
        discover(['--sysroot', sysroot, '=/usr/lib/x86_64-linux-gnu/system.o'],
                 [('object', 'false', lib / 'system.o')])
        discover(['--sysroot', sysroot, '$SYSROOT/usr/lib/x86_64-linux-gnu/system.o'],
                 [('object', 'false', lib / 'system.o')])
        discover(['--sysroot', sysroot, '-L', '=/usr/lib/x86_64-linux-gnu', '-lsystem'],
                 [('shared', 'false', lib / 'libsystem.so')])
        discover(['--sysroot', sysroot, '-L', second, '-lchoice'], [('shared', 'false', shared)])
        outside = root / 'outside.so'
        outside.write_text(f'INPUT("{ordinary.as_posix()}")', encoding='ascii')
        discover(['--sysroot', sysroot, outside], [('object', 'false', ordinary)])
        discover(['--sysroot', sysroot, ordinary], [('object', 'false', ordinary)])
        discover(['--sysroot', 'relative', ordinary], error='absolute host path')
        discover(['=/lib/anything'], error='requires a sysroot')

        # Use each platform's actual libc/libm scripts and native filesystem rules.
        for label, target, image, platform, arch in [
            ('x64', 'x86_64-unknown-linux-gnu', x64_image, 'linux/amd64', 'x86_64-linux-gnu'),
            ('arm64', 'aarch64-unknown-linux-gnu', arm_image, 'linux/arm64', 'aarch64-linux-gnu'),
        ]:
            target_root = root / label
            target_root.mkdir()
            docker(image, platform, f'mkdir -p /inputs/{label}/usr/lib/{arch} /inputs/{label}/lib/{arch}; '
                   f'cp /usr/lib/{arch}/libc.so /usr/lib/{arch}/libm.so /usr/lib/{arch}/libc_nonshared.a '
                   f'/inputs/{label}/usr/lib/{arch}/; '
                   f'cp /lib/{arch}/libc.so.6 /lib/{arch}/libm.so.6 /inputs/{label}/lib/{arch}/; '
                   f'if test -f /lib/{arch}/libmvec.so.1; then cp /lib/{arch}/libmvec.so.1 /inputs/{label}/lib/{arch}/; fi; '
                   + (f'mkdir /inputs/{label}/lib64; cp /lib64/ld-linux-x86-64.so.2 /inputs/{label}/lib64/'
                    if label == 'x64' else f'cp /lib/ld-linux-aarch64.so.1 /inputs/{label}/lib/'))
            args = ['--aarch64'] if label == 'arm64' else []
            rows = discover([*args, '--sysroot', target_root, '-lc', '-lm'])
            kinds = ['begin', 'shared', 'archive', 'shared', 'end']
            needed = ['false', 'false', 'false', 'true', 'false']
            if (target_root / f'usr/lib/{arch}/libm.so').read_bytes().startswith(b'\x7fELF'):
                kinds += ['shared']
                needed += ['false']
            else:
                kinds += ['begin', 'shared', 'shared', 'end']
                needed += ['false', 'false', 'true', 'false']
            assert [row[0] for row in rows] == kinds, rows
            assert [row[1] for row in rows] == needed, rows
            native_obj = root / (label + '-helper.o')
            run([compiler, source, '--backend=machine', '--target=' + target, opt, '-c', '-o', native_obj], local=True)
            output = docker(image, platform,
                            f'clang /inputs/{native_obj.name} -lm -o /inputs/{label}-helper; '
                            f'cp /inputs/{label}-helper /tmp/elf-inputs; chmod 755 /tmp/elf-inputs; '
                            f'/tmp/elf-inputs; /tmp/elf-inputs {"--aarch64 " if args else ""}'
                            f'--sysroot /inputs/{label} -lc -lm')
            native_rows = [line.split(' ', 3)[1:] for line in output.splitlines() if line.startswith('INPUT: ')]
            assert [(k, n, p.replace('/inputs/', root.as_posix() + '/', 1)) for k, n, p in native_rows] == rows
            assert output.count('PASS:') == 2, output
            checks += 1
            # A link/.. component follows the symlink before climbing to its parent.
            # Collapsing it in -L or in the script origin would open the decoy instead.
            output = docker(image, platform,
                            f'cp /inputs/{label}-helper /tmp/elf-inputs; chmod 755 /tmp/elf-inputs; '
                            'mkdir -p /tmp/elf-paths/real/sub /tmp/elf-paths/decoy; '
                            'ln -s /tmp/elf-paths/real/sub /tmp/elf-paths/decoy/link; '
                            f'cp /inputs/{label}/lib/{arch}/libc.so.6 /tmp/elf-paths/real/libprobe.so; '
                            'printf "INPUT (libprobe.so)" > /tmp/elf-paths/real/script.so; '
                            'printf "UNSUPPORTED" > /tmp/elf-paths/decoy/libprobe.so; '
                            f'/tmp/elf-inputs {"--aarch64 " if args else ""}'
                            '-L /tmp/elf-paths/decoy/link/.. -lprobe; '
                            f'/tmp/elf-inputs {"--aarch64 " if args else ""}'
                            '/tmp/elf-paths/decoy/link/../script.so')
            assert output.count('PASS:') == 2 and output.count('INPUT: shared false') == 2, output
            checks += 1
            print('PASS: real scripts and native input discovery', label, opt, flush=True)

    print(f'PASS: {checks} ELF input discovery checks ({opt})')


if __name__ == '__main__':
    check_inputs(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3], sys.argv[4],
                 sys.argv[5] if len(sys.argv) > 5 else '-O0')
