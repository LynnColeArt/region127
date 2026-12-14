"""Exercise the server with the AWS SDK for Go v2 and local fixture credentials."""
import os
import subprocess

from support import ROOT, Server

if __name__ == "__main__":
    with Server(flags=["-verify-signatures"], env={
        "REGION127_ACCESS_KEY_ID": "fixture", "REGION127_SECRET_ACCESS_KEY": "fixture"
    }) as server:
        subprocess.run(["go", "test", "-mod=readonly", "-count=1", "-v", "."],
                       env={**os.environ, "REGION127_TEST_ADDRESS": server.host},
                       cwd=ROOT / "tests/go-sdk", check=True)
