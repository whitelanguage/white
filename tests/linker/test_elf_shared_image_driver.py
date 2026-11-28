"""Load White-produced position-independent DSOs and compare bounded cases with native linkers."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

from test_elf_dynamic_image_driver import inspect_dynamic_sections


def check_shared(compiler, clang, docker_image, opt='-O0', arm_image=None, target='x86_64-unknown-linux-gnu'):
    repo = Path(__file__).resolve().parents[2]
    linker = clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld')
    env = os.environ.copy()
    env['WL_PATH'] = str(repo)
    checks = executions = 0
    arm = target == 'aarch64-unknown-linux-gnu'
    platform = 'linux/arm64' if arm else 'linux/amd64'
    emulation = 'aarch64elf' if arm else 'elf_x86_64'
    libdir = 'aarch64-linux-gnu' if arm else 'x86_64-linux-gnu'
    relative, absolute, glob_dat = (1027, 257, 1025) if arm else (8, 1, 6)
    with tempfile.TemporaryDirectory(prefix='white-elf-shared-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, success=True):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env, capture_output=True, timeout=90)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        def docker(script, expected=0, image=None, host_platform=None):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', host_platform or platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs', '--entrypoint', '/bin/sh',
                                    image or docker_image, '-c', script], capture_output=True, timeout=120)
            assert child.returncode == expected, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout

        helper = root / 'helper.exe'
        source = repo / 'tests/linker/test_elf_shared_image.wl'
        run([compiler, source, '--backend=machine', '--linker=white', opt, '-o', helper])
        assert 'PASS:' in run([helper])
        host_source = root / 'host.c'
        host_source.write_text('''
#include <dlfcn.h>
#include <unistd.h>
#include <stdio.h>
int protected_state = 7;
int preempt_state = 42;
int interposed(void) { return 42; }
int main(int argc, char **argv) {
    if (argc != 2) return 1;
    for (int i = 0; i < 2; i++) {
        void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
        if (!lib) { fprintf(stderr,"%s\\n",dlerror()); return 2; }
        int (*answer)(void) = (int (*)(void))dlsym(lib,"answer");
        if (!answer || answer() != 42) return 3;
        if (dlsym(lib,"hidden_state")) return 4;
        if (write(1,"PASS: shared\\n",13) != 13 || dlclose(lib)) return 5;
    }
    return 0;
}
''', encoding='ascii')
        docker('clang /inputs/host.c -rdynamic -ldl -o /inputs/host; '
               f'cp /lib/{libdir}/libc.so.6 /inputs/; cp /lib/{libdir}/libgcc_s.so.1 /inputs/')
        libc = root / 'libc.so.6'

        def obj(name, source, assembly=False, flags=None):
            path = root / (name + ('.s' if assembly else '.c'))
            path.write_text(source, encoding='ascii')
            output = path.with_suffix('.o')
            run([clang, '--target=' + target, '-fno-addrsig',
                 *(flags or (['-fPIC', '-O0', '-fno-builtin'] if not assembly else [])), '-c', path, '-o', output])
            return output

        def inspect(path, soname):
            nonlocal checks
            raw = path.read_bytes()
            assert raw[:7] == b'\x7fELF\x02\x01\x01'
            assert struct.unpack_from('<H', raw, 16)[0] == 3 and struct.unpack_from('<Q', raw, 24)[0] == 0
            assert struct.unpack_from('<H', raw, 18)[0] == (183 if arm else 62)
            offset = struct.unpack_from('<Q', raw, 32)[0]
            count = struct.unpack_from('<H', raw, 56)[0]
            ph = [struct.unpack_from('<IIQQQQQQ', raw, offset + i * 56) for i in range(count)]
            loads = [p for p in ph if p[0] == 1]
            assert min(p[3] for p in loads) == 0 and not any(p[0] == 3 for p in ph)
            assert all((p[1] & 3) != 3 for p in loads)
            assert all(p[7] == (65536 if arm else 4096) and p[2] % p[7] == p[3] % p[7] for p in loads)
            assert any(p[0] == 0x6474e552 for p in ph) and any(p[0] == 0x6474e551 and p[1] == 6 for p in ph)
            dynamic = next(p for p in ph if p[0] == 2)
            tags = dict(struct.unpack_from('<QQ', raw, at) for at in
                        range(dynamic[2], dynamic[2] + dynamic[5], 16))
            inspect_dynamic_sections(raw, ph, tags)
            assert 21 not in tags and 22 not in tags and tags[0x6ffffffb] == 1

            def file_at(address, size=1):
                segment = next(p for p in loads if p[3] <= address and address + size <= p[3] + p[5])
                return segment[2] + address - segment[3]

            strings = file_at(tags[5], tags[10])
            assert raw[strings + tags[14]:].split(b'\0', 1)[0] == soname.encode('ascii')
            symbols = file_at(tags[6])
            symbol_count = struct.unpack_from('<I', raw, file_at(tags[4]) + 4)[0]
            relocations = []
            for at in range(file_at(tags[7], tags[8]), file_at(tags[7], tags[8]) + tags[8], 24):
                place, info, addend = struct.unpack_from('<QQq', raw, at)
                kind, symbol = info & 0xffffffff, info >> 32
                assert kind in (absolute, glob_dat, relative) and (kind != relative or symbol == 0)
                assert kind == relative or 0 < symbol < symbol_count
                assert any(p[1] & 2 and p[3] <= place and place + 8 <= p[3] + p[5] for p in loads)
                name = b''
                if symbol:
                    name_at = struct.unpack_from('<I', raw, symbols + symbol * 24)[0]
                    assert name_at < tags[10]
                    name = raw[strings + name_at:strings + tags[10]].split(b'\0', 1)[0]
                relocations.append((kind, symbol, addend, name))
            checks += 1
            return relocations

        def link(name, objects, libraries=(), expected=b'PASS: shared\nPASS: shared\n', error=''):
            nonlocal checks, executions
            path = root / (name + '.so')
            path.write_bytes(b'previous output')
            message = run([helper, path, path.name, *objects, '--shared', *libraries], success=not error)
            assert 'InternalCompilerError' not in message and 'RuntimeError' not in message, message
            if error:
                assert error in message and path.read_bytes() == b'previous output', message
                checks += 1
                return []
            relocations = inspect(path, path.name)
            reference = root / (name + '.lld.so')
            run([linker, '-m', emulation, '-shared', '--no-relax', '--eh-frame-hdr', '-z', 'now',
                 '--soname=' + path.name, *objects, *libraries, '-o', reference])
            inputs = ' '.join('/inputs/' + p.name for p in (*objects, *libraries))
            docker('ld -m ' + emulation + ' -shared --no-relax --eh-frame-hdr -z now --soname=' + path.name +
                   ' ' + inputs + ' -o /inputs/' + name + '.gnu.so')
            for library in (path, reference, root / (name + '.gnu.so')):
                output = docker('ulimit -c 0; LD_LIBRARY_PATH=/inputs /inputs/host /inputs/' + library.name)
                assert output == expected, (library.name, output, expected)
                executions += 1
            checks += 1
            return relocations

        simple = obj('simple', 'int answer(void){return 42;}')
        link('simple', [simple])
        pointers = obj('pointers', '''
__attribute__((visibility("hidden"))) int hidden_state=40;
__attribute__((visibility("hidden"))) int *saved=&hidden_state;
static int (*const_pointer)(void);
static int hidden_func(void){return 2;}
__attribute__((constructor)) static void init(void){const_pointer=hidden_func;}
int answer(void){return *saved+const_pointer();}
''')
        assert any(r[0] == relative for r in link('pointers', [pointers]))
        got_data = obj('got-data', '__attribute__((visibility("hidden"))) int hidden_state=40;')
        got_asm = '.text\n.globl answer\n.type answer,@function\nanswer:\nmov hidden_state@GOTPCREL(%rip),%rax\nmov (%rax),%eax\nadd $2,%eax\nret\n'
        if arm:
            got_asm = '.text\n.globl answer\n.type answer,%function\nanswer:\nadrp x1, :got:hidden_state\nldr x1, [x1, :got_lo12:hidden_state]\nldr w0, [x1]\nadd w0, w0, #2\nret\n'
        got_code = obj('got-code', got_asm, True)
        assert any(r[0] == relative for r in link('local-got', [got_code, got_data]))
        protected = obj('protected', '__attribute__((visibility("protected"))) int protected_state=42; '
                        'int answer(void){return protected_state;}')
        link('protected', [protected])
        negative = obj('negative', '''
static char text[]="hello";
__attribute__((visibility("hidden"))) char *saved=text+3;
int answer(void){return saved[-3]=='h' && saved[1]=='o' ? 42 : 1;}
''')
        assert any(r[0] == relative for r in link('addend', [negative]))
        lifecycle = obj('lifecycle', '''
extern long write(int,const void*,unsigned long);
static int state;
__attribute__((constructor)) static void init(void){state=42;write(1,"init\\n",5);}
__attribute__((destructor)) static void fini(void){write(1,"fini\\n",5);}
int answer(void){return state;}
''')
        link('lifecycle', [lifecycle], [libc], expected=b'init\nPASS: shared\nfini\n' * 2)
        dep_obj = obj('dep', 'int dependency(void){return 42;}')
        dep = root / 'libdep.so'
        run([linker, '-m', emulation, '-shared', '--soname=libdep.so', dep_obj, '-o', dep])
        imported = obj('imported', 'extern int dependency(void); int answer(void){return dependency();}')
        assert any(r[0] == glob_dat for r in link('imported', [imported], [dep]))
        imported_pointer = obj('imported-pointer', 'extern int dependency(void); '
                               'static int (*saved)(void)=dependency; int answer(void){return saved();}')
        assert any(r[0] == absolute for r in link('imported-pointer', [imported_pointer], [dep]))
        unwind = obj('unwind', '''
extern void *_Unwind_Find_FDE(void *,void *);
__attribute__((visibility("protected"))) int answer(void) {
    void *bases[3];
    if (!_Unwind_Find_FDE((void*)answer,bases) || bases[2] != (void*)answer) return 1;
    return 42;
}
''')
        link('unwind', [unwind], [root / 'libgcc_s.so.1', libc])

        preemptible = obj('preemptible', 'int state=40; int answer(void){return state+2;}')
        assert any(r[0] == glob_dat for r in link('self-definition', [preemptible]))
        data = obj('preempt-data', 'int preempt_state=1; int answer(void){return preempt_state;}')
        assert any(r[0] == glob_dat and r[3] == b'preempt_state' for r in link('preempt-data', [data]))
        function = obj('preempt-function', 'int interposed(void){return 1;} int answer(void){return interposed();}')
        assert any(r[0] == glob_dat and r[3] == b'interposed' for r in link('preempt-function', [function]))
        pointer = obj('preempt-pointer', 'int interposed(void){return 1;} '
                      'static int (*saved)(void)=interposed; '
                      'int answer(void){return saved==interposed && saved()==interposed() ? interposed() : 0;}')
        records = link('preempt-pointer', [pointer])
        assert any(r[0] == absolute and r[3] == b'interposed' for r in records)
        assert any(r[0] == glob_dat and r[3] == b'interposed' for r in records)
        assert sum(r[0] == glob_dat and r[3] == b'interposed' for r in records) == 1
        weak = obj('preempt-weak', '__attribute__((weak)) int interposed(void){return 1;} '
                   'int answer(void){return interposed();}')
        link('preempt-weak', [weak])
        weak_own = obj('weak-own', '__attribute__((weak)) int own_value=42; int answer(void){return own_value;}')
        link('weak-own', [weak_own])
        common = obj('preempt-common', 'int preempt_state; int answer(void){return preempt_state;}',
                     flags=['-fPIC', '-fcommon', '-O0'])
        link('preempt-common', [common])
        direct_asm = '.text\n.globl answer\nanswer:\nmov preempt_state(%rip),%eax\nret\n.data\n.globl preempt_state\npreempt_state:\n.long 1\n'
        if arm:
            direct_asm = '.text\n.globl answer\nanswer:\nadrp x1, preempt_state\nadd x1, x1, :lo12:preempt_state\nldr w0, [x1]\nret\n.data\n.globl preempt_state\npreempt_state: .word 1\n'
        direct = obj('direct', direct_asm, True)
        link('bad-direct-data', [direct], error='ELF import requires a GOT, PLT or writable 64-bit relocation')
        if not arm:
            # AArch64 still uses page-relative addressing for this local even with -fno-pic.
            nonpic = obj('nonpic', 'static int state; void *address(void){return &state;}', flags=['-fno-pic', '-O0'])
            link('bad-nonpic', [nonpic], error='ELF relative relocation requires writable storage')
        narrow_asm = '.text\n.globl answer\nanswer:\nmov $hidden_state,%eax\nret\n.data\n.hidden hidden_state\nhidden_state:\n.long 0\n'
        if arm:
            narrow_asm = '.text\n.globl answer\nanswer: .word hidden_state\n.data\n.hidden hidden_state\nhidden_state: .word 0\n'
        narrow = obj('narrow', narrow_asm, True)
        link('bad-narrow', [narrow], error='Unsupported AArch64 ELF relocation' if arm else 'ELF shared output requires position-independent references')
        leaf_asm = 'mov w0, #42\nret\n' if arm else 'mov $42,%eax\nret\n'
        section_type = '%' if arm else '@'
        readonly = obj('readonly', '.text\n.globl answer\nanswer:\n' + leaf_asm +
                       '.section .rodata,"a",' + section_type + 'progbits\n.quad answer\n.hidden answer\n', True)
        link('bad-readonly', [readonly], error='ELF relative relocation requires writable storage')
        if arm:
            unaligned = obj('unaligned', '.text\n.globl answer\nanswer:\n' + leaf_asm +
                            '.data\n.p2align 3\n.byte 0\n.quad answer\n', True)
            link('bad-unaligned', [unaligned], error='Unaligned AArch64 dynamic relocation')
        preinit = obj('preinit', '.text\n.globl answer\nanswer:\n' + leaf_asm +
                      '.section .preinit_array,"aw",' + section_type + 'preinit_array\n.quad answer\n.hidden answer\n', True)
        link('bad-preinit', [preinit], error='ELF shared output does not support preinit arrays')
        link('bad-missing', [imported], error='Undefined ELF symbol')

        hosts = [('arm64' if arm else 'x64', target, docker_image, platform)]
        if arm_image:
            hosts.append(('arm64', 'aarch64-unknown-linux-gnu', arm_image, 'linux/arm64'))
        for label, target, container, platform in hosts:
            native_obj = root / (label + '-helper.o')
            run([compiler, source, '--backend=machine', '--target=' + target, opt, '-c', '-o', native_obj])
            docker('set -eu; clang /inputs/' + native_obj.name + ' -lm -o /tmp/shared-helper; /tmp/shared-helper; '
                   '/tmp/shared-helper /inputs/native-' + label + '.so lifecycle.so /inputs/lifecycle.o --shared /inputs/libc.so.6',
                   image=container, host_platform=platform)
            assert (root / ('native-' + label + '.so')).read_bytes() == (root / 'lifecycle.so').read_bytes()
            checks += 1
    print(f'PASS: ELF shared {opt}: {checks} checks, {executions} native runs with LLD/GNU ld references')


if __name__ == '__main__':
    check_shared(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3],
                 sys.argv[4] if len(sys.argv) > 4 else '-O0',
                 sys.argv[5] if len(sys.argv) > 5 and sys.argv[5] != '-' else None,
                 sys.argv[6] if len(sys.argv) > 6 else 'x86_64-unknown-linux-gnu')
