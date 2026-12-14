"""Run checked Zig library tests under Valgrind Memcheck and/or ThreadSanitizer on Linux."""
import argparse
import os
from pathlib import Path
import platform
import shutil
import sys
import tempfile

from check import build_go, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--go", type=Path, help="also generate reference error catalog fixtures from this checkout")
    parser.add_argument("--tool", choices=("memcheck", "tsan", "both"), default="memcheck")
    args = parser.parse_args()
    valgrind = shutil.which("valgrind")
    if args.tool != "tsan" and not valgrind:
        parser.error("install Valgrind or add its bin directory to PATH")
    env = os.environ.copy()
    env.pop("REGION127_ERROR_CASES", None)
    with tempfile.TemporaryDirectory() as d:
        work = Path(d)
        if args.go:
            build_go(args.go.resolve(), work)
            env["REGION127_ERROR_CASES"] = str(work / "error-cases.ndjson")
        # Only the instrumented executables link libc. This makes the
        # backing allocations visible to the external memory checkers.
        build = ("zig", "test", "src/main.zig", "-ODebug", "-fllvm", "-lc", "-j3", "--test-no-exec")
        if args.tool in ("memcheck", "both"):
            binary = work / "tests-checked"
            # Valgrind 3.22 on x86-64 cannot translate SHA extensions emitted
            # for the host CPU. LLVM supplies readable debug line tables.
            target = ["-mcpu=x86_64_v2"] if platform.machine() == "x86_64" else []
            run(*build, "-fvalgrind", *target, f"-femit-bin={binary}")
            # Exercise both policies. The default scheduler exposed a late
            # futex wake that did not show up under fair scheduling.
            for scheduler in ((), ("--fair-sched=yes",)):
                run(valgrind, "--tool=memcheck", *scheduler, "--leak-check=full", "--show-leak-kinds=all",
                    "--errors-for-leak-kinds=definite,indirect,possible", "--error-exitcode=97",
                    "--track-origins=yes", binary, env=env)
        if args.tool in ("tsan", "both"):
            binary = work / "tests-threaded"
            threaded = {**env, "TSAN_OPTIONS": "halt_on_error=1"}
            run(*build, "-fsanitize-thread", f"-femit-bin={binary}")
            run(binary, env=threaded)
            server = work / "region127-tsan"
            run("zig", "build-exe", "src/main.zig", "-fllvm", "-fsanitize-thread", "-j3", "-ODebug",
                "-lc", f"-femit-bin={server}")
            run(sys.executable, "tests/soak.py", "--server", server, "--clients", "8", "--batches", "3",
                "--cycles", "8", env=threaded)


if __name__ == "__main__":
    main()
