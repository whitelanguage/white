"""Check image-local exit registrations against the system CRT on dlclose and exit."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def check_startup(compiler, clang, docker_image, opt='-O0', target='x86_64-unknown-linux-gnu'):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env['WL_PATH'] = str(repo)
    checks = executions = 0
    arm = target == 'aarch64-unknown-linux-gnu'
    platform = 'linux/arm64' if arm else 'linux/amd64'
    libdir = 'aarch64-linux-gnu' if arm else 'x86_64-linux-gnu'
    with tempfile.TemporaryDirectory(prefix='white-elf-shared-crt-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args, success=True):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env, capture_output=True, timeout=90)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, (args, child.returncode, message)
            return message

        def docker(script):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs', '--entrypoint', '/bin/sh',
                                    docker_image, '-c', 'set -e; ' + script], capture_output=True, timeout=120)
            assert child.returncode == 0, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout

        helper = root / 'helper.exe'
        unit = root / 'unit.exe'
        for name, binary in [('test_elf_shared_image.wl', helper), ('test_elf_shared_startup.wl', unit)]:
            run([compiler, repo / 'tests/linker' / name, '--backend=machine', '--linker=white', opt, '-o', binary])
            assert 'PASS:' in run([binary])
        run([unit, root / 'white-crt.o', *(['aarch64'] if arm else [])])
        docker(f'cp /lib/{libdir}/libc.so.6 /inputs/; '
               'cp "$(clang -print-file-name=crtbeginS.o)" /inputs/; '
               'cp "$(clang -print-file-name=crtendS.o)" /inputs/; '
               f'cd /inputs; ar x /usr/lib/{libdir}/libc_nonshared.a atexit.oS')
        libc = root / 'libc.so.6'

        def obj(name, text, cpp=False, assembly=False):
            if arm and assembly:
                text = text.replace('@object', '%object').replace('@progbits', '%progbits')
            path = root / (name + ('.cc' if cpp else '.s' if assembly else '.c'))
            path.write_text(text, encoding='ascii')
            output = path.with_suffix('.o')
            flags = [] if assembly else ['-fPIC', '-O2', '-fno-addrsig', '-fno-builtin']
            if cpp:
                flags += ['-fno-exceptions', '-fno-rtti', '-nostdinc++']
            run([clang, '--target=' + target, *flags, '-c', path, '-o', output])
            return output

        host = root / 'host.c'
        host.write_text('''
#define _GNU_SOURCE
#include <dlfcn.h>
#include <link.h>
#include <stdio.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc < 3) return 1;
    int mode = argv[1][0];
    for (int round = 0; round < 2; round++) {
        void *a = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
        if (!a) { fprintf(stderr, "%s\\n", dlerror()); return 2; }
        void *(*identity)(void) = dlsym(a, "identity");
        if (!identity || !identity() || dlsym(a, "__dso_handle") ||
            dlsym(a, "__wl_dso_fini") || dlsym(a, "__wl_dso_done")) return 3;
        if (mode == 'p') {
            void *b = dlopen(argv[3], RTLD_NOW | RTLD_LOCAL);
            if (!b) return 4;
            void *(*second)(void) = dlsym(b, "identity");
            if (!second || second() == identity()) return 5;
            if (dlclose(a) || dlclose(b)) return 6;
        } else {
            if (mode == 'e') {
                void (*finish)(void) = dlsym(a, "finish");
                if (!finish) return 7;
                finish(); finish();
            }
            if (mode == 'r') {
                struct link_map *map;
                if (dlinfo(a, RTLD_DI_LINKMAP, &map)) return 9;
                void (**fini)(void) = 0;
                for (ElfW(Dyn) *d = map->l_ld; d->d_tag; d++)
                    if (d->d_tag == DT_FINI_ARRAY) fini = (void (**)(void))(map->l_addr + d->d_un.d_ptr);
                if (!fini) return 10;
                fini[0](); fini[0]();
            }
            if (mode == 'x') return 0;
            if (dlclose(a)) return 8;
        }
        write(1,"closed\\n",7);
    }
    return 0;
}
''', encoding='ascii')
        docker('clang /inputs/host.c -ldl -o /inputs/host')
        preamble = '''
extern long write(int,const void*,unsigned long);
extern int __cxa_atexit(void (*)(void *), void *, void *);
extern void __cxa_finalize(void *);
extern __attribute__((visibility("hidden"))) void *__dso_handle;
void *identity(void) { return __dso_handle == &__dso_handle ? __dso_handle : 0; }
void finish(void) { __cxa_finalize(__dso_handle); }
static void cleanup(void *arg) { write(1,arg,2); }
'''
        normal = obj('normal', preamble + '''
__attribute__((constructor)) static void init(void) {
    __cxa_atexit(cleanup,"A\\n",__dso_handle);
    __cxa_atexit(cleanup,"B\\n",__dso_handle);
    write(1,"init\\n",5);
}
__attribute__((destructor)) static void fini(void) { write(1,"fini\\n",5); }
''')
        other = obj('other', preamble + '''
__attribute__((constructor)) static void init(void) { __cxa_atexit(cleanup,"C\\n",__dso_handle); }
''')
        cpp = obj('cpp', '''
extern "C" long write(int,const void*,unsigned long);
extern "C" __attribute__((visibility("hidden"))) void *__dso_handle;
extern "C" void *identity(void) { return __dso_handle == &__dso_handle ? __dso_handle : 0; }
struct Guard { Guard() { write(1,"init\\n",5); } ~Guard() { write(1,"drop\\n",5); } };
Guard first, second;
''', cpp=True)
        wrapper = obj('wrapper', preamble + '''
extern int atexit(void (*)(void));
static void plain(void) { write(1,"exit\\n",5); }
__attribute__((constructor)) static void init(void) { atexit(plain); }
''')
        recursive = obj('recursive', preamble + '''
static void nested(void *arg) { write(1,"B\\n",2); __cxa_finalize(__dso_handle); }
__attribute__((constructor)) static void init(void) {
    __cxa_atexit(cleanup,"A\\n",__dso_handle);
    __cxa_atexit(nested,0,__dso_handle);
}
''')
        empty = obj('empty', '''
extern __attribute__((visibility("hidden"))) void *__dso_handle;
void *identity(void) { return __dso_handle == &__dso_handle ? __dso_handle : 0; }
''')
        custom = obj('custom', '''
extern void __cxa_finalize(void *);
__attribute__((visibility("hidden"))) void *__dso_handle = &__dso_handle;
__attribute__((destructor)) static void custom_fini(void) { __cxa_finalize(__dso_handle); }
''')
        local = obj('local', '.data\n.local __dso_handle\n.type __dso_handle,@object\n'
                    '__dso_handle: .quad 99\n.size __dso_handle,8\n.section .note.GNU-stack,"",@progbits\n', assembly=True)
        weak = obj('weak-crt', '''
extern void __cxa_finalize(void *);
__attribute__((weak,visibility("hidden"))) void *__dso_handle = &__dso_handle;
__attribute__((destructor)) static void custom_fini(void) { __cxa_finalize(__dso_handle); }
''')
        grouped = []
        for name, body in [('group-first', '.quad 0\n'), ('group-second',
                           '.globl __dso_handle\n.hidden __dso_handle\n__dso_handle: .quad 99\n')]:
            grouped.append(obj(name, '.section .data.' + name + ',"awG",@progbits,crt_group,comdat\n'
                               '.globl crt_group\ncrt_group:\n' + body, assembly=True))

        def link(name, inputs, libs=None, custom_crt=False):
            nonlocal checks
            libraries = [libc] if libs is None else libs
            image = root / (name + '.so')
            assert 'PASS:' in run([helper, image, image.name, *inputs, '--shared', *libraries])
            # Use the actual GCC CRT for reference images, the White callback
            # object is never passed to the reference linkers.
            crt = [] if custom_crt else [root / 'crtbeginS.o']
            end = [] if custom_crt else [root / 'crtendS.o']
            command = [clang.with_name('ld.lld.exe' if os.name == 'nt' else 'ld.lld'), '-shared',
                       '--no-relax', '-z', 'now', '-soname', image.name, *crt, *inputs, *libraries, *end,
                       '-o', root / (name + '.lld.so')]
            run(command)
            paths = ' '.join('/inputs/' + p.name for p in (*crt, *inputs, *libraries, *end))
            docker(f'ld -shared --no-relax -z now -soname {image.name} {paths} -o /inputs/{name}.gnu.so')
            checks += 1
            return name

        def execute(name, mode, expected, pair=None):
            nonlocal executions
            for suffix in ('.so', '.lld.so', '.gnu.so'):
                args = f'/inputs/{name}{suffix}'
                if pair:
                    args += f' /inputs/{pair}{suffix}'
                result = docker(f'ulimit -c 0; LD_LIBRARY_PATH=/inputs /inputs/host {mode} {args}')
                assert result == expected, (name, mode, suffix, result, expected)
                executions += 1

        link('normal', [normal])
        link('other', [other])
        execute('normal', 'n', b'init\nfini\nB\nA\nclosed\n' * 2)
        execute('normal', 'e', b'init\nB\nA\nfini\nclosed\n' * 2)
        execute('normal', 'r', b'init\nB\nA\nfini\nclosed\n' * 2)
        execute('normal', 'x', b'init\nB\nA\nfini\n')
        execute('normal', 'p', b'init\nfini\nB\nA\nC\nclosed\n' * 2, 'other')
        link('cpp', [cpp])
        execute('cpp', 'n', b'init\ninit\ndrop\ndrop\nclosed\n' * 2)
        link('wrapper', [wrapper, root / 'atexit.oS'])
        execute('wrapper', 'n', b'exit\nclosed\n' * 2)
        link('recursive', [recursive])
        execute('recursive', 'n', b'B\nA\nclosed\n' * 2)
        link('empty', [empty], [])
        execute('empty', 'n', b'closed\n' * 2)
        link('local', [local, normal])
        execute('local', 'n', b'init\nfini\nB\nA\nclosed\n' * 2)
        for name, inputs in [('custom-first', [custom, recursive]), ('custom-last', [recursive, custom])]:
            link(name, inputs, custom_crt=True)
            execute(name, 'n', b'B\nA\nclosed\n' * 2)
        link('weak-crt', [weak, recursive], custom_crt=True)
        execute('weak-crt', 'n', b'B\nA\nclosed\n' * 2)
        link('discarded', [*grouped, normal])
        execute('discarded', 'n', b'init\nfini\nB\nA\nclosed\n' * 2)
    print(f'PASS: ELF shared startup ({checks} images, {executions} native executions, {opt})')


if __name__ == '__main__':
    check_startup(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3],
                  sys.argv[4] if len(sys.argv) > 4 else '-O0',
                  sys.argv[5] if len(sys.argv) > 5 else 'x86_64-unknown-linux-gnu')
