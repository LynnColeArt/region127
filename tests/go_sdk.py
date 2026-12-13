"""Exercise the server with the AWS SDK for Go v2 and local fixture credentials."""
import os
import subprocess

from support import ROOT, Server

if __name__ == "__main__":
    with Server(flags=["-verify-signatures"], env={
        "FLOCIZIG_ACCESS_KEY_ID": "fixture", "FLOCIZIG_SECRET_ACCESS_KEY": "fixture"
    }) as server:
        subprocess.run(["go", "test", "-mod=readonly", "-count=1", "-v", "."],
                       env={**os.environ, "FLOCIZIG_TEST_ADDRESS": server.host},
                       cwd=ROOT / "tests/go-sdk", check=True)
