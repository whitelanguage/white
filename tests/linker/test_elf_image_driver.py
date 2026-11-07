"""Link static ELF images on the host, optionally execute them in Linux Docker."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_images(compiler, clang, docker_image=None, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-images-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)
        helper = root / 'link.exe'
        child = subprocess.run([str(compiler), str(repo / 'tests/linker/test_elf_image.wl'),
                                '--backend=machine', '--linker=white', opt, '-o', str(helper)],
                               cwd=repo, env=env, capture_output=True, timeout=60)
        assert child.returncode == 0, child.stdout + child.stderr

        def assemble(name, source):
            path = root / (name + '.s')
            path.write_text(source, encoding='ascii')
            obj = path.with_suffix('.o')
            child = subprocess.run([str(clang), '--target=x86_64-unknown-linux-gnu', '-c',
                                    str(path), '-o', str(obj)], capture_output=True, timeout=30)
            assert child.returncode == 0, child.stdout + child.stderr
            return obj

        def build(name, inputs, success=True, needle=''):
            nonlocal checks
            output = root / name
            if not success:
                output.write_bytes(b'old image')
            child = subprocess.run([str(helper), str(output), *map(str, inputs)],
                                   env=env, cwd=repo, capture_output=True, timeout=30)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, message
            assert needle in message, message
            assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
            if not success:
                assert output.read_bytes() == b'old image'
            else:
                data = output.read_bytes()
                phoff = struct.unpack_from('<Q', data, 32)[0]
                count = struct.unpack_from('<H', data, 56)[0]
                headers = [struct.unpack_from('<IIQQQQQQ', data, phoff + p * 56) for p in range(count)]
                assert not any(p[0] == 3 for p in headers), 'unexpected interpreter'
                assert any(p[0] == 0x6474E551 and p[1] == 6 for p in headers)
                assert not any(p[0] == 1 and p[1] & 3 == 3 for p in headers), 'writable executable segment'
                for p in headers:
                    if p[0] == 1:
                        assert p[5] <= p[6] and p[2] % p[7] == p[3] % p[7]
                        assert p[2] + p[5] <= len(data)
                if docker_image:
                    # Copy into the container before chmod, the host mount stays read-only.
                    child = subprocess.run(['docker', 'run', '--rm', '--network', 'none',
                                            '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                            '--entrypoint', '/bin/sh', docker_image, '-c',
                                            f'cp /inputs/{name} /tmp/elf-test && chmod 755 /tmp/elf-test && /tmp/elf-test'],
                                           capture_output=True, timeout=30)
                    assert child.returncode == 42, (child.returncode, child.stdout, child.stderr)
            checks += 1
            return output

        exit_code = '.globl _start\n.text\n_start:\n mov $42,%edi\n mov $60,%eax\n syscall\n'
        entry = assemble('entry', exit_code)
        build('leaf', [entry])
        caller = assemble('caller', '.globl _start\n.text\n_start:\n call answer\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        answer = assemble('answer', '.globl answer\n.text\nanswer:\n mov $42,%eax\n ret\n')
        build('call', [caller, answer])
        build('reverse-call', [answer, caller])
        build('missing', [caller], False, 'Undefined ELF symbol')
        build('duplicate', [entry, entry], False, 'defined more than once')
        build('no-entry', [answer], False, 'entry symbol')
        weak = assemble('weak', '.weak answer\n.text\nanswer:\n mov $1,%eax\n ret\n')
        build('strong-first', [caller, answer, weak])
        build('weak-first', [weak, caller, answer])
        bss = assemble('bss', '.globl _start\n.text\n_start:\n'
                       ' mov pointer(%rip),%rax\n movl $42,(%rax)\n mov (%rax),%edi\n'
                       ' mov $60,%eax\n syscall\n.data\npointer: .quad storage\n.bss\n'
                       '.p2align 4\nstorage: .zero 1048576\n')
        output = build('data-bss', [bss])
        assert output.stat().st_size < 16384, 'BSS was stored in the file'
        read_only = assemble('read-only', '.globl _start\n.text\n_start:\n'
                             ' mov value(%rip),%edi\n mov $60,%eax\n syscall\n.section .rodata\nvalue: .long 42\n')
        build('read-only', [read_only])
        absolute = assemble('absolute', '.globl _start\n.text\n_start:\n'
                            ' mov $answer,%edi\n mov $60,%eax\n syscall\n.globl answer\n.set answer,42\n')
        build('absolute', [absolute])
        common = assemble('common', '.comm storage,8,8\n' + exit_code)
        build('common', [common], False, 'common symbols')
        tls = assemble('tls', '.section .tbss,"awT",@nobits\nvalue: .zero 8\n' + exit_code)
        build('tls', [tls], False, 'TLS')
        wx = assemble('wx', '.section .text.wx,"awx",@progbits\n' + exit_code.replace('.text\n', ''))
        build('wx', [wx], False, 'Writable executable')
        got = assemble('got', '.globl _start\n.text\n_start:\n mov answer@GOTPCREL(%rip),%rax\n ret\n')
        build('got', [got, answer], False, 'Unsupported x86-64 ELF relocation')
        overflow = assemble('overflow', '.globl _start\n.text\n_start:\n mov $answer,%edi\n'
                            ' mov $60,%eax\n syscall\n')
        high = assemble('high', '.globl answer\n.set answer,0x100000000\n')
        build('overflow', [overflow, high], False, '32-bit relocation overflow')
        signed = assemble('signed', '.globl _start\n.text\n_start:\n mov $negative,%rax\n'
                          ' add $43,%eax\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        negative = assemble('negative', '.globl negative\n.set negative,-1\n')
        build('signed-absolute', [signed, negative])
        wrapped = assemble('wrapped', '.globl _start\n.text\n_start:\n mov value(%rip),%eax\n'
                           ' mov %eax,%edi\n mov $60,%eax\n syscall\n.data\nvalue: .quad negative + 43\n')
        build('wrapped-absolute', [wrapped, negative])
        weak_null = assemble('weak-null', '.weak absent\n.globl _start\n.text\n_start:\n'
                             ' movabs $absent,%rax\n add $42,%eax\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        build('weak-zero', [weak_null])
        field = bytearray(entry.read_bytes())
        headers = struct.unpack_from('<Q', field, 40)[0]
        count = struct.unpack_from('<H', field, 60)[0]
        for i in range(count):
            if struct.unpack_from('<I', field, headers + i * 64 + 4)[0] == 1:
                if struct.unpack_from('<Q', field, headers + i * 64 + 8)[0] & 4:
                    struct.pack_into('<Q', field, headers + i * 64 + 32, 0)
                    break
        damaged = root / 'entry-end.o'
        damaged.write_bytes(field)
        build('entry-end', [damaged], False, 'initialized executable storage')
        executable_stack = assemble('exec-stack', exit_code + '.section .note.GNU-stack,"x",@progbits\n')
        build('exec-stack', [executable_stack], False, 'Executable ELF stacks')
        if docker_image:
            # The helper still needs libc startup, only its output is linked by White here.
            native = root / 'native-helper.o'
            child = subprocess.run([str(compiler), str(repo / 'tests/linker/test_elf_image.wl'),
                                    '--backend=machine', '--target=x86_64-unknown-linux-gnu',
                                    opt, '-c', '-o', str(native)], cwd=repo, env=env,
                                   capture_output=True, timeout=60)
            assert child.returncode == 0, child.stdout + child.stderr
            child = subprocess.run(['docker', 'run', '--rm', '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                    '--entrypoint', '/bin/sh', docker_image, '-c',
                                    'clang /inputs/native-helper.o -lm -o /tmp/helper && '
                                    '/tmp/helper && /tmp/helper /tmp/linked /inputs/caller.o /inputs/answer.o && '
                                    'chmod 755 /tmp/linked && /tmp/linked'],
                                   capture_output=True, timeout=60)
            assert child.returncode == 42, (child.returncode, child.stdout, child.stderr)
            assert child.stdout.count(b'PASS: ELF static image') == 2, child.stdout
            checks += 1
        print(f'PASS: ELF static images ({checks} checks, Linux execution={bool(docker_image)})')


if __name__ == '__main__':
    check_images(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(),
                 sys.argv[3] if len(sys.argv) > 3 else None, sys.argv[4] if len(sys.argv) > 4 else '-O0')
