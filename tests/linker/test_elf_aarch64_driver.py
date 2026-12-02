"""Exercise the static AArch64 writer with independent ELF objects and LLD images."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_images(compiler, clang, image=None, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    linker = Path(clang).with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    ar = Path(clang).with_name('llvm-ar.exe' if os.name == 'nt' else 'llvm-ar')
    checks = references = executions = 0
    with tempfile.TemporaryDirectory(prefix='white-a64-link-') as temporary:
        root = Path(temporary)
        env.update(TEMP=str(root), TMP=str(root))
        helper = root / ('link.exe' if os.name == 'nt' else 'link')
        child = subprocess.run([str(compiler), str(repo / 'tests/linker/test_elf_image.wl'),
                                '--backend=machine', '--linker=white', opt, '-o', str(helper)],
                               env=env, cwd=repo, capture_output=True, timeout=90)
        assert child.returncode == 0, child.stdout + child.stderr

        def assemble(name, text, target='aarch64-unknown-linux-gnu'):
            path = root / (name + '.s')
            path.write_text(text, encoding='ascii')
            obj = path.with_suffix('.o')
            child = subprocess.run([str(clang), '--target=' + target, '-c', str(path), '-o', str(obj)],
                                   capture_output=True, timeout=30)
            assert child.returncode == 0, child.stdout + child.stderr
            return obj

        def build(name, inputs, error=None, compare=True):
            nonlocal checks, references, executions
            output = root / name
            output.write_bytes(b'previous output')
            child = subprocess.run([str(helper), str(output), *map(str, inputs)],
                                   env=env, cwd=repo, capture_output=True, timeout=30)
            message = (child.stdout + child.stderr).decode(errors='replace')
            assert (child.returncode == 0) == (error is None), (name, message)
            assert 'InternalCompilerError' not in message and 'RuntimeError' not in message, message
            if error is not None:
                assert error in message, (name, message)
                assert output.read_bytes() == b'previous output', name
            else:
                data = output.read_bytes()
                assert data[:7] == b'\x7fELF\x02\x01\x01'
                assert struct.unpack_from('<HH', data, 16) == (2, 183)
                headers = [struct.unpack_from('<IIQQQQQQ', data, 64 + i * 56)
                           for i in range(struct.unpack_from('<H', data, 56)[0])]
                assert not any(p[0] == 3 for p in headers), 'static image has an interpreter'
                assert any(p[0] == 0x6474E551 and p[1] == 6 for p in headers)
                for p in headers:
                    if p[0] == 1:
                        assert p[1] & 3 != 3 and p[5] <= p[6]
                        assert p[2] + p[5] <= len(data) and p[2] % p[7] == p[3] % p[7]
                        assert p[7] == 65536, 'AArch64 LOAD alignment does not cover 64 KiB pages'
                programs = [output]
                if compare:
                    reference = root / (name + '-lld')
                    child = subprocess.run([str(linker), '-m', 'aarch64elf', '--no-relax', '-e', '_start',
                                            *map(str, inputs), '-o', str(reference)],
                                           capture_output=True, timeout=30)
                    assert child.returncode == 0, child.stdout + child.stderr
                    programs.append(reference)
                    references += 1
                if image:
                    for program in programs:
                        child = subprocess.run(['docker', 'run', '--rm', '--network', 'none',
                                                '--platform', 'linux/arm64', '--mount',
                                                f'type=bind,source={root},target=/inputs,readonly',
                                                '--entrypoint', '/bin/sh', image, '-c',
                                                f'cp /inputs/{program.name} /tmp/image && chmod 755 /tmp/image && /tmp/image'],
                                               capture_output=True, timeout=45)
                        assert child.returncode == 42, (name, program.name, child.returncode, child.stdout, child.stderr)
                        executions += 1
            checks += 1
            return output

        exit_code = 'mov x8, #93\nsvc #0\n'
        leaf = assemble('leaf', '.text\n.globl _start\n_start: mov x0, #42\n' + exit_code)
        build('leaf-image', [leaf])
        call = assemble('call', '.text\n.globl _start\n_start: bl answer\n' + exit_code)
        answer = assemble('answer', '.text\n.globl answer\nanswer: mov x0, #42\nret\n')
        build('call-image', [call, answer])
        build('back-call', [answer, call])
        build('missing', [call], 'Undefined ELF symbol')
        build('duplicate', [leaf, leaf], 'defined more than once')
        build('no-entry', [answer], 'entry symbol')
        tail = assemble('tail', '.text\n.globl _start\n_start: b done\n')
        done = assemble('done', '.text\n.globl done\ndone: mov x0, #42\n' + exit_code)
        build('jump-image', [tail, done])
        build('back-jump', [done, tail])
        page = assemble('page', '.text\n.globl _start\n_start: adrp x1, value+4096\n'
                        'add x1, x1, :lo12:value+4096\nldr x0, [x1]\n' + exit_code +
                        '.data\nvalue: .zero 4096\n.quad 42\n')
        build('page-addend', [page])
        negative = assemble('negative', '.text\n.globl _start\n_start: adrp x1, value-8\n'
                            'add x1, x1, :lo12:value-8\nldr x0, [x1]\n' + exit_code +
                            '.data\n.quad 42\nvalue: .quad 0\n')
        build('negative-addend', [negative])
        split = assemble('split', '.text\n.globl _start\n_start: adrp x1, value\n'
                         'adrp x2, value\nadd x2, x2, :lo12:value\n'
                         'add x1, x1, :lo12:value\nldr x0, [x1]\n' + exit_code +
                         '.section .rodata\nvalue: .quad 42\n')
        build('independent-pairs', [split])
        pointers = assemble('pointers', '.text\n.globl _start\n_start: adrp x1, ptr\n'
                            'add x1, x1, :lo12:ptr\nldr x1, [x1]\nldr x0, [x1]\n' + exit_code +
                            '.data\nptr: .quad value+8\nvalue: .quad 0\n.quad 42\n')
        build('absolute-pointer', [pointers])
        got = assemble('got', '.text\n.globl _start\n_start: adrp x1, :got:value\n'
                       'ldr x1, [x1, :got_lo12:value]\n'
                       'adrp x2, :got:value\nldr x2, [x2, :got_lo12:value]\n'
                       'cmp x1, x2\nb.ne bad\nldr x0, [x1]\n' + exit_code +
                       'bad: mov x0, #1\n' + exit_code)
        value = assemble('value', '.data\n.globl value\nvalue: .quad 42\n')
        got_image = build('deduplicated-got', [got, value]).read_bytes()
        headers = [struct.unpack_from('<IIQQQQQQ', got_image, 64 + i * 56)
                   for i in range(struct.unpack_from('<H', got_image, 56)[0])]
        assert sum(p[5] for p in headers if p[0] == 1 and p[1] == 4) == 8, 'duplicate GOT slots'
        weak = assemble('weak', '.weak missing\n.text\n.globl _start\n_start: adrp x1, :got:missing\n'
                        'ldr x1, [x1, :got_lo12:missing]\ncbnz x1, bad\nmov x0, #42\n' + exit_code +
                        'bad: mov x0, #1\n' + exit_code)
        build('weak-zero', [weak])
        weak_call = assemble('weak-call', '.weak answer\n.text\n.globl _start\n_start: bl answer\n' + exit_code)
        build('weak-direct', [weak_call], 'AArch64 R_AARCH64_CALL26 targets an undefined weak symbol')
        weak_answer = assemble('weak-answer', '.text\n.weak answer\n.type answer,%function\nanswer: mov x0, #42\nret\n')
        build('weak-direct-defined', [weak_call, weak_answer])
        weak_prel = (repo / 'tests/fixtures/linker/aarch64_weak_prel32.s').read_text(encoding='ascii')
        build('weak-prel32', [assemble('weak-prel32', weak_prel)])
        bss = assemble('bss', '.text\n.globl _start\n_start: adrp x1, storage\n'
                       'add x1, x1, :lo12:storage\nldr x0, [x1]\ncbnz x0, bad\n'
                       'mov x0, #42\nstr x0, [x1]\nldr x0, [x1]\n' + exit_code +
                       'bad: mov x0, #1\n' + exit_code + '.comm storage,1048576,256\n')
        assert build('common-bss', [bss]).stat().st_size < 131072
        library = root / 'libanswer.a'
        child = subprocess.run([str(ar), 'rcs', str(library), str(answer)], capture_output=True, timeout=30)
        assert child.returncode == 0, child.stdout + child.stderr
        build('archive-call', [call, library])

        # Corrupt RELA sites deliberately, each failure must leave the destination intact.
        for name, instruction, kind, symbol, error in (
            ('wrong-page', 'adr x0, .', 'R_AARCH64_ADR_PREL_PG_HI21', 'value', 'requires ADRP'),
            ('shifted-add', 'add x0, x0, #0, lsl #12', 'R_AARCH64_ADD_ABS_LO12_NC', 'value', 'requires unshifted ADD'),
            ('wrong-got-load', 'ldr w0, [x0]', 'R_AARCH64_LD64_GOT_LO12_NC', 'value', 'requires 64-bit LDR'),
            ('wrong-call', 'b .', 'R_AARCH64_CALL26', 'value', 'incompatible instruction'),
            ('unsupported', 'nop', 'R_AARCH64_GLOB_DAT', 'value', 'Unsupported AArch64 ELF relocation'),
            ('got-addend', 'adrp x0, .', 'R_AARCH64_ADR_GOT_PAGE', 'value+8', 'requires a zero addend'),
        ):
            bad = assemble(name, f'.text\n.globl _start\n_start: {instruction}\n.reloc _start, {kind}, {symbol}\n'
                           '.data\nvalue: .quad 42\n')
            build(name + '-image', [bad], error, compare=False)
        odd = assemble('odd', '.text\n.globl _start\n_start: nop\n.reloc _start+1, R_AARCH64_ADR_PREL_PG_HI21, value\n'
                       'nop\n.data\nvalue: .quad 42\n')
        build('odd-instruction', [odd], 'Unaligned AArch64 instruction relocation')
        short = assemble('short', '.text\n.globl _start\n_start: nop\n.reloc _start+2, R_AARCH64_ABS64, _start\n')
        build('short-field', [short], 'outside initialized section storage')
        x64 = assemble('x64', '.text\n.globl other\nother: ret\n', 'x86_64-unknown-linux-gnu')
        build('mixed-machine', [leaf, x64], 'target machine')

        if image:
            # Run the linker calculations on ARM too, especially signed wide arithmetic.
            for name, source in (('native-helper', 'test_elf_image.wl'), ('native-unit', 'test_elf_aarch64.wl')):
                child = subprocess.run([str(compiler), str(repo / 'tests/linker' / source),
                                        '--backend=machine', '--target=aarch64-unknown-linux-gnu', opt,
                                        '-c', '-o', str(root / (name + '.o'))],
                                       env=env, cwd=repo, capture_output=True, timeout=90)
                assert child.returncode == 0, child.stdout + child.stderr
            child = subprocess.run(['docker', 'run', '--rm', '--network', 'none', '--platform', 'linux/arm64',
                                    '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                    '--entrypoint', '/bin/sh', image, '-c',
                                    'clang /inputs/native-unit.o -lm -o /tmp/unit && /tmp/unit && '
                                    'clang /inputs/native-helper.o -lm -o /tmp/helper && '
                                    '/tmp/helper /tmp/linked /inputs/call.o /inputs/answer.o && '
                                    'chmod 755 /tmp/linked && /tmp/linked'],
                                   capture_output=True, timeout=120)
            assert child.returncode == 42, (child.returncode, child.stdout, child.stderr)
            assert b'PASS: AArch64 ELF relocation boundaries' in child.stdout, child.stdout
            assert b'PASS: ELF static image' in child.stdout, child.stdout
            checks += 1
            executions += 3

    print(f'PASS: AArch64 static ELF {opt}, {checks} checks, {references} LLD references, {executions} executions')


if __name__ == '__main__':
    check_images(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(),
                 sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] != '-' else None,
                 sys.argv[4] if len(sys.argv) > 4 else '-O0')
