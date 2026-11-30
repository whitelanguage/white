"""Load AArch64 dynamic executables and check their eager relocations against LLD."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from test_elf_dynamic_image_driver import inspect_image


def check_images(compiler, clang, image, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = references = executions = 0
    with tempfile.TemporaryDirectory(prefix='white-a64-dynamic-') as temporary:
        root = Path(temporary)
        env.update(TEMP=str(root), TMP=str(root))

        def run(args, local=False, success=True, timeout=90):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env if local else None,
                                   capture_output=True, timeout=timeout)
            message = (child.stdout + child.stderr).decode(errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        helper = root / ('image.exe' if os.name == 'nt' else 'image')
        source = repo / 'tests/linker/test_elf_dynamic_image.wl'
        run([compiler, source, '--backend=machine', '--linker=white', opt, '-o', helper], local=True)

        def assemble(name, text):
            path = root / (name + '.s')
            path.write_text(text, encoding='ascii')
            output = path.with_suffix('.o')
            run([clang, '--target=aarch64-unknown-linux-gnu', '-c', path, '-o', output])
            return output

        def shared(name, text, versions=None):
            path = root / (name + '.c')
            path.write_text(text, encoding='ascii')
            obj, output = path.with_suffix('.o'), path.with_suffix('.so')
            run([clang, '--target=aarch64-unknown-linux-gnu', '-fPIC', '-c', path, '-o', obj])
            command = [linker, '-m', 'aarch64elf', '-shared', '--soname=' + output.name, obj, '-o', output]
            if versions:
                script = path.with_suffix('.map')
                script.write_text(versions, encoding='ascii')
                command += ['--version-script=' + str(script)]
            run(command)
            return output

        def execute(program, expected):
            nonlocal executions
            child = subprocess.run(['docker', 'run', '--rm', '--platform', 'linux/arm64', '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                    '--entrypoint', '/bin/sh', image, '-c',
                                    f'ulimit -c 0; cp /inputs/{program.name} /tmp/image && chmod 755 /tmp/image && '
                                    'LD_LIBRARY_PATH=/inputs /tmp/image'], capture_output=True, timeout=45)
            assert child.returncode == expected, (program.name, child.returncode, child.stdout, child.stderr)
            executions += 1

        def build(name, objects, libs=(), expected=42, error='', static_reference=False):
            nonlocal checks, references
            output = root / name
            output.write_bytes(b'previous image')
            args = [helper, output, '/lib/ld-linux-aarch64.so.1', *objects]
            if libs:
                args += ['--shared', *libs]
            message = run(args, local=True, success=not error)
            assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
            checks += 1
            if error:
                assert error in message and output.read_bytes() == b'previous image', message
                return None
            data = output.read_bytes()
            needed, symbols, relas = inspect_image(data, 183)
            assert needed == list(dict.fromkeys(p.name.encode() for p in libs))
            reference = root / (name + '-lld')
            if static_reference:
                options = ['-static', '--no-dynamic-linker']
            else:
                options = ['--export-dynamic', '--dynamic-linker=/lib/ld-linux-aarch64.so.1', '-z', 'now']
                if not libs:
                    options.append('--pie')
            run([linker, '-m', 'aarch64elf', '--no-relax', '-e', '_start', *options, *objects, *libs, '-o', reference])
            references += 1
            execute(output, expected)
            execute(reference, expected)
            return data, symbols, relas

        exit_code = 'mov x8, #93\nsvc #0\n'
        leaf = assemble('leaf', '.globl _start\n.text\n_start: mov x0, #42\n' + exit_code)
        build('leaf-image', [leaf])
        library = shared('libanswer', 'int payload=42; int answer(void){return 42;} '
                         'long add(long a,long b){return a+b;} double fadd(double a,double b){return a+b;} '
                         'long many(long a,long b,long c,long d,long e,long f,long g,long h,long i){return 6+a+b+c+d+e+f+g+h+i;}')
        call = assemble('call', '.globl _start\n.text\n_start: bl answer\n' + exit_code)
        data, _, relas = build('call-image', [call], [library])
        assert len(relas) == 1 and relas[0][2] == 1025
        tail = assemble('tail', '.globl _start\n.text\n_start: bl forward\n' + exit_code + 'forward: b answer\n')
        build('tail-image', [tail], [library])
        args = assemble('args', '.globl _start\n.text\n_start: mov x0, #17\nmov x1, #25\nbl add\n' + exit_code)
        build('args-image', [args], [library])
        many = assemble('many', '.globl _start\n.text\n_start: sub sp, sp, #16\nmov x9, #8\nstr x9, [sp]\n' +
                        ''.join(f'mov x{r}, #{r}\n' for r in range(8)) + 'bl many\nadd sp, sp, #16\n' + exit_code)
        build('stack-args', [many], [library])
        fp = assemble('fp', '.globl _start\n.text\n_start: fmov d0, #17.0\nfmov d1, #25.0\nbl fadd\nfcvtzs x0, d0\n' + exit_code)
        build('float-args', [fp], [library])
        got = assemble('got', '.globl _start\n.text\n_start: adrp x1, :got:payload\n'
                       'ldr x1, [x1, :got_lo12:payload]\nldr w0, [x1]\n' + exit_code)
        _, symbols, relas = build('data-got', [got], [library])
        assert any(s[0] == b'payload' and s[3] == 0 for s in symbols)
        assert len(relas) == 1 and relas[0][2] == 1025
        identity = assemble('identity', '.globl _start\n.text\n_start: adrp x1, :got:answer\n'
                            'ldr x1, [x1, :got_lo12:answer]\nadrp x2, pointer\nadd x2, x2, :lo12:pointer\n'
                            'ldr x2, [x2]\ncmp x1, x2\nb.ne bad\nblr x1\n' + exit_code +
                            'bad: mov x0, #1\n' + exit_code + '.data\npointer: .quad answer\n')
        _, _, relas = build('pointer-identity', [identity], [library])
        assert sorted(r[2] for r in relas) == [257, 1025]
        both = assemble('both', '.globl _start\n.text\n_start: bl answer\n'
                        'adrp x1, :got:answer\nldr x1, [x1, :got_lo12:answer]\nblr x1\n' + exit_code)
        _, _, relas = build('call-and-got', [both], [library])
        assert len(relas) == 1 and relas[0][2] == 1025, 'call and pointer did not share their eager slot'
        pointer = assemble('pointer', '.globl _start\n.text\n_start: adrp x1, pointer\n'
                           'add x1, x1, :lo12:pointer\nldr x1, [x1]\nldur w0, [x1, #-4]\n' + exit_code +
                           '.data\npointer: .quad payload+4\n')
        _, _, relas = build('pointer-addend', [pointer], [library])
        assert relas[0][2:] == (257, 4)
        weak = assemble('weak', '.weak answer\n.globl _start\n.text\n_start: adrp x1, :got:answer\n'
                        'ldr x1, [x1, :got_lo12:answer]\ncbz x1, absent\nblr x1\n' + exit_code +
                        'absent: mov x0, #42\n' + exit_code)
        build('weak-present', [weak], [library])
        build('weak-absent', [weak])
        weak_call = assemble('weak-call', '.weak answer\n.globl _start\n.text\n_start: bl answer\n' + exit_code)
        build('weak-direct', [weak_call], error='AArch64 R_AARCH64_CALL26 targets an undefined weak symbol')
        weak_answer = assemble('weak-answer', '.text\n.weak answer\n.type answer,%function\nanswer: mov x0, #42\nret\n')
        build('weak-direct-defined', [weak_call, weak_answer])
        _, _, relas = build('weak-direct-import', [weak_call], [library])
        assert len(relas) == 1 and relas[0][2] == 1025
        weak_prel = (repo / 'tests/fixtures/linker/aarch64_weak_prel32.s').read_text(encoding='ascii')
        # A PIE may defer the weak reference, compare against a static LLD link.
        build('weak-prel32', [assemble('weak-prel32', weak_prel)], static_reference=True)
        override = shared('liboverride', 'int payload=1; int answer(void){return payload;}')
        definition = assemble('definition', '.globl payload\n.type payload,%object\n.data\npayload: .word 42\n.size payload,4\n')
        _, symbols, _ = build('main-override', [call, definition], [override])
        assert any(s[0] == b'payload' and s[3] != 0 for s in symbols)
        hidden = assemble('hidden', '.globl payload\n.hidden payload\n.data\npayload: .word 42\n')
        build('hidden', [call, hidden], [override], expected=1)
        versions = shared('libversions', 'int old(void){return 41;} int newer(void){return 42;} '
                          '__asm__(".symver old,answer@OLD"); __asm__(".symver newer,answer@@NEW");', 'OLD {}; NEW {} OLD;')
        _, symbols, _ = build('default-version', [call], [versions])
        assert next(s for s in symbols if s[0] == b'answer')[1][0] == b'NEW'
        old = assemble('old', '.symver imported,answer@OLD\n.globl _start\n.text\n_start: bl imported\n' + exit_code)
        build('old-version', [old], [versions], expected=41)
        frame = assemble('frame', '.globl _start\n.text\n_start: .cfi_startproc\nbl answer\n' + exit_code + '.cfi_endproc\n')
        data, _, _ = build('frame-image', [frame], [library])
        assert any(struct.unpack_from('<I', data, 64 + p * 56)[0] == 0x6474e550
                   for p in range(struct.unpack_from('<H', data, 56)[0]))
        # Recover the scaled LDR offset from its relocated instruction, then write the GOT slot itself.
        protect = assemble('protect', '.globl _start\n.text\n_start: adrp x1, :got:payload\n'
                           '.Lload: ldr x2, [x1, :got_lo12:payload]\nadr x3, .Lload\nldr w3, [x3]\n'
                           'ubfx x3, x3, #10, #12\nadd x1, x1, x3, lsl #3\nstr xzr, [x1]\nmov x0, #1\n' + exit_code)
        build('relro-protection', [protect], [library], expected=139)

        build('missing', [call], error='Undefined ELF symbol')
        build('duplicate', [leaf, leaf], error='defined more than once')
        direct = assemble('direct', '.globl _start\n.text\n_start: adrp x0, payload\nadd x0, x0, :lo12:payload\n' + exit_code)
        build('direct-import', [direct], [library], error='requires a GOT')
        readonly = assemble('readonly', '.globl _start\n.text\n_start: .quad answer\n')
        build('text-relocation', [readonly], [library], error='requires writable storage')
        wrong = assemble('wrong', '.globl _start\n.text\n_start: bl payload\n' + exit_code)
        build('call-data', [wrong], [library], error='requires a function import')
        shifted = assemble('shifted', '.globl _start\n.text\n_start: bl answer+4\n' + exit_code)
        build('call-addend', [shifted], [library], error='requires a zero addend')
        bad_got = assemble('bad-got', '.globl _start\n.text\n_start: adrp x1, :got:payload+8\n'
                           'ldr x1, [x1, :got_lo12:payload+8]\n' + exit_code)
        build('got-addend', [bad_got], [library], error='requires a zero addend')

        run(['docker', 'run', '--rm', '--platform', 'linux/arm64', '--network', 'none',
             '--mount', f'type=bind,source={root},target=/output', '--entrypoint', '/bin/sh', image,
             '-c', 'cp /lib/aarch64-linux-gnu/libc.so.6 /output/libc.so.6'])
        pid = assemble('pid', '.globl _start\n.text\n_start: bl getpid\ncmp x0, #0\nb.le bad\nmov x0, #42\n' +
                       exit_code + 'bad: mov x0, #1\n' + exit_code)
        _, symbols, _ = build('libc-image', [pid], [root / 'libc.so.6'])
        assert next(s for s in symbols if s[0] == b'getpid')[1][0].startswith(b'GLIBC_')
        run([compiler, source, '--backend=machine', '--target=aarch64-unknown-linux-gnu', opt,
             '-c', '-o', root / 'native-helper.o'], local=True)
        run([compiler, repo / 'tests/linker/test_elf_aarch64_plan.wl', '--backend=machine',
             '--target=aarch64-unknown-linux-gnu', opt, '-c', '-o', root / 'native-plan.o'], local=True)
        run(['docker', 'run', '--rm', '--platform', 'linux/arm64', '--network', 'none',
             '--mount', f'type=bind,source={root},target=/inputs,readonly', '--entrypoint', '/bin/sh', image,
             '-c', 'clang /inputs/native-plan.o -lm -o /tmp/plan && /tmp/plan && '
             'clang /inputs/native-helper.o -lm -o /tmp/helper && '
             '/tmp/helper /tmp/linked /lib/ld-linux-aarch64.so.1 /inputs/call.o --shared /inputs/libanswer.so && '
             'cmp /tmp/linked /inputs/call-image && '
             'chmod 755 /tmp/linked && LD_LIBRARY_PATH=/inputs /tmp/linked; result=$?; test "$result" = 42'], timeout=120)
        checks += 1
    print(f'PASS: AArch64 dynamic ELF {opt}, {checks} checks, {references} LLD references, {executions} executions')


if __name__ == '__main__':
    check_images(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else '-O0')
