"""Load native White/WIR PIC objects with executable symbol overrides on both Linux targets."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_pic(compiler, clang, x64_image, arm_image, opt='-O0'):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env['WL_PATH'] = str(repo)
    executions = 0
    with tempfile.TemporaryDirectory(prefix='white-elf-pic-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)

        def run(args):
            child = subprocess.run(list(map(str, args)), cwd=repo, env=env, capture_output=True, timeout=90)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert child.returncode == 0, (args, child.returncode, message)
            return message

        def docker(script, image, platform):
            child = subprocess.run(['docker', 'run', '--rm', '--platform', platform, '--network', 'none',
                                    '--mount', f'type=bind,source={root},target=/inputs', '--entrypoint', '/bin/sh',
                                    image, '-c', 'set -e; ' + script], capture_output=True, timeout=120)
            assert child.returncode == 0, (script, child.returncode, child.stdout, child.stderr)
            return child.stdout

        helper = root / 'pic.exe'
        writer = root / 'writer.exe'
        for source, binary in [('tests/machine/test_elf_pic.wl', helper),
                               ('tests/linker/test_elf_shared_image.wl', writer)]:
            run([compiler, repo / source, '--backend=machine', '--linker=white', opt, '-o', binary])
            assert 'PASS:' in run([binary])
        (root / 'dep.c').write_text('int pic_import=1; int pic_external(void){return 1;}\n', encoding='ascii')
        (root / 'host.c').write_text('''
#include <dlfcn.h>
#include <stdio.h>
#include <stdint.h>
int pic_state=42, pic_import=9, white_state=7;
int pic_function(void) { return 42; }
int pic_external(void) { return 99; }
int white_add(int x) { return x+10; }
int main(int argc,char **argv) {
    if (argc!=3) return 1;
    for (int i=0;i<2;i++) {
        void *lib=dlopen(argv[2],RTLD_NOW|RTLD_LOCAL);
        if (!lib) { fprintf(stderr,"%s\\n",dlerror()); return 2; }
        if (argv[1][0]=='w') {
            int (*read)(void)=dlsym(lib,"white_read");
            void *(*address)(void)=dlsym(lib,"white_address");
            int (*call)(int)=dlsym(lib,"white_call");
            int (*value)(int)=dlsym(lib,"white_function_value");
            if (!read||!address||!call||!value||read()!=7||address()!=&white_state||call(5)!=15||value(5)!=15) return 3;
        } else {
            int *(*pub)(void)=dlsym(lib,"public_address");
            int *(*priv)(void)=dlsym(lib,"private_address");
            int *(*import)(void)=dlsym(lib,"import_address");
            void *(*positive)(void)=dlsym(lib,"positive_offset");
            void *(*negative)(void)=dlsym(lib,"negative_offset");
            int (*(*function)(void))(void)=dlsym(lib,"function_address");
            int (*(*external)(void))(void)=dlsym(lib,"external_address");
            int (**saved)(void)=dlsym(lib,"saved_function");
            int (*call)(void)=dlsym(lib,"call_function");
            if (!pub||!priv||!import||!positive||!negative||!function||!external||!saved||!call) return 4;
            if (pub()!=&pic_state||*priv()!=42||dlsym(lib,"pic_private")||import()!=&pic_import||
                (uintptr_t)positive()!=(uintptr_t)&pic_state+4||(uintptr_t)negative()!=(uintptr_t)&pic_state-4||
                function()!=pic_function||function()()!=42||*saved!=function()||
                external()!=pic_external||external()()!=99||call()!=42) return 5;
        }
        if (dlclose(lib)) return 6;
    }
    puts("PASS: native PIC addresses");
    return 0;
}
''', encoding='ascii')

        def relocations(path):
            raw = path.read_bytes()
            offset = struct.unpack_from('<Q', raw, 40)[0]
            count = struct.unpack_from('<H', raw, 60)[0]
            sections = [struct.unpack_from('<IIQQQQIIQQ', raw, offset+i*64) for i in range(count)]
            result = []
            for section in sections:
                if section[1] != 4:
                    continue
                table = sections[section[6]]
                strings = sections[table[6]]
                names = raw[strings[4]:strings[4]+strings[5]]
                for at in range(section[4], section[4]+section[5], 24):
                    place, info, addend = struct.unpack_from('<QQq', raw, at)
                    symbol = table[4]+(info>>32)*24
                    name_at = struct.unpack_from('<I', raw, symbol)[0]
                    name = names[name_at:].split(b'\0',1)[0]
                    result.append((info&0xffffffff,addend,name))
            return result

        for label, target, image, platform in [
            ('x64','x86_64-unknown-linux-gnu',x64_image,'linux/amd64'),
            ('arm64','aarch64-unknown-linux-gnu',arm_image,'linux/arm64')]:
            libdir = 'x86_64' if label=='x64' else 'aarch64'
            docker(f'clang /inputs/host.c -rdynamic -ldl -o /inputs/host-{label}; '
                   f'clang -shared -fPIC /inputs/dep.c -Wl,-soname,libdep-{label}.so -o /inputs/libdep-{label}.so; '
                   f'cp /lib/{libdir}-linux-gnu/libc.so.6 /inputs/libc-{label}.so; '
                   f'cp /lib/{libdir}-linux-gnu/libm.so.6 /inputs/libm-{label}.so', image, platform)
            obj = root / (label+'.o')
            run([helper,obj,target,opt])
            source = root / ('white-'+label+'.o')
            run([compiler,repo/'tests/linker/fixtures/elf_white_pic.wl','--backend=machine','--target='+target,
                 '--shared','-c',opt,'-o',source])
            expected = (9,) if label=='x64' else (311,312)
            for path, symbol in [(obj,b'pic_state'), (source,b'white_state')]:
                records = [r for r in relocations(path) if r[2]==symbol]
                assert records and all(r[0] in expected for r in records), (path,records)
            libs = [root/('libdep-'+label+'.so'),root/('libc-'+label+'.so'),root/('libm-'+label+'.so')]
            for kind, path in [('wir',obj),('white',source)]:
                stem = kind+'-'+label
                candidates = []
                if label=='x64':
                    output = root/(stem+'.so')
                    assert 'PASS:' in run([writer,output,output.name,path,'--shared',*libs])
                    candidates.append(output.name)
                for linker in ['bfd','lld']:
                    output = stem+'-'+linker+'.so'
                    docker(f'clang -shared -fuse-ld={linker} /inputs/{path.name} '
                           f'/inputs/libdep-{label}.so -lm -Wl,-z,now -Wl,-soname,{output} -o /inputs/{output}',image,platform)
                    candidates.append(output)
                for output in candidates:
                    result = docker(f'ulimit -c 0; LD_LIBRARY_PATH=/inputs /inputs/host-{label} '
                                    f'{"w" if kind=="white" else "i"} /inputs/{output}',image,platform)
                    assert result == b'PASS: native PIC addresses\n', (output,result)
                    executions += 1
    print(f'PASS: native White/WIR PIC ({executions} executions, two Linux targets, {opt})')


if __name__=='__main__':
    check_pic(Path(sys.argv[1]).resolve(),Path(sys.argv[2]).resolve(),sys.argv[3],sys.argv[4],
              sys.argv[5] if len(sys.argv)>5 else '-O0')
