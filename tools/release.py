"""Build Region 127 release assets from committed source on Linux, without publishing."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from email.utils import formatdate
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
PROJECT = "https://github.com/LynnColeArt/region127"
PROGRAMS = ("region127", "region127-import-go")
TARGETS = {
    "linux-amd64": "x86_64-linux-musl",
    "linux-arm64": "aarch64-linux-musl",
    "macos-amd64": "x86_64-macos.13.0",
    "macos-arm64": "aarch64-macos.13.0",
}


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def compress(source, destination):
    with destination.open("xb") as stream:
        subprocess.run(["gzip", "-9n", "-c", source], stdout=stream, check=True)


def debian(work, tree, archive, info, epoch):
    arch = info["platform"].split("-")[1]
    version = info["version"] + "-1"
    package = work / "package"
    control = package / "DEBIAN"
    doc = package / "usr/share/doc/region127"
    bins = package / "usr/bin"
    for folder in (control, doc, bins):
        folder.mkdir(parents=True)

    for name in PROGRAMS:
        shutil.copy(tree / name, bins / name)
    shutil.copy(tree / "NOTICE.md", doc / "copyright")
    compress(tree / "README.md", doc / "README.md.gz")
    (doc / "debian-provenance.json").write_text(json.dumps({
        **info, "upstream_asset": archive.name, "upstream_sha256": sha(archive),
        "debian_version": version,
    }, indent=2) + "\n")
    maintainer = "LynnColeArt <lynncoleart@users.noreply.github.com>"
    changelog = work / "changelog"
    changelog.write_text(f"""region127 ({version}) unstable; urgency=medium

  * Package upstream Region 127 {info['version']} for {arch}.

 -- {maintainer}  {formatdate(epoch, usegmt=False).replace('-0000', '+0000')}
""")
    compress(changelog, doc / "changelog.Debian.gz")
    files = sorted(path for path in (package / "usr").rglob("*") if path.is_file())
    size = sum((path.stat().st_size + 1023) // 1024 for path in files)
    (control / "control").write_text(f"""Package: region127
Version: {version}
Architecture: {arch}
Section: devel
Priority: optional
Maintainer: {maintainer}
Installed-Size: {size}
Homepage: {PROJECT}
Description: Local AWS emulator for development and integration tests
 Run S3, SQS, Lambda, DynamoDB, EventBridge, Kinesis, Step Functions
 and S3 Vectors on IPv4 loopback. Includes the offline Flocigo snapshot
 importer. Installation does not start a service.
""")
    (control / "md5sums").write_text("".join(
        f"{hashlib.md5(path.read_bytes(), usedforsecurity=False).hexdigest()}  {path.relative_to(package)}\n"
        for path in files))
    for path in [package, *package.rglob("*")]:
        os.utime(path, (epoch, epoch))
    result = archive.parent / f"region127_{version}_{arch}.deb"
    subprocess.run(["dpkg-deb", "--root-owner-group", "--threads-max=1", "-Zxz", "--build", package, result],
                   check=True, env={**os.environ, "SOURCE_DATE_EPOCH": str(epoch)})


def build(platform, src, dest, source, revision, version, epoch):
    target = TARGETS[platform]
    work = src.parent / platform
    work.mkdir()
    subprocess.run(["zig", "build", "install", "migration-tool", "-j2", "-Dtarget=" + target,
                    "-Dcpu=baseline", "-Doptimize=ReleaseSafe", "--prefix", work],
                   cwd=src, check=True)
    tree = work / f"region127-{version}-{platform}"
    tree.mkdir()
    for name in PROGRAMS:
        path = work / "bin" / name
        kind = output("file", "-b", path)
        machine = "x86-64" if platform.endswith("amd64") else "aarch64"
        if platform.startswith("linux"):
            valid = "ELF 64-bit" in kind and machine in kind and "statically linked" in kind
        else:
            valid = "Mach-O 64-bit" in kind and ("x86_64" if machine == "x86-64" else "arm64") in kind
        if not valid:
            raise ValueError(f"Unexpected binary for {target}: {kind}")
        shutil.copy(path, tree / name)
        (tree / name).chmod(0o755)
    for name in ("README.md", "NOTICE.md"):
        shutil.copyfile(src / name, tree / name)
    info = {
        "version": version, "platform": platform, "target": target,
        "upstream_release": f"{PROJECT}/releases/tag/v{version}", "upstream_commit": revision,
        "source": source.name, "source_sha256": sha(source),
        "zig": output("zig", "version"), "optimize": "ReleaseSafe", "cpu": "baseline",
        "sha256": {name: sha(tree / name) for name in PROGRAMS},
    }
    (tree / "provenance.json").write_text(json.dumps(info, indent=2) + "\n")
    archive = dest / f"{tree.name}.tar.gz"
    tar = work / "binary.tar"
    subprocess.run(["tar", "--sort=name", "--owner=0", "--group=0", "--numeric-owner",
                    f"--mtime=@{epoch}", "-cf", tar, tree.name], cwd=work, check=True)
    compress(tar, archive)
    if platform.startswith("linux"):
        debian(work, tree, archive, info, epoch)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="new directory for release files")
    parser.add_argument("--jobs", type=int, choices=range(1, 5), default=2)
    args = parser.parse_args()
    os.umask(0o022)
    dest = args.destination.resolve()
    if dest.exists():
        parser.error("destination already exists")
    revision = output("git", "rev-parse", "HEAD")
    epoch = int(output("git", "show", "-s", "--format=%ct", revision))
    manifest = output("git", "show", f"{revision}:build.zig.zon")
    version = re.search(r'\.version = "(\d+\.\d+\.\d+)"', manifest)[1]
    zig = re.search(r'\.minimum_zig_version = "([^"]+)"', manifest)[1]
    if output("zig", "version") != zig:
        parser.error(f"use Zig {zig} for this release")
    print(f"Building v{version} at {revision}", flush=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        work = Path(tmp)
        assets = work / "assets"
        assets.mkdir()
        name = f"region127-{version}"
        source = assets / f"{name}-source.tar.gz"
        tar = work / "source.tar"
        subprocess.run(["git", "-c", "tar.umask=0022", "archive", "--prefix=" + name + "/",
                        "-o", tar, revision], cwd=ROOT, check=True)
        compress(tar, source)
        subprocess.run(["tar", "-xf", tar], cwd=work, check=True)
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            tasks = [pool.submit(build, target, work / name, assets, source, revision, version, epoch)
                     for target in TARGETS]
            for task in tasks:
                task.result()
        checks = "".join(f"{sha(path)}  {path.name}\n" for path in sorted(assets.iterdir()))
        (assets / "SHA256SUMS").write_text(checks)
        assets.rename(dest)
        print(checks, end="")


if __name__ == "__main__":
    main()
