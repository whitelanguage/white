"""Check eager GOT/PLT plans and RELA fields against independent ELF fixtures."""
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile


def sections(data):
    start = struct.unpack_from('<Q', data, 40)[0]
    count = struct.unpack_from('<H', data, 60)[0]
    return [struct.unpack_from('<IIQQQQIIQQ', data, start + i * 64) for i in range(count)]


def dynamic_symbols(data):
    headers = sections(data)
    table_id = next((i for i, h in enumerate(headers) if h[1] == 11), None)
    if table_id is None:
        return []
    table = headers[table_id]
    strings = headers[table[6]]

    def text(offset):
        at = strings[4] + offset
        return data[at:data.index(0, at)].decode('ascii')

    versions = {}
    needs = next((h for h in headers if h[1] == 0x6ffffffe), None)
    if needs:
        at = needs[4]
        for _ in range(needs[7]):
            _, count, owner, aux, step = struct.unpack_from('<HHIII', data, at)
            record = at + aux
            for _ in range(count):
                _, _, index, name, following = struct.unpack_from('<IHHII', data, record)
                versions[index & 0x7fff] = (text(name), text(owner))
                record += following
            at += step
    versym = next((h for h in headers if h[1] == 0x6fffffff and h[6] == table_id), None)
    result = []
    for i in range(table[5] // 24):
        name, info, _, section, _, _ = struct.unpack_from('<IBBHQQ', data, table[4] + i * 24)
        if not name or section:
            continue
        version = struct.unpack_from('<H', data, versym[4] + i * 2)[0] & 0x7fff if versym else 1
        version, owner = versions.get(version, ('', ''))
        result.append((text(name), version, owner, info >> 4 == 2))
    return sorted(result)


def check_plans(compiler, clang, docker_image=None, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = references = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-plan-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, accepted=True, local=False):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env if local else None,
                                   capture_output=True, timeout=60)
            output = (child.stdout + child.stderr).decode('utf-8', errors='replace').replace('\r\n', '\n')
            assert (child.returncode == 0) == accepted, (args, child.returncode, output[:4000])
            return output

        helper = root / 'plan.exe'
        run([compiler, repo / 'tests/linker/test_elf_dynamic_plan.wl', '--backend=machine',
             '--linker=white', opt, '-o', helper], local=True)
        assert 'PASS:' in run([helper], local=True)
        checks += 1

        def assemble(name, source):
            asm = root / (name + '.s')
            asm.write_text(source, encoding='ascii')
            obj = asm.with_suffix('.o')
            run([clang, '--target=x86_64-unknown-linux-gnu', '-c', asm, '-o', obj])
            return obj

        def shared(name, source, version_map=None):
            path = root / (name + '.c')
            path.write_text(source, encoding='ascii')
            obj = path.with_suffix('.o')
            library = path.with_suffix('.so')
            run([clang, '--target=x86_64-unknown-linux-gnu', '-fPIC', '-c', path, '-o', obj])
            command = [linker, '-m', 'elf_x86_64', '-shared', '--soname=' + library.name, obj, '-o', library]
            if version_map:
                script = path.with_suffix('.map')
                script.write_text(version_map, encoding='ascii')
                command.append('--version-script=' + str(script))
            run(command)
            return library

        versioned = shared('answers', 'int old(void) { return 41; }\nint latest(void) { return 42; }\n'
                           '__asm__(".symver old,answer@OLD");\n__asm__(".symver latest,answer@@NEW");\n'
                           'long payload[2] = {42, 7};\n',
                           'OLD { global: answer; };\nNEW { global: answer; payload; local: *; } OLD;\n')
        plain = shared('plain', 'int answer(void) { return 42; }\nlong payload[2] = {42,7};\n')
        weak_provider = shared('weak', '__attribute__((weak)) int answer(void) { return 7; }\n')
        entry = '.text\n.globl _start\n_start:\n'
        exit_code = 'mov %eax,%edi\nmov $60,%eax\nsyscall\n'
        native_cases = []

        def plan(name, source, libraries, expected, accepted=True, needle='', extra=(), reference=True, execute=None):
            nonlocal checks, references
            obj = assemble(name, source)
            inputs = [obj, *extra]
            args = [helper, *inputs, '--shared', *libraries]
            message = run(args, accepted, local=True)
            assert needle in message, message
            assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
            if not accepted:
                assert 'PLAN-ERROR:' in message, message
                checks += 1
                return obj, message
            assert 'PASS:' in message, message
            found = tuple(map(int, re.search(r'^PLAN: (.*)$', message, re.M)[1].split()))
            assert found == expected, (name, found, expected, message)
            imports = []
            for row in re.finditer(r'^IMPORT: (\d+) (\S+) (.*?) (\S+) (true|false)$', message, re.M):
                i, symbol, version, owner, weak = row.groups()
                assert int(i) == len(imports)
                imports.append((symbol, version, owner if version else '', weak == 'true'))
            assert len(imports) == found[0], message
            got = [tuple(map(int, row[1].split())) for row in re.finditer(r'^GOT: (.*)$', message, re.M)]
            plt = [tuple(map(int, row[1].split())) for row in re.finditer(r'^PLT: (.*)$', message, re.M)]
            fixups = [tuple(map(int, row[1].split())) for row in re.finditer(r'^FIX: (.*)$', message, re.M)]
            patches = [tuple(map(int, row[1].split())) for row in re.finditer(r'^PATCH: (.*)$', message, re.M)]
            relocs = [tuple(map(int, row[1].split())) for row in re.finditer(r'^RELA: (.*)$', message, re.M)]
            slots = [tuple(map(int, row[1].split())) for row in re.finditer(r'^SLOT: (.*)$', message, re.M)]
            stubs = [tuple(map(int, row[1].split())) for row in re.finditer(r'^STUB: (.*)$', message, re.M)]
            got_address, plt_address = map(int, re.search(r'^LAYOUT: (.*)$', message, re.M)[1].split())
            assert len(got) == len(slots) == found[1] and len(plt) == len(stubs) == found[2]
            got_imports = {imp: index for index, imp, _, _ in got if imp >= 0}
            expected_relas = [(got_address + index * 8, (imp + 1) << 32 | 6, 0)
                              for index, imp, _, _ in got if imp >= 0]
            for p, (stub, first, second, displacement, nop1, nop2) in enumerate(stubs):
                assert (stub, first, second, nop1, nop2) == (p, 255, 37, 102, 144)
                signed = struct.unpack('<i', struct.pack('<I', displacement))[0]
                assert plt_address + p * 8 + 6 + signed == got_address + got_imports[plt[p][1]] * 8
            for f, fix in enumerate(fixups):
                o, section, offset, kind, imp, g, p, defined_object, defined_symbol = fix
                index, address, value = patches[f]
                assert index == f
                data = inputs[o].read_bytes()
                headers = sections(data)
                rela = next(r for h in headers if h[1] == 4 and h[7] == section
                            for r in (struct.unpack_from('<QQq', data, at)
                                      for at in range(h[4], h[4] + h[5], 24))
                            if r[0] == offset and r[1] & 0xffffffff == kind)
                addend = rela[2]
                if imp >= 0 and g < 0 and p < 0:
                    assert kind == 1 and headers[section][2] & 1 and value == 0
                    expected_relas.append((address, (imp + 1) << 32 | 1, addend))
                elif g >= 0 or p >= 0:
                    target = plt_address + p * 8 if p >= 0 else got_address + g * 8
                    assert value == (target + addend - address) & 0xffffffff
                elif defined_object < 0:
                    expected_value = addend - (address if kind in (2, 4) else 0)
                    assert value == expected_value & ((1 << (64 if kind == 1 else 32)) - 1)
                if g >= 0 and imp >= 0:
                    assert slots[g] == (g, 0), (name, slots, fix)
            assert relocs == expected_relas, (name, relocs, expected_relas)
            assert len(relocs) == len(got_imports) + found[3]

            if reference:
                image = root / (name + '.reference')
                run([linker, '-m', 'elf_x86_64', '-e', '_start', '--no-relax', '-z', 'now',
                     '--dynamic-linker=/lib64/ld-linux-x86-64.so.2', *inputs, *libraries, '-o', image])
                # LLD can retain two dynsym aliases for one provider/version, White shares their ID.
                actual = {}
                for symbol, version, owner, weak in dynamic_symbols(image.read_bytes()):
                    key = (symbol, version, owner)
                    actual[key] = actual.get(key, True) and weak
                merged = sorted((*key, weak) for key, weak in actual.items())
                assert sorted(imports) == merged, (name, sorted(imports), merged)
                references += 1
                if execute is not None:
                    native_cases.append((image.name, execute))
            checks += 1
            return obj, message

        plan('call', entry + 'call answer\ncall answer\n' + exit_code, [versioned], (1, 1, 1, 0), execute=42)
        saved, saved_output = plan('mixed', entry + 'call answer\nmov answer@GOTPCREL(%rip),%rax\n'
                                  'mov payload@GOTPCREL(%rip),%rax\n' + exit_code + '.data\n.quad answer\n.quad payload+4\n',
                                  [versioned], (2, 2, 1, 2))
        plan('old-new', entry + 'call old\ncall answer\n' + exit_code + '.symver old,answer@OLD\n',
             [versioned], (2, 2, 2, 0), execute=42)
        plan('default-alias', entry + 'call exact\ncall answer\n' + exit_code + '.symver exact,answer@NEW\n',
             [versioned], (1, 1, 1, 0), execute=42)
        plan('unversioned', entry + 'call answer\n' + exit_code, [plain], (1, 1, 1, 0), execute=42)
        plan('first-weak-provider', entry + 'call answer\n' + exit_code, [weak_provider, plain], (1, 1, 1, 0), execute=7)
        plan('weak-demand', entry + 'call answer\n' + exit_code + '.weak answer\n', [versioned], (1, 1, 1, 0), execute=42)
        strong_decl = assemble('strong-declaration', '.globl answer\n')
        plan('merged-demand', entry + 'call answer\n' + exit_code + '.weak answer\n',
             [versioned], (1, 1, 1, 0), extra=(strong_decl,), execute=42)
        plan('weak-aliases', entry + 'call weak_new\ncall answer\n' + exit_code +
             '.symver weak_new,answer@NEW\n.weak weak_new\n', [versioned], (1, 1, 1, 0), execute=42)
        plan('unused-strong-alias', entry + 'call weak_new\n' + exit_code +
             '.symver weak_new,answer@NEW\n.weak weak_new\n', [versioned], (1, 1, 1, 0), extra=(strong_decl,), execute=42)
        plan('data-got', entry + 'mov payload@GOTPCREL(%rip),%rax\nmov (%rax),%eax\n' + exit_code,
             [versioned], (1, 1, 0, 0), execute=42)
        plan('no-rex-got', entry + 'mov payload@GOTPCREL(%rip),%eax\n' + exit_code,
             [versioned], (1, 1, 0, 0))
        plan('weak-zero', entry + 'mov missing@GOTPCREL(%rip),%rax\n' + exit_code + '.weak missing\n',
             [], (0, 1, 0, 0))
        plan('two-weak-zero', entry + 'mov one@GOTPCREL(%rip),%rax\nmov two@GOTPCREL(%rip),%rax\n' + exit_code +
             '.weak one\n.weak two\n', [], (0, 1, 0, 0))
        definition = assemble('local-answer', '.globl answer\n.text\nanswer: mov $42,%eax\nret\n')
        plan('ordinary-wins', entry + 'call answer\nmov answer@GOTPCREL(%rip),%rax\n' + exit_code,
             [versioned], (0, 1, 0, 0), extra=(definition,))
        common = assemble('common', '.comm payload,16,16\n')
        plan('common-wins', entry + 'mov payload@GOTPCREL(%rip),%rax\n' + exit_code,
             [versioned], (0, 1, 0, 0), extra=(common,))
        plan('read-only-import', entry + 'mov $0,%eax\n' + exit_code + '.section .rodata\n.quad payload\n',
             [versioned], (), accepted=False, needle='requires writable storage', reference=False)
        plan('copy-required', entry + 'mov payload(%rip),%eax\n' + exit_code, [versioned], (),
             accepted=False, needle='requires a GOT, PLT or writable 64-bit relocation', reference=False)
        plan('data-call', entry + 'call payload\n' + exit_code, [versioned], (), accepted=False,
             needle='requires a function import', reference=False)
        plan('narrow-address', entry + 'mov $payload,%eax\n' + exit_code, [versioned], (), accepted=False,
             needle='requires a GOT, PLT or writable 64-bit relocation', reference=False)
        plan('missing', entry + 'call absent\n' + exit_code, [versioned], (), accepted=False,
             needle='Undefined ELF symbol', reference=False)
        nobits = assemble('nobits-write', entry + 'mov $0,%eax\n' + exit_code + '.data\n.quad payload\n')
        damaged = bytearray(nobits.read_bytes())
        shoff = struct.unpack_from('<Q', damaged, 40)[0]
        for i, h in enumerate(sections(damaged)):
            if h[1] == 1 and h[2] == 3 and h[5] == 8:
                struct.pack_into('<I', damaged, shoff + i * 64 + 4, 8)
        nobits.write_bytes(damaged)
        message = run([helper, nobits, '--shared', versioned], accepted=False, local=True)
        assert 'PLAN-ERROR: ELF relocation field is outside initialized section storage' in message, message
        checks += 1
        plan('signed-addends', entry + 'call answer\n' + exit_code +
             '.data\n.quad payload-9223372036854775808\n.quad payload+9223372036854775807\n',
             [versioned], (2, 1, 1, 2), reference=False)

        # GOTPCRELX has the same field semantics when no relaxation is performed.
        data = bytearray(saved.read_bytes())
        for h in sections(data):
            if h[1] == 4:
                for at in range(h[4], h[4] + h[5], 24):
                    info = struct.unpack_from('<Q', data, at + 8)[0]
                    if info & 0xffffffff in (41, 42):
                        struct.pack_into('<Q', data, at + 8, (info & ~0xffffffff) | 9)
        original = saved.read_bytes()
        saved.write_bytes(data)
        plain_got = run([helper, saved, '--shared', versioned], local=True)
        for prefix in ('PLAN:', 'GOT:', 'PLT:', 'RELA:', 'PATCH:', 'STUB:'):
            assert [s for s in plain_got.splitlines() if s.startswith(prefix)] == [s for s in saved_output.splitlines() if s.startswith(prefix)]
        saved.write_bytes(original)
        checks += 1

        # An unallocated debug reference neither imports a symbol nor requests a GOT slot.
        plan('debug-only', entry + 'mov $0,%eax\n' + exit_code + '.section .debug_probe\n.quad absent\n',
             [versioned], (0, 0, 0, 0), reference=False)
        if docker_image:
            platform = 'linux/arm64' if 'arm64' in docker_image else 'linux/amd64'
            arch = 'aarch64' if platform == 'linux/arm64' else 'x86_64'
            obj = root / 'native-helper.o'
            run([compiler, repo / 'tests/linker/test_elf_dynamic_plan.wl', '--backend=machine',
                 '--target=' + arch + '-unknown-linux-gnu', opt, '-c', '-o', obj], local=True)
            expected = run([helper, saved, '--shared', versioned], local=True)
            output = run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none', '--entrypoint', '/bin/sh',
                          '--mount', f'type=bind,source={root},target=/inputs,readonly', docker_image, '-c',
                          'clang /inputs/native-helper.o -lm -o /tmp/plan && /tmp/plan && '
                          '/tmp/plan /inputs/mixed.o --shared /inputs/answers.so'])
            assert output == 'PASS: ELF dynamic relocation plan\n' + expected, output
            checks += 2
            if platform == 'linux/amd64':
                for image, status in native_cases:
                    command = f'cp /inputs/{image} /tmp/reference && chmod 755 /tmp/reference && LD_LIBRARY_PATH=/inputs /tmp/reference'
                    child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                            '--entrypoint', '/bin/sh', '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                            docker_image, '-c', command], capture_output=True, timeout=30)
                    assert child.returncode == status, (image, child.returncode, child.stdout, child.stderr)
        print(f'PASS: {checks} dynamic-plan checks, {references} LLD references, '
              f'{len(native_cases) if docker_image and "arm64" not in docker_image else 0} LLD executions')


if __name__ == '__main__':
    if len(sys.argv) not in (3, 4, 5):
        raise SystemExit('usage: test_elf_dynamic_plan_driver.py COMPILER CLANG [DOCKER_IMAGE [OPT]]')
    check_plans(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(),
                sys.argv[3] if len(sys.argv) >= 4 else None, sys.argv[4] if len(sys.argv) == 5 else '-O0')
