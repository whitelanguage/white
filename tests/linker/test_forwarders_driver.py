"""Check forwarder bytes, loader resolution and both import-library consumers."""
import ctypes
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from test_comdat_driver import object_bytes, text
from test_directives_driver import directive
from test_archive_driver import archive_bytes
from test_library_driver import read_library


def read_exports(data):
    pe = struct.unpack_from('<I', data, 0x3C)[0]
    count = struct.unpack_from('<H', data, pe + 6)[0]
    optional = pe + 24
    headers = optional + struct.unpack_from('<H', data, pe + 20)[0]

    def raw(rva):
        for i in range(count):
            size, start, stored, offset = struct.unpack_from('<IIII', data, headers + i * 40 + 8)
            if start <= rva < start + max(size, stored):
                return offset + rva - start
        raise AssertionError(('unmapped RVA', rva))

    def string(rva):
        at = raw(rva)
        return data[at:data.index(b'\0', at)].decode('ascii')

    start, size = struct.unpack_from('<II', data, optional + 112)
    base, slots, named, eat, names, ordinals = struct.unpack_from('<IIIIII', data, raw(start) + 16)
    addresses = struct.unpack_from(f'<{slots}I', data, raw(eat))
    exports = {}
    for i, address in enumerate(addresses):
        if address:
            exports[base + i] = string(address) if start <= address < start + size else address
    public = {}
    for n in range(named):
        name_rva = struct.unpack_from('<I', data, raw(names) + n * 4)[0]
        index = struct.unpack_from('<H', data, raw(ordinals) + n * 2)[0]
        public[string(name_rva)] = base + index
    imported = []
    imports = struct.unpack_from('<I', data, optional + 120)[0]
    if imports:
        at = raw(imports)
        while any(data[at:at + 20]):
            imported.append(string(struct.unpack_from('<I', data, at + 12)[0]).lower())
            at += 20
    return exports, public, imported


def check_forwarders(compiler, llvm=None):
    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    env.update(WL_PATH=str(repo), PATH='')
    checks = 0
    with tempfile.TemporaryDirectory(prefix='white-forwarders-') as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)
        source = root / 'empty.wl'
        source.write_text('func helper() -> Int { return 0; }\n', encoding='ascii')

        def save(name, data):
            path = root / name
            path.write_bytes(data)
            return path

        def build(output, inputs, opt='-O0', success=True, needle=''):
            nonlocal checks
            if not success:
                output.write_bytes(b'old DLL')
                output.with_suffix('.lib').write_bytes(b'old library')
            child = subprocess.run([str(compiler), str(source), '--backend=machine', '--linker=white',
                                    '--shared', opt, '-o', str(output), *map(str, inputs)],
                                   cwd=repo, env=env, capture_output=True, timeout=60)
            message = (child.stdout + child.stderr).decode('utf-8', errors='replace')
            assert (child.returncode == 0) == success, message
            assert 'InternalCompilerError' not in message, message
            assert needle in message, message
            if not success:
                assert output.read_bytes() == b'old DLL'
                assert output.with_suffix('.lib').read_bytes() == b'old library'
            checks += 1

        provider = root / 'forward-target.dll'
        data = dict(name='.data', data=struct.pack('<I', 42), key='value', flags=0xC0300040)
        native = save('provider.obj', object_bytes([text(key='answer', mode=0), data,
            directive('/export:Target=answer,@7 /export:Value=value,@9,DATA')]))
        build(provider, [native])
        rules = '/export:Named=forward-target.Target,@11 /export:Ordinal=forward-target.#7,@12 '
        rules += '/export:Hidden=forward-target.#7,@13,NONAME /export:Data=forward-target.Value,@14,DATA '
        rules += '/export:Pid=kernel32.GetCurrentProcessId,@15 /export:Lazy=absent-white-dll.Missing,@16'
        rules += ' /export:Qualified=forward-target.dll.Target,@17 /export:QualifiedOrdinal=forward-target.dll.#7,@18'
        forwarding = save('forward.obj', object_bytes([directive(rules)]))
        # These names would extract malformed members if a forwarder were incorrectly made a local root.
        poison = save('unused.lib', archive_bytes([
            ('public.obj', b'invalid member', ['Named']),
            ('target.obj', b'invalid member', ['forward-target.Target'])]))
        get_proc = ctypes.windll.kernel32.GetProcAddress
        get_proc.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        get_proc.restype = ctypes.c_void_p
        free = ctypes.windll.kernel32.FreeLibrary
        free.argtypes = [ctypes.c_void_p]

        wrapper = root / 'forward.dll'
        with os.add_dll_directory(str(root)):
            target = ctypes.WinDLL(str(provider))
            try:
                for opt in ('-O0', '-Os', '-Oz'):
                    build(wrapper, [forwarding, poison], opt)
                    exports, names, imports = read_exports(wrapper.read_bytes())
                    assert exports == {11: 'forward-target.Target', 12: 'forward-target.#7',
                        13: 'forward-target.#7', 14: 'forward-target.Value',
                        15: 'kernel32.GetCurrentProcessId', 16: 'absent-white-dll.Missing',
                        17: 'forward-target.dll.Target', 18: 'forward-target.dll.#7'}
                    assert names == {'Named': 11, 'Ordinal': 12, 'Data': 14, 'Pid': 15, 'Lazy': 16,
                        'Qualified': 17, 'QualifiedOrdinal': 18}
                    assert 'forward-target.dll' not in imports and 'absent-white-dll.dll' not in imports
                    library = ctypes.WinDLL(str(wrapper))
                    try:
                        for name in ('Named', 'Ordinal', 'Qualified', 'QualifiedOrdinal'):
                            function = getattr(library, name)
                            function.restype = ctypes.c_int
                            assert function() == 42
                        library.Pid.restype = ctypes.c_uint
                        assert library.Pid() == os.getpid()
                        assert ctypes.c_int.in_dll(library, 'Data').value == 42
                        hidden = get_proc(library._handle, 13)
                        assert hidden and ctypes.WINFUNCTYPE(ctypes.c_int)(hidden)() == 42
                        name_buffer = ctypes.create_string_buffer(b'Hidden')
                        assert not get_proc(library._handle, ctypes.cast(name_buffer, ctypes.c_void_p))
                    finally:
                        assert free(library._handle)
                    members, entries = read_library(wrapper.with_suffix('.lib').read_bytes())
                    assert b'Data' not in entries and b'__imp_Data' in entries and b'Hidden' in entries
                    hidden_member = members[entries[b'Hidden']]
                    assert struct.unpack_from('<HH', hidden_member, 16) == (13, 0)
                    assert hidden_member[20:].split(b'\0')[:2] == [b'Hidden', b'forward.dll']
                    checks += 10
            finally:
                assert free(target._handle)

        caller = save('caller.wl', b'extern "c" { func Named() -> Int; func Ordinal() -> Int; func Hidden() -> Int; }\n'
            b'func main() -> Int { if (Named()!=42 || Ordinal()!=42 || Hidden()!=42) { return 1; } '
            b'print("PASS: forwarded imports"); return 0; }\n')
        output = root / 'caller.exe'
        child = subprocess.run([str(compiler), str(caller), '--backend=machine', '--linker=white',
            '-Oz', '-o', str(output), str(wrapper.with_suffix('.lib'))], cwd=repo, env=env,
            capture_output=True, timeout=60)
        assert child.returncode == 0, child.stdout + child.stderr
        child = subprocess.run([str(output)], cwd=root, capture_output=True, timeout=15)
        assert child.returncode == 0 and b'PASS:' in child.stdout, child
        checks += 2

        for spelling in ('Public=provider.#0', 'Public=provider.#65536', 'Public=provider.#-1', 'Public=provider.dll.#0',
                         'Public=.Target', 'Public=provider.', 'Public=dir/provider.Target'):
            bad = save('bad.obj', object_bytes([directive('/export:' + spelling)]))
            build(root / 'invalid.dll', [bad], success=False, needle='forwarder')
        conflict = save('conflict.obj', object_bytes([directive('/export:Named=forward-target.Target '
            '/export:Named=forward-target.Other')]))
        build(root / 'invalid.dll', [conflict], success=False, needle='Conflicting')

        if llvm:
            tools = Path(llvm)
            reference = root / 'lld.dll'
            result = subprocess.run([str(tools / 'clang.exe'), '--target=x86_64-pc-windows-msvc',
                '-fuse-ld=lld', '-nostdlib', '-shared', str(forwarding), '-Xlinker', '/noentry',
                '-o', str(reference)], capture_output=True, timeout=30)
            assert result.returncode == 0, result.stdout + result.stderr
            assert read_exports(reference.read_bytes())[:2] == read_exports(wrapper.read_bytes())[:2]
            host = save('host.c', b'__declspec(dllimport) int Named(void);\n'
                b'__declspec(dllimport) int Ordinal(void);\n__declspec(dllimport) int Hidden(void);\n'
                b'extern __declspec(dllimport) int Data;\n'
                b'int main(void) { return Named()!=42 || Ordinal()!=42 || Hidden()!=42 || Data!=42; }\n')
            obj = root / 'host.obj'
            compiled = subprocess.run([str(tools / 'clang.exe'), '--target=x86_64-pc-windows-msvc',
                '-c', str(host), '-o', str(obj)], capture_output=True, timeout=30)
            assert compiled.returncode == 0, compiled.stderr
            exe = root / 'host.exe'
            linked = subprocess.run([str(tools / 'clang.exe'), '--target=x86_64-pc-windows-msvc',
                '-fuse-ld=lld', '-nostdlib', '-Xlinker', '/entry:main', '-Xlinker', '/subsystem:console',
                str(obj), str(wrapper.with_suffix('.lib')), '-o', str(exe)],
                capture_output=True, timeout=30)
            assert linked.returncode == 0, linked.stderr
            child = subprocess.run([str(exe)], cwd=root, capture_output=True, timeout=15)
            assert child.returncode == 0, child
            checks += 3
    print(f'PASS: PE forwarder driver ({checks} checks)')


if __name__ == '__main__':
    check_forwarders(Path(sys.argv[1]).resolve(), sys.argv[2] if len(sys.argv) > 2 else None)
