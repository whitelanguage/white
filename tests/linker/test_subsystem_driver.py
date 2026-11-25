"""Check PE subsystem selection and run both startup modes without showing test windows."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def subsystem(data):
    pe, = struct.unpack_from("<I", data, 60)
    assert data[pe:pe + 4] == b"PE\0\0"
    return struct.unpack_from("<H", data, pe + 24 + 68)[0]


def check_subsystem(compiler):
    repo = Path(__file__).resolve().parents[2]
    source = repo / "tests/fixtures/linker/subsystem.wl"
    env = os.environ.copy()
    env['WL_PATH'] = str(repo)
    checks = 0
    with tempfile.TemporaryDirectory(prefix="white-subsystem-") as temporary:
        root = Path(temporary)
        env['TEMP'] = env['TMP'] = str(root)
        simple = root / 'simple.wl'
        simple.write_text('func main() -> Int {\n    print("PASS: GUI main");\n    return 0;\n}\n', encoding='ascii')

        def invoke(args, success=True, native=False):
            nonlocal checks
            selected = env.copy()
            if native:
                selected['PATH'] = ''
            result = subprocess.run([str(compiler), *map(str, args)], cwd=root, env=selected,
                                    capture_output=True, timeout=90)
            text = (result.stdout + result.stderr).decode('utf-8', errors='replace')
            assert (result.returncode == 0) == success, (args, result.returncode, text)
            assert 'InternalCompilerError' not in text, text
            checks += 1
            return text

        def execute(output, mode):
            nonlocal checks
            marker = root / 'result.txt'
            marker.unlink(missing_ok=True)
            startup = subprocess.STARTUPINFO()
            startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
            startup.wShowWindow = 0
            # Request a fresh console for a console image, the test runner itself may be detached.
            # GUI images stay detached, SW_HIDE keeps the console control out of the user's way.
            result = subprocess.run([str(output), str(marker), mode, '', '你好 quoted "arg"'],
                                    startupinfo=startup, creationflags=subprocess.CREATE_NEW_CONSOLE,
                                    capture_output=True, timeout=15)
            assert result.returncode == 37, (mode, result.returncode, result.stdout, result.stderr)
            assert marker.read_text(encoding='utf-8') == f'PASS: {mode} 你好 quoted "arg"'
            assert f'PASS: redirected output from {mode}'.encode() in result.stdout, result.stdout
            checks += 1

        help_text = invoke(['--help'])
        assert '-mwindows' in help_text and '--subsystem' not in help_text
        for backend in ('llvm', 'wir', 'machine'):
            links = ('clang', 'white') if backend == 'machine' else ('clang',)
            for linker in links:
                for opt in ('-O0', '-O2'):
                    for gui in (False, True):
                        output = root / f'{backend}-{linker}-{opt}-{gui}.exe'
                        flags = ['--backend=' + backend, '--linker=' + linker, opt, '-o', output]
                        if gui:
                            flags.append('-mwindows')
                        invoke([source, *flags], native=linker == 'white')
                        assert subsystem(output.read_bytes()) == (2 if gui else 3)
                        execute(output, 'windows' if gui else 'console')
                        if gui:
                            data = output.read_bytes()
                            invoke([source, *flags, '-mwindows'], native=linker == 'white')
                            if linker == 'white':
                                assert output.read_bytes() == data
                            else:
                                # External linkers can stamp a new time or build ID on each invocation.
                                assert subsystem(output.read_bytes()) == 2
                                execute(output, 'windows')
                            # main() uses a different startup path from main(argc, argv).
                            leaf = root / f'leaf-{backend}-{linker}-{opt}.exe'
                            invoke([simple, '--backend=' + backend,
                                    '--linker=' + linker, opt, '-mwindows', '-o', leaf], native=linker == 'white')
                            assert subsystem(leaf.read_bytes()) == 2
                            startup = subprocess.STARTUPINFO()
                            startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
                            startup.wShowWindow = 0
                            child = subprocess.run([str(leaf)], startupinfo=startup,
                                                   creationflags=subprocess.CREATE_NEW_CONSOLE,
                                                   capture_output=True, timeout=15)
                            assert child.returncode == 0 and b'PASS:' in child.stdout, child
                            checks += 1
        output = root / 'protected.exe'
        for flags in (['--target=x86_64-unknown-linux-gnu'], ['--target=aarch64-unknown-linux-gnu'],
                      ['--target=x86_64-apple-darwin'], ['--shared'], ['-c'], ['-S'], ['--emit-llvm'], ['--emit-wir']):
            output.write_bytes(b'untouched')
            message = invoke([source, '-mwindows', '-o', output, *flags], success=False)
            assert '-mwindows requires' in message, message
            assert output.read_bytes() == b'untouched'
        assert not list(root.glob('wlc_tmp_*')), list(root.iterdir())
    print(f'PASS: Windows subsystem driver ({checks} checks)')


if __name__ == '__main__':
    if os.name != 'nt':
        raise SystemExit('This suite executes Windows programs.')
    check_subsystem(Path(sys.argv[1]).resolve())
