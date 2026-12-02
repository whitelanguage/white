"""Check import selection against versioned DSOs and LLD-linked executables."""
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile


def dynamic_imports(data):
    shoff = struct.unpack_from('<Q', data, 40)[0]
    count = struct.unpack_from('<H', data, 60)[0]
    sections = [struct.unpack_from('<IIQQQQIIQQ', data, shoff + i * 64) for i in range(count)]
    table_index = next((i for i, s in enumerate(sections) if s[1] == 11), None)
    if table_index is None:
        return {}
    table = sections[table_index]
    strings = sections[table[6]]

    def text(offset):
        at = strings[4] + offset
        return data[at:data.index(0, at)].decode('ascii')

    versions = {}
    needed = next((s for s in sections if s[1] == 0x6ffffffe), None)
    if needed:
        at = needed[4]
        for _ in range(needed[7]):
            _, aux_count, owner, aux, step = struct.unpack_from('<HHIII', data, at)
            record = at + aux
            for _ in range(aux_count):
                _, _, index, name, following = struct.unpack_from('<IHHII', data, record)
                versions[index & 0x7fff] = (text(name), text(owner))
                record += following
            at += step
    version_table = next((s for s in sections if s[1] == 0x6fffffff and s[6] == table_index), None)
    result = {}
    for i in range(table[5] // 24):
        name, _, _, section, _, _ = struct.unpack_from('<IBBHQQ', data, table[4] + i * 24)
        if not name or section:
            continue
        version = struct.unpack_from('<H', data, version_table[4] + i * 2)[0] & 0x7fff if version_table else 1
        result[text(name)] = versions.get(version, ('', ''))
    return result


def check_imports(compiler, clang, docker_image=None, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = references = executions = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-imports-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, accepted=True, local=False):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env if local else None,
                                   capture_output=True, timeout=60)
            output = (child.stdout + child.stderr).decode('utf-8', errors='replace').replace('\r\n', '\n')
            assert (child.returncode == 0) == accepted, (args, child.returncode, output[:4000])
            return output

        helper = root / 'imports.exe'
        run([compiler, repo / 'tests/linker/test_elf_imports.wl', '--backend=machine',
             '--linker=white', opt, '-o', helper], local=True)
        assert 'PASS:' in run([helper], local=True)
        checks += 1
        native_cases = []

        for target, emulation, machine in (('x86_64-unknown-linux-gnu', 'elf_x86_64', 62),
                                            ('aarch64-unknown-linux-gnu', 'aarch64elf', 183)):
            archdir = root / str(machine)
            archdir.mkdir()

            def shared(name, source, version_map=None, soname=None):
                c = archdir / (name + '.c')
                obj = c.with_suffix('.o')
                so = archdir / (name + '.so')
                c.write_text(source, encoding='ascii')
                run([clang, '--target=' + target, '-fPIC', '-c', c, '-o', obj])
                command = [linker, '-m', emulation, '-shared', '--hash-style=both',
                           '--soname=' + (soname or so.name), obj, '-o', so]
                if version_map:
                    script = c.with_suffix('.map')
                    script.write_text(version_map, encoding='ascii')
                    command.append('--version-script=' + str(script))
                run(command)
                return so

            versions = shared('versions', 'int old(void) { return 41; }\nint latest(void) { return 42; }\n'
                              '__asm__(".symver old,answer@OLD");\n'
                              '__asm__(".symver latest,answer@@NEW");\n'
                              '__attribute__((weak)) int weak(void) { return 7; }\n'
                              '__attribute__((visibility("protected"))) int guarded(void) { return 9; }\n'
                              '__thread int tls;\nstatic void *choose(void) { return latest; }\n'
                              'int resolver(void) __attribute__((ifunc("choose")));\n',
                              'OLD { global: answer; };\nNEW { global: answer; weak; guarded; tls; resolver; local: *; } OLD;\n')
            old_only = shared('old-only', 'int old(void) { return 41; }\n__asm__(".symver old,answer@OLD");\n',
                              'OLD { global: answer; local: *; };\n')
            weak = shared('weak', '__attribute__((weak)) int answer(void) { return 7; }\n')
            strong = shared('strong', 'int answer(void) { return 43; }\n')
            hidden = shared('hidden', '__attribute__((visibility("hidden"))) int answer(void) { return 11; }\n')
            dependent = shared('dependent', 'extern int answer(void);\nint dependency(void) { return answer(); }\n')
            duplicate = shared('duplicate', 'int answer(void) { return 99; }\n', soname=old_only.name)

            def request(names=('answer',), weak_ref=False, visibility='', definition=None, unused=False, common=False):
                asm = archdir / 'request.s'
                obj = asm.with_suffix('.o')
                lines = ['.text', '.globl _start', '_start:']
                symbols = []
                declarations = []
                for i, name in enumerate(names):
                    symbol = 'request' + str(i) if '@' in name else name
                    symbols.append(symbol)
                    if '@' in name:
                        declarations.append(f'.symver {symbol}, {name}')
                    if weak_ref:
                        declarations.append('.weak ' + symbol)
                    if visibility:
                        declarations.append('.' + visibility + ' ' + symbol)
                if machine == 62:
                    lines += ['call ' + symbols[0] if names else 'movl $0, %eax',
                              'movl %eax, %edi', 'movl $60, %eax', 'syscall']
                else:
                    lines += ['bl ' + symbols[0] if names else 'mov x0, #0', 'mov x8, #93', 'svc #0']
                if definition is not None:
                    lines += ['.weak answer' if weak_ref else '.globl answer', 'answer:']
                    lines += [f'movl ${definition}, %eax', 'ret'] if machine == 62 else [f'mov w0, #{definition}', 'ret']
                if common:
                    lines += ['.comm answer,8,8']
                lines += ['.data'] + ['.quad ' + s for s in symbols]
                if unused:
                    declarations += ['.globl unreferenced']
                asm.write_text('\n'.join(lines + declarations) + '\n', encoding='ascii')
                run([clang, '--target=' + target, '-c', asm, '-o', obj])
                return obj

            def bind(obj, libraries, needle, accepted=True, reference=True, execute=None, extra=()):
                nonlocal checks, references
                inputs = [obj, *extra]
                message = run([helper, *inputs, '--shared', *libraries], accepted, local=True)
                assert needle in message and ('PASS:' if accepted else 'IMPORT-ERROR:') in message, message
                assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
                checks += 1
                if reference:
                    image = archdir / f'reference-{checks}'
                    interpreter = '/lib64/ld-linux-x86-64.so.2' if machine == 62 else '/lib/ld-linux-aarch64.so.1'
                    linked = run([linker, '-m', emulation, '-e', '_start', '--dynamic-linker=' + interpreter,
                                  '-rpath', '/inputs/' + str(machine), *inputs, *libraries, '-o', image], accepted)
                    if accepted:
                        assert image.read_bytes()[:4] == b'\x7fELF'
                        actual = dynamic_imports(image.read_bytes())
                        for line in message.splitlines():
                            matched = re.fullmatch(r'BIND: \d+ (\S+) SHARED \d+ \d+ (.*?) (.*)', line)
                            if matched:
                                name, version, owner = matched.groups()
                                assert actual[name.split('@')[0]] == (version, owner if version else ''), (line, actual)
                        if execute is not None:
                            native_cases.append((machine, image.relative_to(root).as_posix(), execute))
                    else:
                        assert 'undefined' in linked or 'visibility' in linked, linked
                    references += 1
                return message

            bind(request(), [versions], 'answer SHARED 0', execute=42)
            bind(request(('answer@OLD',)), [versions], 'OLD versions.so', execute=41)
            bind(request(('answer@NEW',)), [versions], 'NEW versions.so', execute=42)
            bind(request(('answer@MISSING',)), [versions], 'Undefined ELF symbol', accepted=False)
            bind(request(), [old_only], 'Undefined ELF symbol', accepted=False)
            bind(request(), [old_only, versions], 'answer SHARED 1', execute=42)
            bind(request(('answer@OLD',)), [old_only, versions], 'OLD old-only.so', execute=41)
            bind(request(), [hidden, strong], 'answer SHARED 1', execute=43)
            bind(request(), [weak, strong], 'answer SHARED 0', execute=7)
            bind(request(), [strong, weak], 'answer SHARED 0', execute=43)
            bind(request(), [dependent, strong], 'answer SHARED 1', reference=False)
            bind(request(), [old_only, duplicate], 'Undefined ELF symbol', accepted=False)
            bind(request(('guarded',)), [versions], 'guarded SHARED 0', execute=9)
            bind(request(visibility='hidden'), [versions], 'nondefault visibility', accepted=False)
            bind(request(visibility='protected'), [versions], 'nondefault visibility', accepted=False)
            bind(request(('absent',), weak_ref=True), [versions], 'absent ZERO')
            bind(request(weak_ref=True, visibility='hidden'), [versions], 'answer ZERO')
            bind(request(definition=13), [versions], 'answer LOCAL', execute=13)
            bind(request(weak_ref=True, definition=14), [versions], 'answer LOCAL', execute=14)
            bind(request(common=True), [versions], 'answer LOCAL', execute=None)
            bind(request(unused=True), [versions], 'answer SHARED 0', execute=42)
            both = bind(request(('answer', 'answer@NEW')), [versions], 'PASS: ELF import binding 1', execute=42)
            assert both.count(' SHARED ') == 2
            bind(request(('tls',)), [versions], 'TLS imports', accepted=False, reference=False)
            bind(request(('resolver',)), [versions], 'IFUNC imports', accepted=False, reference=False)

            # The original definition and @@ alias can coexist in an ordinary object.
            definition = archdir / 'alias.s'
            alias = definition.with_suffix('.o')
            body = 'movl $15, %eax\nret' if machine == 62 else 'mov w0, #15\nret'
            definition.write_text('.text\n.globl answer\nanswer:\n' + body +
                                  '\n.symver answer, answer@@NEW\n', encoding='ascii')
            run([clang, '--target=' + target, '-c', definition, '-o', alias])
            bind(request(('answer', 'answer@NEW')), [versions], 'PASS: ELF import binding 0', extra=(alias,), execute=15)

            # A nondefault reference in another object restricts the merged name as well.
            saved = archdir / 'default.o'
            saved.write_bytes(request().read_bytes())
            hidden_ref = archdir / 'hidden-ref.s'
            hidden_ref.write_text('.data\n.quad answer\n.hidden answer\n', encoding='ascii')
            hidden_obj = hidden_ref.with_suffix('.o')
            run([clang, '--target=' + target, '-c', hidden_ref, '-o', hidden_obj])
            bind(saved, [versions], 'nondefault visibility', accepted=False, extra=(hidden_obj,))

        if docker_image:
            arch = run(['docker', 'run', '--rm', '--network', 'none', '--entrypoint', '/bin/sh',
                        docker_image, '-c', 'uname -m']).splitlines()[0]
            machine = {'x86_64': 62, 'aarch64': 183}[arch]
            platform = 'linux/amd64' if machine == 62 else 'linux/arm64'
            libdir = '/lib/' + arch + '-linux-gnu'
            run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none', '--entrypoint', '/bin/sh',
                 '--mount', f'type=bind,source={root},target=/out', docker_image, '-c',
                 f'cp {libdir}/libc.so.6 /out/libc.so.6 && cp {libdir}/libm.so.6 /out/libm.so.6'])
            native_obj = root / 'native-helper.o'
            run([compiler, repo / 'tests/linker/test_elf_imports.wl', '--backend=machine',
                 '--target=' + arch + '-unknown-linux-gnu', opt, '-c', '-o', native_obj], local=True)
            expected = run([helper, root / str(machine) / 'default.o', '--shared',
                            root / str(machine) / 'versions.so'], local=True)
            native = run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none', '--entrypoint', '/bin/sh',
                          '--mount', f'type=bind,source={root},target=/inputs,readonly', docker_image, '-c',
                          f'clang /inputs/native-helper.o -lm -o /tmp/imports && /tmp/imports && '
                          f'/tmp/imports /inputs/{machine}/default.o --shared /inputs/{machine}/versions.so'])
            assert native == 'PASS: ELF import binding\n' + expected
            checks += 2
            # Read the actual platform's libc/libm, including versions above index two.
            source = root / 'system.s'
            system = source.with_suffix('.o')
            source.write_text('.data\n.quad malloc\n.quad free\n.quad write\n.quad getenv\n.quad fmod\n', encoding='ascii')
            run([clang, '--target=' + arch + '-unknown-linux-gnu', '-c', source, '-o', system])
            system_expected = run([helper, system, '--shared', root / 'libc.so.6', root / 'libm.so.6'], local=True)
            assert 'PASS: ELF import binding 5' in system_expected, system_expected
            system_native = run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none', '--entrypoint', '/bin/sh',
                                 '--mount', f'type=bind,source={root},target=/inputs,readonly', docker_image, '-c',
                                 'clang /inputs/native-helper.o -lm -o /tmp/imports && '
                                 '/tmp/imports /inputs/system.o --shared /inputs/libc.so.6 /inputs/libm.so.6'])
            assert system_native == system_expected
            checks += 2
            for case_machine, relative, code in native_cases:
                if case_machine != machine:
                    continue
                run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none', '--entrypoint', '/bin/sh',
                     '--mount', f'type=bind,source={root},target=/inputs,readonly', docker_image, '-c',
                     f'cp /inputs/{relative} /tmp/linked && chmod +x /tmp/linked && '
                     f'/tmp/linked; code=$?; test "$code" -eq {code}'])
                executions += 1
        print(f'PASS: ELF import binding ({checks} checks, {references} LLD references, {executions} native executions, {opt})')


if __name__ == '__main__':
    check_imports(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(),
                  sys.argv[3] if len(sys.argv) > 3 else None, sys.argv[4] if len(sys.argv) > 4 else '-O0')
