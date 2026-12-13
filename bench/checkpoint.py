"""Keep each successful process for a restartable, ordered benchmark series."""
import argparse
import csv
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import run
import summary


def digest(path):
    if path.is_file():
        with path.open("rb") as source:
            return hashlib.file_digest(source, "sha256").hexdigest()
    if not path.is_dir():
        raise FileNotFoundError(path)
    # JVM size includes application dependencies. Verify all of them.
    files = [(str(f.relative_to(path)), digest(f)) for f in sorted(path.rglob("*")) if f.is_file()]
    return hashlib.sha256(json.dumps(files).encode()).hexdigest()


def identity(paths):
    result = {key: digest(Path(path)) for key, path in paths.items()}
    if "java" in paths:
        result["java_runtime"] = subprocess.check_output(["java", "-version"], stderr=subprocess.STDOUT, text=True)
    result["runner"] = digest(Path(run.__file__))
    return result


def publish(file, data):
    # Never expose partial rows or overwrite an earlier completed process.
    with tempfile.NamedTemporaryFile(dir=file.parent, mode="w", encoding="utf-8") as tmp:
        tmp.write(data)
        tmp.flush()
        os.fsync(tmp.fileno())
        os.link(tmp.name, file)


def create(work, args, sizes, out):
    folder = work / "checkpoints"
    folder.mkdir(mode=0o700)
    paths = {key: str(getattr(args, key.replace("-", "_"))) for key in (*sizes, "driver")}
    config = dict(count=args.count, rounds=args.rounds, sizes=sizes, paths=paths, identity=identity(paths))
    publish(folder / "config.json", json.dumps(config, indent=2) + "\n")
    print(f"Saving each completed server run in {folder}", file=sys.stderr)
    collect(folder, config, out)


def block(data, trial, name, count, size):
    rows = list(csv.DictReader(io.StringIO(data), fieldnames=run.HEADER))
    if any(None in r or None in r.values() for r in rows):
        raise SystemExit("Malformed checkpoint row")
    summary.validate(rows, [(trial, name)])
    if any(int(r["operations"]) != count or int(r["bytes"]) != size for r in rows):
        raise SystemExit("Checkpoint count or size does not match the series")
    return rows


def collect(folder, config, out):
    sizes = config["sizes"]
    args = argparse.Namespace(count=config["count"], rounds=config["rounds"])
    for name, path in config["paths"].items():
        setattr(args, name.replace("-", "_"), Path(path))
    schedule = [(i+1, name) for i in range(args.rounds)
                for name in run.server_order(list(sizes), i)]
    with (folder / "lock").open("a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        files = [folder / f"{i:04d}-{name}.csv" for i, (_, name) in enumerate(schedule)]
        saved = sorted(folder.glob("*.csv"))
        if saved != files[:len(saved)]:
            raise SystemExit("Unexpected or missing checkpoint files")
        rows = []
        for (trial, name), file in zip(schedule, files, strict=True):
            if file.exists():
                rows.extend(block(file.read_text(), trial, name, args.count, sizes[name]))
                continue
            result = io.StringIO()
            run.run(args, name, trial, sizes[name], csv.writer(result, lineterminator="\n"))
            data = result.getvalue()
            rows.extend(block(data, trial, name, args.count, sizes[name]))
            publish(file, data)
        summary.validate(rows, schedule)
        out.writerow(run.HEADER)
        out.writerows([r[k] for k in run.HEADER] for r in rows)


def resume(work, out):
    folder = work / "checkpoints"
    config = json.loads((folder / "config.json").read_text())
    if config["identity"] != identity(config["paths"]):
        raise SystemExit("A benchmark binary, JVM, application or driver has changed")
    collect(folder, config, out)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="existing BENCH_STATE directory from the same machine")
    options = parser.parse_args()
    resume(options.directory, csv.writer(sys.stdout, lineterminator="\n"))
