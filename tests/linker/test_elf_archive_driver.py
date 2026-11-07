"""Check GNU archive framing and lazy ELF extraction with independent object inputs."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def ar_member(name, data):
    header = (name.ljust(16).encode('ascii') + b'0           0     0     0       '
              + str(len(data)).ljust(10).encode('ascii') + b'`\n')
    assert len(header) == 60
    return header + data + (b'\n' if len(data) & 1 else b'')


def archive_bytes(items, width=4, reverse_index=False):
    longnames = bytearray()
    names = []
    for name, _, _ in items:
        if len(name) > 15:
            names.append('/' + str(len(longnames)))
            longnames += name.encode('ascii') + b'/\n'
        else:
            names.append(name + '/')
    symbols = [(symbol, member) for member, (_, _, entries) in enumerate(items) for symbol in entries]
    if reverse_index:
        symbols.reverse()
    size = width * (1 + len(symbols)) + sum(len(name) + 1 for name, _ in symbols)
    offset = 8 + 60 + size + (size & 1)
    if longnames:
        offset += len(ar_member('//', longnames))
    offsets = []
    for name, (_, payload, _) in zip(names, items):
        offsets.append(offset)
        offset += len(ar_member(name, payload))
    word = '>I' if width == 4 else '>Q'
    directory = struct.pack(word, len(symbols))
    directory += b''.join(struct.pack(word, offsets[member]) for _, member in symbols)
    directory += b''.join(name.encode('ascii') + b'\0' for name, _ in symbols)
    result = b'!<arch>\n' + ar_member('/' if width == 4 else '/SYM64/', directory)
    if longnames:
        result += ar_member('//', longnames)
    return result + b''.join(ar_member(name, data) for name, (_, data, _) in zip(names, items))


def check_archives(compiler, clang, docker_image=None, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    reference_linker = Path(clang).with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    checks = 0
    references = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-archives-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def compile_unit(source, name):
            output = root / name
            child = subprocess.run([str(compiler), str(repo / 'tests/linker' / source),
                                    '--backend=machine', '--linker=white', opt, '-o', str(output)],
                                   env=env, cwd=repo, capture_output=True, timeout=60)
            assert child.returncode == 0, child.stdout + child.stderr
            return output

        helper = compile_unit('test_elf_image.wl', 'link.exe')
        reader = compile_unit('test_elf_archive.wl', 'reader.exe')

        def run_linux(program, status=42):
            if not docker_image:
                return
            child = subprocess.run(['docker', 'run', '--rm', '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                    '--entrypoint', '/bin/sh', docker_image, '-c',
                                    f'cp /inputs/{program.name} /tmp/image && chmod 755 /tmp/image && /tmp/image'],
                                   capture_output=True, timeout=30)
            assert child.returncode == status, (program.name, child.returncode, child.stdout, child.stderr)

        def read(data, success=True, needle=''):
            nonlocal checks
            path = root / 'read.a'
            path.write_bytes(data)
            child = subprocess.run([str(reader), str(path)], env=env, capture_output=True, timeout=15)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success and needle in message, message
            assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
            checks += 1

        def assemble(name, source, target='x86_64-unknown-linux-gnu'):
            path = root / (name + '.s')
            path.write_text(source, encoding='ascii')
            output = path.with_suffix('.o')
            child = subprocess.run([str(clang), '--target=' + target, '-c', str(path), '-o', str(output)],
                                   capture_output=True, timeout=30)
            assert child.returncode == 0, child.stdout + child.stderr
            return output

        def library(name, items, **options):
            path = root / (name + '.a')
            path.write_bytes(archive_bytes(items, **options))
            return path

        def extract(path, entry, machine, success=True, needle=''):
            nonlocal checks
            child = subprocess.run([str(reader), str(path), entry, machine],
                                   env=env, capture_output=True, timeout=15)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success and needle in message, message
            assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
            checks += 1

        def build(name, inputs, success=True, needle='', compare=True):
            nonlocal checks, references
            output = root / name
            if not success:
                output.write_bytes(b'untouched')
            child = subprocess.run([str(helper), str(output), *map(str, inputs)],
                                   env=env, capture_output=True, timeout=30)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success and needle in message, message
            assert 'RuntimeError' not in message and 'InternalCompilerError' not in message, message
            if success:
                run_linux(output)
                if compare and reference_linker.is_file():
                    reference = root / (name + '.reference')
                    child = subprocess.run([str(reference_linker), '-m', 'elf_x86_64', '-e', '_start',
                                            *map(str, inputs), '-o', str(reference)],
                                           capture_output=True, timeout=30)
                    assert child.returncode == 0, child.stdout + child.stderr
                    run_linux(reference)
                    references += 1
            else:
                assert output.read_bytes() == b'untouched'
            checks += 1

        caller = assemble('caller', '.globl _start\n.text\n_start:\n call answer\n'
                          ' mov %eax,%edi\n mov $60,%eax\n syscall\n')
        leaf = assemble('leaf', '.globl answer\n.text\nanswer: mov $42,%eax\n ret\n')
        chain = assemble('chain', '.globl answer\n.text\nanswer: jmp helper\n')
        second = assemble('second', '.globl helper\n.text\nhelper: mov $42,%eax\n ret\n'
                          '.data\n.quad answer\n')
        wrong = assemble('wrong', '.globl answer\n.text\nanswer: mov $1,%eax\n ret\n')
        weak = assemble('weak', '.weak answer\n.text\nanswer: mov $42,%eax\n ret\n')
        lib = library('basic', [('long_archive_member_name.o', leaf.read_bytes(), ['answer'])])
        read(lib.read_bytes(), needle='ARCHIVE: 1 1')
        build('basic', [caller, lib])
        got_caller = assemble('got-caller', '.globl _start\n.text\n_start:\n'
                              ' call *answer@GOTPCREL(%rip)\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        build('got-extracts-provider', [got_caller, lib])
        build('earlier-library', [lib, caller])
        wide = library('wide', [('leaf.o', leaf.read_bytes(), ['answer'])], width=8)
        read(wide.read_bytes(), needle='ARCHIVE: 1 1')
        build('wide', [caller, wide])
        cycle = library('cycle', [('chain.o', chain.read_bytes(), ['answer']),
                                 ('second.o', second.read_bytes(), ['helper'])])
        build('cycle', [caller, cycle])
        first_lib = library('first-lib', [('second.o', second.read_bytes(), ['helper'])])
        last_lib = library('last-lib', [('chain.o', chain.read_bytes(), ['answer'])])
        build('cross-library-cycle', [first_lib, caller, last_lib])
        duplicates = library('duplicates', [('leaf.o', leaf.read_bytes(), ['answer']),
                                            ('wrong.o', wrong.read_bytes(), ['answer'])], reverse_index=True)
        build('physical-member-order', [caller, duplicates])
        # White registers ordinary objects before lazy members, regardless of position.
        # LLD can extract an earlier member before it has seen the final object.
        build('ordinary-definition-first', [lib, caller, leaf], compare=False)
        build('ordinary-definition-reference', [caller, leaf, lib])
        weak_lib = library('weak', [('weak.o', weak.read_bytes(), ['answer'])])
        build('weak-provider', [caller, weak_lib])
        absent = assemble('weak-undefined', '.weak answer\n.globl _start\n.text\n_start:\n'
                          ' movabs $answer,%rax\n add $42,%eax\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        build('weak-does-not-extract', [absent, lib])
        weak_got = assemble('weak-got', '.weak answer\n.globl _start\n.text\n_start:\n'
                            ' mov answer@GOTPCREL(%rip),%rax\n add $42,%eax\n'
                            ' mov %eax,%edi\n mov $60,%eax\n syscall\n')
        build('weak-got-does-not-extract', [weak_got, lib])
        entry_lib = library('entry', [('entry.o', caller.read_bytes(), ['_start']),
                                      ('leaf.o', leaf.read_bytes(), ['answer'])])
        build('entry-from-library', [entry_lib])
        opaque = library('opaque', [('leaf.o', leaf.read_bytes(), ['answer']),
                                    ('unused.o', b'not an object', ['unused'])])
        build('unused-member-stays-opaque', [caller, opaque], compare=False)
        bad_selected = library('bad-selected', [('broken.o', b'not an object', ['answer'])])
        build('selected-format-error', [caller, bad_selected], False, 'Selected ELF archive member')
        stale = library('stale', [('second.o', second.read_bytes(), ['answer'])])
        build('stale-index', [caller, stale], False, 'does not define')
        arm = assemble('arm', '.globl answer\n.text\nanswer: mov w0,#42\n ret\n', 'aarch64-unknown-linux-gnu')
        arm_lib = library('arm', [('arm.o', arm.read_bytes(), ['answer'])])
        build('selected-machine-error', [caller, arm_lib], False, 'different target machine')
        extract(arm_lib, 'answer', 'aarch64', needle='EXTRACTED: 1')
        extract(arm_lib, 'answer', 'x86_64', False, 'different target machine')
        extract(lib, 'answer', 'x86_64', needle='EXTRACTED: 1')
        common_caller = assemble('common-caller', '.globl _start\n.text\n_start:\n call answer\n'
                                 ' cmpq $0,storage(%rip)\n jne fail\n mov %eax,%edi\n'
                                 ' mov $60,%eax\n syscall\nfail: mov $1,%edi\n mov $60,%eax\n syscall\n')
        common_leaf = assemble('common-leaf', '.comm storage,16,16\n.globl answer\n.text\n'
                               'answer: mov $42,%eax\n ret\n')
        common_lib = library('common', [('common.o', common_leaf.read_bytes(), ['answer', 'storage'])])
        build('common-from-selected-member', [common_caller, common_lib])
        group_owner = assemble('group-owner', '.section .text.signature,"axG",@progbits,signature,comdat\n'
                               '.globl signature\nsignature: mov $42,%eax\n ret\n')
        group_member = assemble('group-member', '.section .text.signature,"axG",@progbits,signature,comdat\n'
                                '.globl signature\nsignature: mov $1,%eax\n ret\n'
                                '.text\n.globl answer\nanswer: jmp signature\n')
        group_lib = library('group', [('group.o', group_member.read_bytes(), ['signature', 'answer'])])
        build('selected-comdat-loser', [caller, group_owner, group_lib])
        twice_caller = assemble('twice-caller', '.globl _start\n.text\n_start:\n call answer\n'
                                ' call helper\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        twice_member = assemble('twice-member', '.globl answer,helper\n.text\nanswer: mov $1,%eax\n ret\n'
                                'helper: mov $42,%eax\n ret\n')
        twice_lib = library('twice', [('twice.o', twice_member.read_bytes(), ['answer', 'helper'])])
        build('two-demands-one-member', [twice_caller, twice_lib])
        weak_caller = assemble('weak-loaded-caller', '.weak answer\n.globl _start\n.text\n_start:\n'
                               ' call helper\n call answer\n mov %eax,%edi\n mov $60,%eax\n syscall\n')
        weak_member = assemble('weak-loaded-member', '.weak answer\n.globl helper\n.text\n'
                               'answer: mov $42,%eax\n ret\nhelper: xor %eax,%eax\n ret\n')
        weak_loaded = library('weak-loaded', [('weak.o', weak_member.read_bytes(), ['answer', 'helper'])])
        build('weak-binds-after-other-demand', [weak_caller, weak_loaded])
        stale_loaded = library('stale-loaded', [('twice.o', leaf.read_bytes(), ['answer', 'helper'])])
        build('stale-already-loaded', [twice_caller, stale_loaded], False, 'does not define')
        llvm_ar = Path(clang).with_name('llvm-ar.exe' if os.name == 'nt' else 'llvm-ar')
        if llvm_ar.is_file():
            real_lib = root / 'real.a'
            child = subprocess.run([str(llvm_ar), 'rcs', str(real_lib), str(chain), str(second)],
                                   capture_output=True, timeout=30)
            assert child.returncode == 0, child.stdout + child.stderr
            read(real_lib.read_bytes(), needle='ARCHIVE: 2 2')
            build('llvm-ar-directory', [caller, real_lib])
        chain_items = []
        for index in range(64):
            symbol = 'answer' if index == 0 else f'step_{index}'
            body = f'jmp step_{index + 1}' if index < 63 else 'mov $42,%eax\n ret'
            obj = assemble(f'deep-{index}', f'.globl {symbol}\n.text\n{symbol}: {body}\n')
            chain_items.append((f'step-{index}.o', obj.read_bytes(), [symbol]))
        deep = library('deep', chain_items, reverse_index=True)
        build('iterative-64-member-chain', [caller, deep])
        build('missing-provider', [caller, first_lib], False, 'Undefined ELF symbol')
        read(b'!<arch>\n', needle='ARCHIVE: 0 0')
        read(b'!<thin>\n', False, 'Thin ELF archives')
        read(b'!<arch>\n' + ar_member('#1/3', b'foo'), False, 'BSD ELF archive')
        read(b'!<arch>\n' + ar_member('plain.o/', b'opaque'), False, 'no symbol directory')
        data = lib.read_bytes()
        for end in (0, 7, 9, 30, 67, 68, 71, len(data) - 1):
            read(data[:end], False)
        for offset, value in ((58 + 8, b'??'), (48 + 8, b'9999999999'), (68, b'\xff\xff\xff\xff'),
                              (72, struct.pack('>I', 1)), (72, struct.pack('>I', len(data) - 1))):
            damaged = bytearray(data)
            damaged[offset:offset + len(value)] = value
            read(damaged, False)
        duplicate_directory = b'!<arch>\n' + ar_member('/', b'\0' * 4) + ar_member('/', b'\0' * 4)
        read(duplicate_directory, False, 'Duplicate ELF archive')
        read(b'!<arch>\n' + ar_member('/', struct.pack('>I', 0) + b'x'), False, 'trailing')
        read(b'!<arch>\n' + ar_member('/SYM64/', struct.pack('>Q', 2**64 - 1)), False, 'symbol offsets')
        damaged = bytearray(wide.read_bytes())
        struct.pack_into('>Q', damaged, 76, 2**63)
        read(damaged, False, 'member offset exceeds')
        for name in (b'/1              ', b'/999999999999999', b'/               '):
            damaged = bytearray(data)
            # The ordinary member follows the directory and GNU long-name table.
            directory_size = struct.unpack_from('>I', data, 68)[0]
            assert directory_size == 1
            member_offset = struct.unpack_from('>I', data, 72)[0]
            damaged[member_offset:member_offset + 16] = name
            read(damaged, False)
        odd = bytearray(b'!<arch>\n' + ar_member('/', b'\0' * 4) + ar_member('odd.o/', b'x'))
        odd[-1] = 0
        read(odd, False, 'alignment padding')
        if docker_image:
            native = root / 'native-helper.o'
            child = subprocess.run([str(compiler), str(repo / 'tests/linker/test_elf_image.wl'),
                                    '--backend=machine', '--target=x86_64-unknown-linux-gnu', opt,
                                    '-c', '-o', str(native)], env=env, cwd=repo, capture_output=True, timeout=60)
            assert child.returncode == 0, child.stdout + child.stderr
            child = subprocess.run(['docker', 'run', '--rm', '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs,readonly',
                                    '--entrypoint', '/bin/sh', docker_image, '-c',
                                    'clang /inputs/native-helper.o -lm -o /tmp/helper && '
                                    '/tmp/helper /tmp/linked /inputs/caller.o /inputs/cycle.a && '
                                    'chmod 755 /tmp/linked && /tmp/linked'], capture_output=True, timeout=60)
            assert child.returncode == 42 and b'PASS:' in child.stdout, (child.returncode, child.stdout, child.stderr)
            checks += 1
        print(f'PASS: ELF archives ({checks} checks, {references} LLD references, Linux execution={bool(docker_image)})')


if __name__ == '__main__':
    check_archives(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(),
                   sys.argv[3] if len(sys.argv) > 3 else None, sys.argv[4] if len(sys.argv) > 4 else '-O0')
