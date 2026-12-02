"""Exercise White ELF unwind indexes through libgcc, backtrace and independent links."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

from test_elf_dynamic_image_driver import inspect_dynamic_sections


def check_frames(compiler, clang, docker_image, opt='-O0', arm_image=None):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env['WL_PATH'] = str(repo)
    checks = executions = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-frames-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, success=True, timeout=90):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env, capture_output=True, timeout=timeout)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        def docker(script, expected=0, image=None, platform='linux/amd64'):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs', '--entrypoint', '/bin/sh',
                                    image or docker_image, '-c', script], capture_output=True, timeout=120)
            assert child.returncode == expected, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout

        helper = root / 'helper.exe'
        run([compiler, repo / 'tests/linker/test_elf_startup.wl', '--backend=machine', '--linker=white', opt, '-o', helper])
        assert 'PASS:' in run([helper])
        start = root / 'start.o'
        run([helper, start])
        docker('cp /lib/x86_64-linux-gnu/libc.so.6 /inputs/; cp /lib/x86_64-linux-gnu/libgcc_s.so.1 /inputs/; '
               'cd /inputs; ar x /usr/lib/x86_64-linux-gnu/libc_nonshared.a atexit.oS')
        libraries = [root / 'libc.so.6', root / 'libgcc_s.so.1']
        interpreter = '/lib64/ld-linux-x86-64.so.2'

        def obj(name, source, optimization='-O2', assembly=False):
            path = root / (name + ('.s' if assembly else '.c'))
            path.write_text(source, encoding='ascii')
            output = path.with_suffix('.o')
            run([clang, '--target=x86_64-unknown-linux-gnu', '-fPIC', '-fno-addrsig',
                 *([] if assembly else [optimization, '-fomit-frame-pointer', '-fno-optimize-sibling-calls']),
                 '-c', path, '-o', output])
            return output

        def inspect(path):
            nonlocal checks
            raw = path.read_bytes()
            ph_at = struct.unpack_from('<Q', raw, 32)[0]
            count = struct.unpack_from('<H', raw, 56)[0]
            ph = [struct.unpack_from('<IIQQQQQQ', raw, ph_at + i * 56) for i in range(count)]
            dynamic = next(p for p in ph if p[0] == 2)
            tags = dict(struct.unpack_from('<QQ', raw, at) for at in
                        range(dynamic[2], dynamic[2] + dynamic[5], 16))
            inspect_dynamic_sections(raw, ph, tags)
            loads = [p for p in ph if p[0] == 1]
            hdr = next(p for p in ph if p[0] == 0x6474e550)
            assert hdr[1] == 4 and hdr[7] == 4 and hdr[5] == hdr[6]
            assert any(p[1] == 4 and p[3] <= hdr[3] and hdr[3] + hdr[5] <= p[3] + p[5] for p in loads)
            assert raw[hdr[2]:hdr[2] + 4] == b'\x01\x1b\x03\x3b'
            size = struct.unpack_from('<I', raw, hdr[2] + 8)[0]
            assert hdr[5] == 12 + size * 8

            def file_at(address, length=1):
                p = next(p for p in loads if p[3] <= address and address + length <= p[3] + p[5])
                return p[2] + address - p[3]

            storage = hdr[3] + 4 + struct.unpack_from('<i', raw, hdr[2] + 4)[0]
            at = file_at(storage)
            records = {}
            while True:
                length = struct.unpack_from('<I', raw, at)[0]
                if not length:
                    break
                assert length >= 4 and length % 4 == 0
                identity = struct.unpack_from('<I', raw, at + 4)[0]
                records[at] = identity
                if identity:
                    assert records.get(at + 4 - identity) == 0
                at += length + 4
            rows = []
            for i in range(size):
                pc, frame = struct.unpack_from('<ii', raw, hdr[2] + 12 + i * 8)
                pc += hdr[3]
                frame += hdr[3]
                fde = file_at(frame, 16)
                assert records[fde] != 0
                assert any(p[1] & 1 and p[3] <= pc < p[3] + p[5] for p in loads)
                rows.append(pc)
            assert rows == sorted(set(rows)) and size == sum(bool(v) for v in records.values())
            checks += 1
            return size

        def link(name, objects, expected=b'PASS: native unwind\n', error=''):
            nonlocal checks, executions
            image = root / name
            image.write_bytes(b'previous output')
            message = run([helper, image, interpreter, *objects, '--shared', *libraries], success=not error)
            assert 'InternalCompilerError' not in message and 'RuntimeError' not in message, message
            if error:
                assert error in message and image.read_bytes() == b'previous output', message
                checks += 1
                return None
            frame_count = inspect(image)
            reference = root / (name + '.lld')
            run([linker, '-m', 'elf_x86_64', '--no-relax', '--eh-frame-hdr', '--export-dynamic', '-e', '_start',
                 '--dynamic-linker=' + interpreter, '-z', 'now', start, *objects, *libraries, '-o', reference])
            inputs = ' '.join('/inputs/' + part.name for part in (start, *objects, *libraries))
            docker('ld -m elf_x86_64 --no-relax --eh-frame-hdr --export-dynamic -e _start --dynamic-linker=' + interpreter +
                   ' -z now ' + inputs + ' -o /inputs/' + name + '.gnu')
            for path in (image, reference, root / (name + '.gnu')):
                output = docker('ulimit -c 0; cp /inputs/' + path.name + ' /tmp/frame-run; chmod 755 /tmp/frame-run; '
                                'LD_LIBRARY_PATH=/inputs /tmp/frame-run', 42)
                assert output == expected, (path.name, output, expected)
                executions += 1
            checks += 1
            return frame_count

        bottom = obj('bottom', '''
extern int backtrace(void **, int);
extern void *_Unwind_Find_FDE(void *, void *);
__attribute__((noinline)) int bottom(void) {
    void *frames[16], *bases[3];
    if (!_Unwind_Find_FDE((void *)bottom, bases) || bases[2] != (void *)bottom) return 1;
    if (backtrace(frames, 16) < 5) return 2;
    return 42;
}
''')
        main = obj('main', '''
extern int bottom(void);
extern long write(int,const void*,unsigned long);
__attribute__((noinline)) int middle(void) { volatile int result = bottom(); return result; }
int main(void) { int result = middle(); if (result == 42) write(1,"PASS: native unwind\\n",20); return result; }
''')
        assert link('unwind', [bottom, main]) == 3
        assert link('reversed', [main, bottom]) == 3
        # Clang's unoptimized prologue uses a different CFI program, neither program is rewritten.
        debug = obj('debug', '''
extern int bottom(void);
extern long write(int,const void*,unsigned long);
int main(void) { int result = bottom(); if (result == 42) write(1,"PASS: native unwind\\n",20); return result; }
''', '-O0')
        link('unoptimized', [bottom, debug])

        # Exercise the actual glibc archive wrapper and its hidden dso-handle dependency.
        exit_main = obj('exit-main', '''
extern int atexit(void (*)(void));
extern long write(int,const void*,unsigned long);
static void cleanup(void) { write(1,"exit\\n",5); }
int main(void) { if (atexit(cleanup)) return 1; write(1,"PASS: atexit\\n",13); return 42; }
''')
        link('atexit', [exit_main, root / 'atexit.oS'], expected=b'PASS: atexit\nexit\n')

        # A terminator in an intermediate contribution must not hide the next object's FDEs.
        terminal = obj('terminal', '.text\n.globl terminal\nterminal:\nret\n'
                       '.section .eh_frame,"a",@progbits\n.long 20,0\n.byte 1\n.asciz "zR"\n'
                       '.byte 1,0x78,16,1,0x1b,0x0c,7,8,0x90,1,0,0\n'
                       '.long 20,28\n.long terminal-.\n.long 1,0,0\n.long 0\n', assembly=True)
        link('terminated', [terminal, bottom, main])

        # Empty augmentation defaults to absolute pointers, version 3 has a LEB128 return register.
        absolute = obj('absolute', '.text\n.globl absolute_frame\nabsolute_frame:\nret\n'
                       '.section .eh_frame,"a",@progbits\n.balign 8\n.long 16,0\n'
                       '.byte 3,0,1,0x78,16,0x0c,7,8,0x90,1,0,0\n'
                       '.long 28,24\n.quad absolute_frame\n.quad 1\n.long 0,0\n', assembly=True)
        abs_main = obj('abs-main', '''
extern void absolute_frame(void);
extern void *_Unwind_Find_FDE(void *, void *);
extern long write(int,const void*,unsigned long);
int main(void) {
    void *bases[3];
    if (!_Unwind_Find_FDE((void *)absolute_frame, bases) || bases[2] != (void *)absolute_frame) return 1;
    write(1,"PASS: absolute FDE\\n",19);
    return 42;
}
''')
        link('absolute', [absolute, abs_main], expected=b'PASS: absolute FDE\n')

        raw = bottom.read_bytes()
        sh_at = struct.unpack_from('<Q', raw, 40)[0]
        sh_num = struct.unpack_from('<H', raw, 60)[0]
        sections = [struct.unpack_from('<IIQQQQIIQQ', raw, sh_at + i * 64) for i in range(sh_num)]
        names = sections[struct.unpack_from('<H', raw, 62)[0]]
        strings = raw[names[4]:names[4] + names[5]]
        frame_index = next(i for i, s in enumerate(sections) if strings[s[0]:].split(b'\0', 1)[0] == b'.eh_frame')
        frame = sections[frame_index]
        for number, (offset, fmt, value, error) in enumerate((
            (0, '<I', 0xffffffff, 'DWARF64 ELF unwind records are not supported'),
            (0, '<I', 0x100000, 'Invalid ELF unwind record length'),
            (8, '<B', 4, 'Unsupported ELF CIE version'),
            (10, '<B', ord('P'), 'Unsupported ELF CIE augmentation'),
            (16, '<B', 0x3b, 'Unsupported ELF FDE pointer encoding'),
            (28, '<I', 27, 'ELF FDE does not reference an earlier CIE'),
        )):
            broken = bytearray(raw)
            struct.pack_into(fmt, broken, frame[4] + offset, value)
            path = root / ('broken-' + str(number) + '.o')
            path.write_bytes(broken)
            link('bad-output', [path, main], error=error)
        relocation = next(s for s in sections if s[1] == 4 and s[7] == frame_index)
        broken = bytearray(raw)
        struct.pack_into('<Q', broken, relocation[4], 4)
        path = root / 'bad-relocation.o'
        path.write_bytes(broken)
        link('bad-relocation-output', [path, main], error='Unsupported ELF unwind relocation field')

        hosts = [('x64', 'x86_64-unknown-linux-gnu', docker_image, 'linux/amd64')]
        if arm_image:
            hosts.append(('arm64', 'aarch64-unknown-linux-gnu', arm_image, 'linux/arm64'))
        for label, target, container, platform in hosts:
            native_obj = root / (label + '-helper.o')
            run([compiler, repo / 'tests/linker/test_elf_startup.wl', '--backend=machine', '--target=' + target,
                 opt, '-c', '-o', native_obj])
            docker('set -eu; clang /inputs/' + native_obj.name + ' -lm -o /tmp/frame-helper; /tmp/frame-helper; '
                   '/tmp/frame-helper /inputs/native-' + label + ' ' + interpreter +
                   ' /inputs/bottom.o /inputs/main.o --shared /inputs/libc.so.6 /inputs/libgcc_s.so.1',
                   image=container, platform=platform)
            assert (root / ('native-' + label)).read_bytes() == (root / 'unwind').read_bytes()
            checks += 1
    print(f'PASS: ELF unwind {opt}: {checks} checks, {executions} native runs with LLD/GNU ld references')


if __name__ == '__main__':
    check_frames(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3],
                 sys.argv[4] if len(sys.argv) > 4 else '-O0', sys.argv[5] if len(sys.argv) > 5 else None)
