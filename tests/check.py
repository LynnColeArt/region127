"""Build and verify Region 127 in Debug, ReleaseSafe or both modes."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from support import ROOT, DEFAULT


def run(*args, cwd=ROOT, env=None):
    print("+", " ".join(map(str, args)), flush=True)
    subprocess.run(args, cwd=cwd, check=True, env=env)


def build_go(repository, work):
    # The source checkout can contain unrelated changes. Compare its exact
    # committed revision and leave the checkout alone, including build files.
    run("git", "log", "-1", "--format=%H %s", cwd=repository)
    tar = work / "go.tar"
    run("git", "archive", "-o", tar, "HEAD", cwd=repository)
    run("tar", "-xf", tar, cwd=work)
    server = work / "flocigo"
    run("go", "test", "./...", cwd=work)
    run("go", "build", "-trimpath", "-ldflags=-s -w", "-o", server, "./cmd/floci",
        cwd=work, env={**os.environ, "CGO_ENABLED": "0"})
    # The independent Go catalog is not mounted in the server. Generate
    # live examples only after building the unaltered reference.
    shutil.copyfile(ROOT / "tests/fixtures/catalog_test.go",
                    work / "internal/errmap/region127_catalog_test.go")
    cases = work / "error-cases.ndjson"
    run("go", "test", "-count=1", "-run", "^TestRegion127Catalog$", "./internal/errmap",
        cwd=work, env={**os.environ, "REGION127_ERROR_CASES": str(cases)})
    print(f"Collected {len(cases.read_bytes().splitlines())} rendered errors from Go", flush=True)
    return server


def signing_cases(work):
    # Keep these vectors independent of the Go server, which does not require
    # a signature on its default routes.
    shutil.copyfile(ROOT / "tests/fixtures/sigv4/signatures_test.go",
                    work / "internal/sigv4/region127_signatures_test.go")
    cases = work / "signatures.ndjson"
    run("go", "test", "-count=1", "-run", "^TestRegion127Signatures$", "./internal/sigv4",
        cwd=work, env={**os.environ, "REGION127_SIGNATURE_CASES": str(cases)})
    print(f"Collected {len(cases.read_bytes().splitlines())} canonical requests and signatures from Go", flush=True)
    return cases


def go_smoke(server):
    """Rerun the original smoke tests and record a single known Go discrepancy."""
    import http_test
    http_test.server = server

    class Results(unittest.TextTestResult):
        def addFailure(self, test, error):
            # Keep the same positive assertion in the Zig test. Recognize
            # only Flocigo's exact SET title = :t tokenizer failure here.
            args = error[1].args
            if (test.id() == "http_test.API.test_update" and len(args) == 1
                    and isinstance(args[0], tuple) and args[0][:3] == ("POST", "/ddb/", 400)
                    and len(args[0]) == 4 and json.loads(args[0][3]) == {
                        "__type": "com.amazonaws.dynamodb.v20120810#ValidationException",
                        "message": "Invalid UpdateExpression: An expression attribute value used in the "
                                   "UpdateExpression is not defined; attribute value: t"}):
                print("Known Go discrepancy: test_update rejects the bound :t value", flush=True)
                return self.addExpectedFailure(test, error)
            return super().addFailure(test, error)

    tests = unittest.defaultTestLoader.loadTestsFromModule(http_test)
    if not unittest.TextTestRunner(resultclass=Results).run(tests).wasSuccessful():
        raise SystemExit("Flocigo smoke tests failed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("Debug", "ReleaseSafe", "both"), default="Debug")
    parser.add_argument("--go", type=Path, help="Flocigo source repository for live differential checks")
    parser.add_argument("--sdk", action="store_true", help="also run the boto3 suite in this Python environment")
    parser.add_argument("--go-sdk", action="store_true", help="also test with the AWS SDK for Go v2")
    args = parser.parse_args()
    os.environ["SERVER"] = str(DEFAULT)
    os.environ.pop("RUNTIME_FLAGS", None)
    os.environ.pop("REGION127_ERROR_CASES", None)
    run("zig", "version")
    run("zig", "fmt", "--check", "build.zig", "build.zig.zon", "src", "examples", "tests/signatures.zig", "tools")
    if args.sdk:
        run(sys.executable, "-c", "import boto3; print('boto3', boto3.__version__)")
    with tempfile.TemporaryDirectory() as tmp:
        go = build_go(args.go.resolve(), Path(tmp)) if args.go else None
        if go:
            go_smoke(go)
            vectors = signing_cases(Path(tmp))
        for mode in (("Debug", "ReleaseSafe") if args.mode == "both" else (args.mode,)):
            optimize = "-Doptimize=" + mode
            cases = ["-Derror-cases=" + str(Path(tmp) / "error-cases.ndjson")] if go else []
            run("zig", "build", "test", optimize, *cases, "--summary", "all")
            run("zig", "build", "example", optimize)
            run("zig", "build", optimize)
            if go:
                # Compile a separate consumer so this also tests the public module boundary.
                run("zig", "test", "-O", mode, "--dep", "region127", "-Mroot=tests/signatures.zig",
                    "-O", mode, "-Mregion127=src/root.zig",
                    env={**os.environ, "REGION127_SIGNATURE_CASES": str(vectors)})
                run(sys.executable, "tests/parity.py", go, "--zig", DEFAULT)
                run(sys.executable, "tests/edge_cases.py", go, "--zig", DEFAULT)
                run("zig", "build", "migration-tool", optimize)
                run(sys.executable, "tests/migration.py", go)
            else:
                run(sys.executable, "-m", "unittest", "discover", "-s", "tests")
            for suite in ("http_test", "safety", "regressions", "transport", "robustness", "extensions", "limits", "test_logs", "test_metrics", "test_schedules"):
                run(sys.executable, "-m", "unittest", "discover", "-s", "tests", "-p", suite + ".py")
            if args.sdk:
                run(sys.executable, "tests/sdk.py")
            if args.go_sdk:
                run(sys.executable, "tests/go_sdk.py")
            print(mode, "passed", flush=True)


if __name__ == "__main__":
    main()
