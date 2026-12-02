"""Check ordered archive extraction and DSO selection with GNU ld as the order oracle."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def check_ordered(compiler, clang, x64_image, arm_image, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    suffix = '.exe' if os.name == 'nt' else ''
    linker = clang.with_name('ld.lld' + suffix)
    archiver = clang.with_name('llvm-ar' + suffix)
    source = repo / 'tests/linker/test_elf_ordered.wl'
    checks = references = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-order-') as temporary:
        root = Path(temporary)
        env = os.environ.copy()
        env.update(WL_PATH=str(repo), PATH='', TEMP=str(root), TMP=str(root))

        def run(args, local=False, success=True):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env if local else None,
                                   capture_output=True, timeout=90)
            text = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, text[:6000])
            return text

        def docker(image, platform, script, arguments=()):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs',
                                    '--entrypoint', '/bin/sh', image, '-ec', script, 'order-test', *arguments],
                                   capture_output=True, timeout=240)
            assert child.returncode == 0, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout.decode('utf-8', errors='replace')

        helper = root / ('ordered' + suffix)
        flags = ['--linker=white'] if os.name == 'nt' else []
        run([compiler, source, '--backend=machine', *flags, opt, '-o', helper], local=True)
        assert 'PASS:' in run([helper], local=True)
        checks += 1

        for label, target, emulation, image, platform, arch in [
            ('x64', 'x86_64-unknown-linux-gnu', 'elf_x86_64', x64_image, 'linux/amd64', 'x86_64-linux-gnu'),
            ('arm64', 'aarch64-unknown-linux-gnu', 'aarch64elf', arm_image, 'linux/arm64', 'aarch64-linux-gnu'),
        ]:
            folder = root / label
            folder.mkdir()
            args = ['--aarch64'] if label == 'arm64' else []

            def obj(name, body, extra=()):
                c = folder / (name + '.c')
                output = c.with_suffix('.o')
                c.write_text(body + '\n', encoding='ascii')
                run([clang, '--target=' + target, '-fPIC', '-fno-addrsig', '-fno-unwind-tables',
                     '-fno-asynchronous-unwind-tables', *extra, '-c', c, '-o', output])
                return output

            def archive(name, members):
                output = folder / (name + '.a')
                run([archiver, 'rcs', output, *members])
                return output

            def shared(name, body, soname=None, extra=()):
                output = folder / (name + '.so')
                run([linker, '-m', emulation, '-shared', '--hash-style=both', '-soname', soname or output.name,
                     obj(name, body), *extra, '-o', output])
                return output

            def script(name, body):
                output = folder / (name + '.ld')
                output.write_text(body, encoding='ascii')
                return output

            def resolve(inputs, objects=None, libraries=None, error='', entry='main', extra=()):
                nonlocal checks
                text = run([helper, *args, '--entry', entry, *extra, *inputs], local=True, success=not error)
                assert 'RuntimeError' not in text and 'InternalCompilerError' not in text, text
                if error:
                    assert error in text and 'OBJECT:' not in text, text
                else:
                    assert 'PASS:' in text, text
                    selected = [(int(i), int(m), Path(p).name) for i, m, p in
                                re.findall(r'^OBJECT: (\d+) (-?\d+) (.+)$', text, re.M)]
                    needed = [Path(p).name for _, p in re.findall(r'^LIBRARY: (\d+) (.+)$', text, re.M)]
                    if objects is not None:
                        assert [(m, p) for _, m, p in selected] == objects, (selected, objects, text)
                    if libraries is not None:
                        assert needed == libraries, (needed, libraries, text)
                checks += 1
                return text

            main = obj('main', 'extern int answer(void); int main(void) { return answer(); }')
            answer = obj('answer', 'int answer(void) { return 42; }')
            lib = archive('answer', [answer])
            resolve([main, lib], [(-1, main.name), (0, lib.name)], [])
            resolve([lib, main], error='Undefined ELF symbol')
            grouped = script('before', 'GROUP(answer.a main.o)')
            resolve([grouped], [( -1, main.name), (0, lib.name)], [])

            a = obj('a', 'extern int b(void); int answer(void) { return b(); }')
            b = obj('b', 'extern int c(void); int b(void) { return c(); }')
            c = obj('c', 'int c(void) { return 42; }')
            left = archive('left', [a, c])
            right = archive('right', [b])
            resolve([main, left, right], error='Undefined ELF symbol')
            group = script('cycle', 'GROUP(left.a right.a)')
            resolve([main, group], [(-1, main.name), (0, left.name), (0, right.name), (1, left.name)], [])
            inner = script('inner', 'GROUP(right.a left.a)')
            outer = script('outer', 'GROUP(inner.ld main.o)')
            resolve([outer], objects=[(-1, main.name), (0, left.name), (0, right.name), (1, left.name)], libraries=[])
            weak = obj('weak', 'extern int answer(void) __attribute__((weak)); int main(void) { return answer ? answer() : 0; }')
            resolve([weak, lib], [(-1, weak.name)], [])
            opaque = folder / 'opaque.o'
            opaque.write_bytes(b'unused archive payload')
            opaque_lib = archive('opaque', [answer, opaque])
            resolve([main, opaque_lib], [(-1, main.name), (0, opaque_lib.name)], [])

            common = obj('common', 'int number; int main(void) { return number; }', ['-fcommon'])
            initialized = obj('initialized', 'int number = 42;')
            common_weak = obj('common-weak', '__attribute__((weak)) int number = 8;')
            common_other = obj('common-other', 'int number;', ['-fcommon'])
            common_lib = archive('common-lib', [common_weak, common_other, initialized])
            resolve([common, common_lib], [(-1, common.name), (2, common_lib.name)], [])
            no_override = archive('common-no-override', [common_weak, common_other])
            resolve([common, no_override], [(-1, common.name)], [])
            duplicate = archive('duplicate', [answer, obj('answer2', 'int answer(void) { return 9; }')])
            resolve([main, duplicate], [(-1, main.name), (0, duplicate.name)], [])
            stale = folder / 'stale.a'
            data = bytearray(lib.read_bytes())
            at = data.index(b'answer\0')
            data[at:at + 6] = b'absent'
            stale.write_bytes(data)
            bad_main = obj('absent', 'extern int absent(void); int main(void) { return absent(); }')
            resolve([bad_main, stale], error='directory names a symbol')
            broken = folder / 'broken.a'
            data = bytearray(lib.read_bytes())
            data[data.index(b'\x7fELF')] = 0
            broken.write_bytes(data)
            resolve([main, broken], error='Selected ELF archive member')

            wrong = folder / 'wrong-target.a'
            data = bytearray(lib.read_bytes())
            at = data.index(b'\x7fELF')
            data[at + 18:at + 20] = (183 if label == 'x64' else 62).to_bytes(2, 'little')
            wrong.write_bytes(data)
            resolve([main, wrong], error='different target machine')
            ver_answer = obj('ver-answer', 'int implementation(void) { return 42; } __asm__(".symver implementation,answer@@VER_1");')
            ver_archive = archive('ver-archive', [ver_answer])
            resolve([main, ver_archive], [(-1, main.name), (0, ver_archive.name)], [])

            dso = shared('answer', 'int answer(void) { return 42; }')
            no_refs = obj('no-refs', 'int main(void) { return 0; }')
            entry_dso = shared('entry', 'int main(void) { return 9; }')
            entry_archive = archive('entry', [no_refs])
            resolve([entry_dso, entry_archive], [(0, entry_archive.name)], [entry_dso.name])
            entry_optional = script('entry-optional', 'INPUT(AS_NEEDED(entry.so))')
            resolve([entry_optional, entry_archive], [(0, entry_archive.name)], [])
            resolve([dso, main], [(-1, main.name)], [dso.name])
            optional = script('optional', 'INPUT(AS_NEEDED(answer.so))')
            resolve([main, optional], [(-1, main.name)], [dso.name])
            resolve([optional, main], error='Undefined ELF symbol')
            resolve([no_refs, optional], [(-1, no_refs.name)], [])
            resolve([weak, optional], [(-1, weak.name)], [])
            optional_group = script('optional-group', 'GROUP(AS_NEEDED(answer.so) main.o)')
            resolve([optional_group], [(-1, main.name)], [dso.name])
            resolve([no_refs, dso], [(-1, no_refs.name)], [dso.name])
            resolve([main, answer, optional], [(-1, main.name), (-1, answer.name)], [])
            resolve([main, dso, answer], [(-1, main.name), (-1, answer.name)], [dso.name])
            resolve([optional, main, dso], [(-1, main.name)], [dso.name])

            weak_dso = shared('weak-answer', '__attribute__((weak)) int answer(void) { return 8; }')
            weak_optional = script('weak-optional', 'INPUT(AS_NEEDED(weak-answer.so))')
            resolve([main, weak_optional], [(-1, main.name)], [weak_dso.name])
            text = resolve([main, weak_dso, dso], libraries=[weak_dso.name, dso.name])
            assert re.findall(r'^IMPORT-LIBRARY: (\d+)$', text, re.M) == ['1'], text
            duplicate_soname = shared('alias', 'int other(void) { return 9; }', soname=dso.name)
            resolve([main, dso, duplicate_soname], libraries=[dso.name])

            hidden_main = obj('hidden-main', 'extern int answer(void), extra(void); int main(void) { return answer() + extra(); }')
            hidden_member = obj('hidden-member', '__attribute__((visibility("hidden"))) extern int answer(void); int extra(void) { return answer(); }')
            hidden_archive = archive('hidden', [hidden_member, answer])
            resolve([hidden_main, dso, hidden_archive], objects=[(-1, hidden_main.name), (0, hidden_archive.name), (1, hidden_archive.name)], libraries=[dso.name])

            provider = shared('provider', 'int other(void) { return 7; }')
            consumer = shared('consumer', 'extern int other(void); int answer(void) { return other(); }')
            optional_provider = script('optional-provider', 'INPUT(AS_NEEDED(provider.so))')
            resolve([main, consumer, optional_provider], [(-1, main.name)], [consumer.name, provider.name])
            static_provider = archive('static-provider', [obj('static-provider', 'int other(void) { return 7; }')])
            resolve([main, consumer, static_provider], [(-1, main.name), (0, static_provider.name)], [consumer.name])
            dependent = shared('dependent', 'extern int other(void); int answer(void) { return other(); }', extra=[provider])
            resolve([main, dependent, optional_provider], [(-1, main.name)], [dependent.name])
            kept_order = script('kept-order', 'GROUP(AS_NEEDED(provider.so) consumer.so main.o)')
            resolve([kept_order], [(-1, main.name)], [provider.name, consumer.name])

            version_map = folder / 'versions.map'
            version_map.write_text('VER_1 { global: answer; };', encoding='ascii')
            versioned = shared('versioned', 'int answer(void) { return 42; }', extra=['--version-script=' + str(version_map)])
            exact = obj('exact', 'extern int exact(void); __asm__(".symver exact,answer@VER_1"); int main(void) { return exact(); }')
            version_script = script('optional-version', 'INPUT(AS_NEEDED(versioned.so))')
            resolve([exact, version_script], [(-1, exact.name)], [versioned.name])
            resolve([exact, optional], error='Undefined ELF symbol')

            # The reference is GNU ld, LLD deliberately accepts some backward archive references.
            output = docker(image, platform,
                            f'cd /inputs/{label}; '
                            'ld -e main main.o answer.a -o /tmp/order-ok; '
                            'if ld -e main answer.a main.o -o /tmp/order-bad 2>/tmp/order-error; then exit 1; fi; '
                            'grep -q "undefined reference" /tmp/order-error; '
                            'ld -e main main.o --start-group left.a right.a --end-group -o /tmp/order-group; '
                            'ld -e main common.o common-lib.a -o /tmp/order-common; '
                            'nm /tmp/order-common | grep -E " [Dd] number$"; '
                            'ld -e main common.o common-no-override.a -o /tmp/order-common-weak; '
                            'nm /tmp/order-common-weak | grep -E " [Bb] number$"; '
                            'ld -e main main.o --as-needed answer.so -o /tmp/order-needed; '
                            'readelf -d /tmp/order-needed | grep -F "Shared library: [answer.so]"; '
                            'if ld -e main --as-needed answer.so main.o -o /tmp/order-early 2>/tmp/order-error; then exit 1; fi; '
                            'ld -e main no-refs.o --as-needed answer.so -o /tmp/order-unused; '
                            'if readelf -d /tmp/order-unused | grep -q NEEDED; then exit 1; fi; '
                            'ld -e main main.o consumer.so --as-needed provider.so -o /tmp/order-shared; '
                            'readelf -d /tmp/order-shared | grep -F "Shared library: [provider.so]"; '
                            'ld -e main main.o dependent.so --as-needed provider.so -o /tmp/order-dependent; '
                            'if readelf -d /tmp/order-dependent | grep -Fq "Shared library: [provider.so]"; then exit 1; fi; '
                            'ld -e main hidden-main.o answer.so hidden.a -o /tmp/order-hidden; '
                            'nm /tmp/order-hidden | grep -E " [Tt] answer$"; '
                            'ld -e main main.o consumer.so static-provider.a -o /tmp/order-static-provider; '
                            'nm /tmp/order-static-provider | grep -E " [Tt] other$"; '
                            'ld -e main --start-group --as-needed provider.so --no-as-needed consumer.so main.o '
                            '--end-group -o /tmp/order-dso-group; '
                            'echo GROUP-NEEDED; readelf -d /tmp/order-dso-group | grep NEEDED; '
                            'echo PASS: GNU ordered reference')
            assert 'PASS: GNU ordered reference' in output, output
            group_needed = output.split('GROUP-NEEDED\n', 1)[1].split('PASS:', 1)[0]
            assert re.findall(r'Shared library: \[(.*?)\]', group_needed) == [provider.name, consumer.name], group_needed
            references += 13

            # Read the real libc GROUP, including atexit from libc_nonshared.a, without assuming a flattening order.
            native_obj = root / (label + '-helper.o')
            run([compiler, source, '--backend=machine', '--target=' + target, opt, '-c', '-o', native_obj], local=True)
            # crtbegin normally supplies this hidden owner, atexit registers it with __cxa_atexit.
            libc_main = obj('libc-main', '__attribute__((visibility("hidden"))) void *__dso_handle; '
                            'extern int atexit(void (*)(void)); static void done(void) {} int main(void) { return atexit(done); }')
            output = docker(image, platform,
                            f'clang /inputs/{native_obj.name} -lm -o /inputs/{label}-helper; '
                            f'cp /inputs/{label}-helper /tmp/elf-order; chmod 755 /tmp/elf-order; '
                            f'/tmp/elf-order; /tmp/elf-order {"--aarch64 " if args else ""} '
                            f'--entry main /inputs/{label}/{libc_main.name} --sysroot / -lc; '
                            f'cd /inputs/{label}; '
                            f'/tmp/elf-order {"--aarch64 " if args else ""}--entry main main.o cycle.ld; '
                            f'/tmp/elf-order {"--aarch64 " if args else ""}--entry main optional-group.ld; '
                            f'/tmp/elf-order {"--aarch64 " if args else ""}--entry main common.o common-no-override.a; '
                            f'/tmp/elf-order {"--aarch64 " if args else ""}--entry main hidden-main.o answer.so hidden.a; '
                            f'/tmp/elf-order {"--aarch64 " if args else ""}--entry main main.o ver-archive.a; '
                            f'if /tmp/elf-order {"--aarch64 " if args else ""}--entry main answer.a main.o > /tmp/order-error; '
                            'then exit 1; fi; grep -q "Undefined ELF symbol" /tmp/order-error')
            assert output.count('PASS:') == 7 and 'libc_nonshared.a' in output and 'LIBRARY:' in output, output
            checks += 7

            if label == 'x64':
                start = folder / 'start.s'
                start.write_text('.text\n.globl _start\n_start:\n call answer\n mov %eax,%edi\n mov $60,%eax\n syscall\n', encoding='ascii')
                start_obj = start.with_suffix('.o')
                run([clang, '--target=' + target, '-c', start, '-o', start_obj])
                exe = folder / 'white-dynamic'
                resolve([start_obj, optional], entry='_start', extra=['-o', exe], libraries=[dso.name])
                output = docker(image, platform,
                                'cp /inputs/x64/white-dynamic /tmp/white-order; chmod 755 /tmp/white-order; '
                                'set +e; LD_LIBRARY_PATH=/inputs/x64 /tmp/white-order; code=$?; set -e; '
                                'test "$code" = 42; readelf -d /tmp/white-order | grep -F "Shared library: [answer.so]"; '
                                'echo PASS: ordered dynamic execution')
                assert 'PASS: ordered dynamic execution' in output, output
                checks += 1
            print('PASS: ordered ELF target', label, opt, flush=True)
    print(f'PASS: {checks} ordered ELF checks, {references} GNU ld references ({opt})')


if __name__ == '__main__':
    check_ordered(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3], sys.argv[4],
                  sys.argv[5] if len(sys.argv) > 5 else '-O0')
