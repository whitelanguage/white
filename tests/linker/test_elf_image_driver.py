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
    references = 0
    reference_linker = Path(clang).with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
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

        def build(name, inputs, success=True, needle='', exit_status=42, no_relax=False, compare=True):
            nonlocal checks, references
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
                reference = None
                if compare and reference_linker.is_file():
                    reference = root / (name + '.reference')
                    options = ['--no-relax'] if no_relax else []
                    child = subprocess.run([str(reference_linker), '-m', 'elf_x86_64', '-e', '_start', *options,
                                            *map(str, inputs), '-o', str(reference)],
                                           capture_output=True, timeout=30)
                    assert child.returncode == 0, child.stdout + child.stderr
                    references += 1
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
                    programs = [output] if reference is None else [output, reference]
                    for program in programs:
                        child = subprocess.run(['docker', 'run', '--rm', '--network', 'none',
                                                '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                                '--entrypoint', '/bin/sh', docker_image, '-c',
                                                f'cp /inputs/{program.name} /tmp/elf-test && chmod 755 /tmp/elf-test && /tmp/elf-test'],
                                               capture_output=True, timeout=30)
                        assert child.returncode == exit_status, (program.name, child.returncode, child.stdout, child.stderr)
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
        common_start = assemble('common-start', '.globl _start\n.text\n_start:\n'
                                ' lea storage(%rip),%rax\n test $255,%eax\n jnz bad\n'
                                ' cmpl $0,60(%rax)\n jne bad\n movl $42,60(%rax)\n'
                                ' mov 60(%rax),%edi\n mov $60,%eax\n syscall\n'
                                'bad: mov $1,%edi\n mov $60,%eax\n syscall\n')
        common_small = assemble('common-small', '.comm storage,8,256\n')
        common_large = assemble('common-large', '.comm storage,64,8\n')
        merged = build('merged-common', [common_start, common_small, common_large])
        data = merged.read_bytes()
        headers = [struct.unpack_from('<IIQQQQQQ', data, 64 + p * 56)
                   for p in range(struct.unpack_from('<H', data, 56)[0])]
        assert any(p[0] == 1 and p[1] == 6 and p[5] == 0 and p[6] == 64 for p in headers)
        build('reverse-common', [common_large, common_small, common_start])
        common_read = assemble('common-read', '.globl _start\n.text\n_start:\n'
                               ' mov storage(%rip),%edi\n mov $60,%eax\n syscall\n')
        strong_data = assemble('strong-data', '.globl storage\n.data\nstorage: .long 42\n')
        build('strong-over-common', [common_read, common_small, strong_data])
        build('common-after-strong', [strong_data, common_small, common_read])
        weak_data = assemble('weak-data', '.weak storage\n.data\nstorage: .long 1\n')
        build('common-over-weak', [weak_data, common_start, common_small, common_large])
        build('weak-after-common', [common_start, common_small, common_large, weak_data])
        huge_common = assemble('huge-common', '.comm storage,2147483647,8\n')
        build('common-span', [entry, huge_common], False, 'COMMON exceeds')
        big_align = assemble('big-align', '.comm storage,8,2097152\n')
        build('common-alignment', [entry, big_align], False, 'COMMON exceeds')
        # An overridden COMMON does not allocate, even when its declaration exceeds our image limit.
        build('unused-common', [common_read, huge_common, strong_data])

        def rebind_common(name, obj, binding=0):
            data = bytearray(obj.read_bytes())
            shoff = struct.unpack_from('<Q', data, 40)[0]
            sections = [struct.unpack_from('<IIQQQQIIQQ', data, shoff + s * 64)
                        for s in range(struct.unpack_from('<H', data, 60)[0])]
            for table, section in enumerate(sections):
                if section[1] != 2:
                    continue
                symbols = [bytearray(data[p:p + 24]) for p in range(section[4], section[4] + section[5], 24)]
                for symbol in symbols:
                    if struct.unpack_from('<H', symbol, 6)[0] == 0xFFF2:
                        symbol[4] = binding << 4 | (symbol[4] & 15)
                order = sorted(range(len(symbols)), key=lambda i: symbols[i][4] >> 4 != 0)
                remap = {old: new for new, old in enumerate(order)}
                data[section[4]:section[4] + section[5]] = b''.join(symbols[i] for i in order)
                struct.pack_into('<I', data, shoff + table * 64 + 44,
                                 sum(symbol[4] >> 4 == 0 for symbol in symbols))
                for relocation in sections:
                    if relocation[1] == 4 and relocation[6] == table:
                        for at in range(relocation[4], relocation[4] + relocation[5], 24):
                            info = struct.unpack_from('<Q', data, at + 8)[0]
                            struct.pack_into('<Q', data, at + 8, remap[info >> 32] << 32 | (info & 0xFFFFFFFF))
            output = root / (name + '.o')
            output.write_bytes(data)
            return output

        build('raw-local-common', [entry, rebind_common('localized-common', common_small)],
              False, 'Local ELF COMMON')
        build('raw-weak-common', [entry, rebind_common('weak-common', common_small, 2)],
              False, 'Weak ELF COMMON')
        local_first = assemble('local-first', '.local storage\n.comm storage,8,8\n.globl _start\n.text\n_start:\n'
                               ' movl $42,storage(%rip)\n call other\n mov storage(%rip),%edi\n'
                               ' mov $60,%eax\n syscall\n')
        local_second = assemble('local-second', '.local storage\n.comm storage,8,8\n.globl other\n.text\nother:\n'
                                ' movl $1,storage(%rip)\n ret\n')
        build('local-bss-distinct', [local_first, local_second])

        def comdat(name, value):
            return assemble(name, '.globl answer\n'
                            '.section .text.answer,"axG",@progbits,answer,comdat\n'
                            'answer: mov local_data(%rip),%eax\n ret\n'
                            '.section .rodata.answer,"aG",@progbits,answer,comdat\n'
                            f'local_data: .long {value}\n')

        good_group = comdat('good-group', 42)
        bad_group = comdat('bad-group', 1)
        build('comdat-first', [caller, good_group, bad_group])
        build('comdat-reverse', [caller, bad_group, good_group], exit_status=1)
        # The whole discarded group contains an undefined reference which must never be relocated.
        dropped = assemble('dropped-group', '.globl answer\n'
                           '.section .text.answer,"axG",@progbits,answer,comdat\n'
                           'answer: call absent\n ret\n.text\n.zero 16\n')
        build('comdat-discarded-relocation', [good_group, caller, dropped])
        # Ordinary code in the losing object may still call the winning global definition.
        outside = assemble('outside-group', '.globl answer\n'
                           '.section .text.answer,"axG",@progbits,answer,comdat\n'
                           'answer: mov $1,%eax\n ret\n.text\n.globl _start\n_start:\n'
                           ' call answer\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        build('comdat-global-redirect', [good_group, outside])
        # A local reference cannot be redirected by its name to a different object's local symbol.
        local_ref = assemble('local-discarded', '.globl answer\n'
                             '.section .text.answer,"axG",@progbits,answer,comdat\n'
                             'answer: ret\nlocal_label: ret\n.text\n.globl _start\n_start:\n'
                             ' call local_label\n ret\n')
        build('comdat-local-reference', [good_group, local_ref], False, 'discarded local symbol')
        missing_member = assemble('missing-member', '.globl answer,only_loser\n'
                                  '.section .text.answer,"axG",@progbits,answer,comdat\n'
                                  'answer: ret\nonly_loser: ret\n.text\n.globl _start\n_start:\n'
                                  ' call only_loser\n ret\n')
        build('comdat-missing-global', [good_group, missing_member], False, 'Undefined ELF symbol')
        build('comdat-strong-conflict', [caller, good_group, answer], False, 'defined more than once')
        local_signature = assemble('local-signature', '.local group_key\n.set group_key,0\n.globl answer\n'
                                   '.section .text.answer,"axG",@progbits,group_key,comdat\n'
                                   'answer: mov $42,%eax\n ret\n')
        build('comdat-local-signature', [caller, local_signature, local_signature])
        ungrouped = bytearray(good_group.read_bytes())
        shoff = struct.unpack_from('<Q', ungrouped, 40)[0]
        for s in range(struct.unpack_from('<H', ungrouped, 60)[0]):
            if struct.unpack_from('<I', ungrouped, shoff + s * 64 + 4)[0] == 17:
                group_at = struct.unpack_from('<Q', ungrouped, shoff + s * 64 + 24)[0]
                struct.pack_into('<I', ungrouped, group_at, 0)
        non_comdat = root / 'non-comdat.o'
        non_comdat.write_bytes(ungrouped)
        build('ordinary-groups', [caller, non_comdat, non_comdat], False, 'defined more than once')
        # Invalid group ownership must not silently remove the relocation of an ordinary section.
        split_target = bytearray(dropped.read_bytes())
        shoff = struct.unpack_from('<Q', split_target, 40)[0]
        for s in range(struct.unpack_from('<H', split_target, 60)[0]):
            if struct.unpack_from('<I', split_target, shoff + s * 64 + 4)[0] == 4:
                struct.pack_into('<I', split_target, shoff + s * 64 + 44, 2)
        split_object = root / 'split-target.o'
        split_object.write_bytes(split_target)
        build('comdat-relocation-target', [entry, good_group, split_object], False, 'retained target')
        tls = assemble('tls', '.section .tbss,"awT",@nobits\nvalue: .zero 8\n' + exit_code)
        build('tls', [tls], False, 'TLS')
        wx = assemble('wx', '.section .text.wx,"awx",@progbits\n' + exit_code.replace('.text\n', ''))
        build('wx', [wx], False, 'Writable executable')
        got = assemble('got', '.globl _start\n.text\n_start:\n mov answer@GOTPCREL(%rip),%rax\n'
                       ' call *%rax\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        output = build('got', [got, answer], no_relax=True)
        data = output.read_bytes()
        assert data[4096:4099] == b'\x48\x8b\x05', 'GOT load was unexpectedly relaxed'
        address = 4198400 + 7 + struct.unpack_from('<i', data, 4099)[0]
        headers = [struct.unpack_from('<IIQQQQQQ', data, 64 + p * 56)
                   for p in range(struct.unpack_from('<H', data, 56)[0])]
        segment = next(p for p in headers if p[0] == 1 and p[3] <= address < p[3] + p[6])
        assert segment[1] == 4 and segment[5] == 8, 'static GOT should be one read-only slot'
        target = struct.unpack_from('<Q', data, segment[2] + address - segment[3])[0]
        assert 4198400 < target < 4198400 + 128, 'GOT entry does not point to answer'
        indirect = assemble('got-indirect', '.globl _start\n.text\n_start:\n call *answer@GOTPCREL(%rip)\n'
                            ' mov %eax,%edi\n mov $60,%eax\n syscall\n')
        build('got-indirect', [indirect, answer], no_relax=True)
        # GOTPCRELX permits relaxation, it also has the ordinary GOTPCREL interpretation.
        ordinary_got = bytearray(got.read_bytes())
        shoff = struct.unpack_from('<Q', ordinary_got, 40)[0]
        for s in range(struct.unpack_from('<H', ordinary_got, 60)[0]):
            if struct.unpack_from('<I', ordinary_got, shoff + s * 64 + 4)[0] == 4:
                at, size = struct.unpack_from('<QQ', ordinary_got, shoff + s * 64 + 24)
                for r in range(at, at + size, 24):
                    if struct.unpack_from('<I', ordinary_got, r + 8)[0] in (41, 42):
                        struct.pack_into('<I', ordinary_got, r + 8, 9)
        plain_got = root / 'got-plain.o'
        plain_got.write_bytes(ordinary_got)
        build('got-unrelaxable', [plain_got, answer], no_relax=True)
        twice = assemble('got-twice', '.globl _start\n.text\n_start:\n'
                         ' mov answer@GOTPCREL(%rip),%rax\n mov answer@GOTPCREL(%rip),%rcx\n'
                         ' cmp %rax,%rcx\n jne bad\n call *%rax\n mov %eax,%edi\n'
                         ' mov $60,%eax\n syscall\nbad: mov $1,%edi\n mov $60,%eax\n syscall\n')
        duplicated = build('got-one-slot-per-global', [twice, answer], no_relax=True).read_bytes()
        first_slot = 4198400 + 7 + struct.unpack_from('<i', duplicated, 4099)[0]
        second_slot = 4198400 + 14 + struct.unpack_from('<i', duplicated, 4106)[0]
        assert first_slot == second_slot, 'duplicate GOT entries for one resolved symbol'
        weak_got = assemble('got-weak', '.weak absent\n.globl _start\n.text\n_start:\n'
                            ' mov absent@GOTPCREL(%rip),%rax\n test %rax,%rax\n jne bad\n'
                            ' mov $42,%edi\n mov $60,%eax\n syscall\n'
                            'bad: mov $1,%edi\n mov $60,%eax\n syscall\n')
        build('got-weak-zero', [weak_got], no_relax=True)
        build('got-missing', [got], False, 'Undefined ELF symbol')
        got_common = assemble('got-common', '.globl _start\n.comm storage,1048576,16\n.text\n_start:\n'
                              ' mov storage@GOTPCREL(%rip),%rax\n cmpl $0,(%rax)\n jne bad\n'
                              ' movl $42,(%rax)\n mov (%rax),%edi\n mov $60,%eax\n syscall\n'
                              'bad: mov $1,%edi\n mov $60,%eax\n syscall\n')
        assert build('got-common', [got_common], no_relax=True).stat().st_size < 16384
        local_start = assemble('got-local-start', '.globl _start\n.text\n_start:\n call left\n'
                               ' push %rax\n call right\n pop %rcx\n add %ecx,%eax\n'
                               ' mov %eax,%edi\n mov $60,%eax\n syscall\n')
        locals = [assemble('got-' + fn, f'.globl {fn}\n.text\n{fn}: mov value@GOTPCREL(%rip),%rax\n'
                           ' mov (%rax),%eax\n ret\n.data\nvalue: .long 21\n') for fn in ('left', 'right')]
        build('got-object-local-identity', [local_start, *locals], no_relax=True)
        global_users = [assemble('got-global-' + fn, f'.globl {fn}\n.text\n{fn}: mov shared@GOTPCREL(%rip),%rax\n'
                                ' mov (%rax),%eax\n ret\n') for fn in ('left', 'right')]
        shared = assemble('got-shared', '.globl shared\n.data\nshared: .long 21\n')
        same_global = build('got-cross-object-dedup', [local_start, *global_users, shared], no_relax=True).read_bytes()
        headers = [struct.unpack_from('<IIQQQQQQ', same_global, 64 + p * 56)
                   for p in range(struct.unpack_from('<H', same_global, 56)[0])]
        assert next(p for p in headers if p[0] == 1 and p[1] == 4)[5] == 8
        upper = assemble('got-upper-half', '.globl _start\n.text\n_start:\n'
                         ' movl high@GOTPCREL+4(%rip),%eax\n mov %eax,%edi\n mov $60,%eax\n syscall\n'
                         '.globl high\n.set high,0x2a00000000\n')
        build('got-nonstandard-addend', [upper], no_relax=True)
        negative_got = assemble('got-negative', '.globl _start\n.text\n_start:\n'
                                ' mov negative@GOTPCREL(%rip),%rax\n cmp $-1,%rax\n jne bad\n'
                                ' add $43,%eax\n mov %eax,%edi\n mov $60,%eax\n syscall\n'
                                'bad: mov $1,%edi\n mov $60,%eax\n syscall\n'
                                '.globl negative\n.set negative,-1\n')
        build('got-full-width-absolute', [negative_got], no_relax=True)
        debug_got = assemble('got-debug', exit_code + '.section .debug_info\n.long missing@GOTPCREL\n')
        # White strips non-allocated input, LLD diagnoses this non-ABS debug relocation.
        assert build('got-nonallocated-reference', [debug_got], compare=False).read_bytes() == (root / 'leaf').read_bytes()
        for name, addend in [('got-positive-overflow', 2**31), ('got-negative-overflow', -2**31 - 65536)]:
            damaged = bytearray(plain_got.read_bytes())
            headers_at = struct.unpack_from('<Q', damaged, 40)[0]
            for s in range(struct.unpack_from('<H', damaged, 60)[0]):
                if struct.unpack_from('<I', damaged, headers_at + s * 64 + 4)[0] == 4:
                    at = struct.unpack_from('<Q', damaged, headers_at + s * 64 + 24)[0]
                    struct.pack_into('<q', damaged, at + 16, addend)
            obj = root / (name + '.o')
            obj.write_bytes(damaged)
            build(name, [obj, answer], False, 'signed 32-bit relocation overflow')
        got_dropped = assemble('got-discarded', '.globl answer\n'
                               '.section .text.answer,"axG",@progbits,answer,comdat\n'
                               'answer: mov missing@GOTPCREL(%rip),%rax\n ret\n')
        build('got-discarded-demand', [caller, good_group, got_dropped], no_relax=True)
        got_local_ref = assemble('got-local-discarded', '.globl answer\n'
                                 '.section .text.answer,"axG",@progbits,answer,comdat\n'
                                 'answer: ret\nlocal_label: ret\n.text\n.globl _start\n_start:\n'
                                 ' mov local_label@GOTPCREL(%rip),%rax\n ret\n')
        build('got-dangling-local', [good_group, got_local_ref], False, 'discarded local symbol')
        unsupported_got = assemble('got-base', '.globl _start\n.text\n_start:\n'
                                   ' lea _GLOBAL_OFFSET_TABLE_(%rip),%rax\n ret\n')
        build('got-base-unsupported', [unsupported_got], False, 'Unsupported x86-64 ELF relocation')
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
        print(f'PASS: ELF static images ({checks} checks, {references} LLD references, Linux execution={bool(docker_image)})')


if __name__ == '__main__':
    check_images(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(),
                 sys.argv[3] if len(sys.argv) > 3 else None, sys.argv[4] if len(sys.argv) > 4 else '-O0')
