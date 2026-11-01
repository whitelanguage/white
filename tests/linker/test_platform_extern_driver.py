"""Check automatic platform libraries on the native Linux Clang link path."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def run(command, cwd, env):
    result = subprocess.run([str(arg) for arg in command], cwd=cwd, env=env, capture_output=True,
                            text=True, encoding="utf-8", errors="replace", timeout=90)
    output = result.stdout + result.stderr
    assert result.returncode == 0, (command, result.returncode, output)
    return output


def check(compiler, clang):
    assert sys.platform == "linux", "This regression links native Linux executables"
    repo = Path(__file__).resolve().parents[2]
    env = dict(os.environ, WL_PATH=str(repo))
    env["PATH"] = str(clang.parent) + os.pathsep + env.get("PATH", "")
    with tempfile.TemporaryDirectory(prefix="white-platform-extern-") as temporary:
        root = Path(temporary)
        source = root / "windows.wl"
        program = root / "probe"
        flags = ["--backend=llvm", "-O0", "--verbose", "-o", program]
        source.write_text('import "process"\nfunc main() -> Int { return 0; }\n', encoding="ascii")
        output = run([compiler, source, *flags], root, env)
        names = set(re.findall(r"argv\[\d+\]: (-l\S+)", output))
        assert names and not (names & {"-lkernel32", "-lshell32"}), output
        run([program], root, env)

        c_source = root / "probe.c"
        library = root / "libkernel32.so"
        c_source.write_text("int extern_probe(void) { return 42; }\n", encoding="ascii")
        run([clang, "-shared", "-fPIC", "-nostdlib", c_source, "-o", library], root, env)
        source.write_text('import "process"\nextern "C" in "kernel32" { func extern_probe() -> Int; }\n'
                          'func main() -> Int { if (extern_probe() != 42) { return 1; } return 0; }\n',
                          encoding="ascii")
        output = run([compiler, source, *flags, "-L", root], root, env)
        names = set(re.findall(r"argv\[\d+\]: (-l\S+)", output))
        assert "-lkernel32" in names and "-lshell32" not in names, output
        run([program], root, dict(env, LD_LIBRARY_PATH=str(root) + os.pathsep + env.get("LD_LIBRARY_PATH", "")))
    print("PASS: target-aware platform libraries and explicit user extern")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
