import argparse
import hashlib
import os
import re
import shutil
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

RESERVE = 1024 ** 3
CHUNK = 1024 ** 2
BACKUP_NAME = re.compile(r"[0-9]{8}T[0-9]{6}Z-(?P<version>[0-9]+\.[0-9]+\.[0-9]+)")


def require_space(root, needed):
    free = shutil.disk_usage(root).free
    if free < needed:
        raise ValueError(f"Backup filesystem has {free} free bytes, requires at least {needed} bytes")
    if hasattr(os, "statvfs"):
        fs = os.statvfs(root)
        if fs.f_files and fs.f_favail < 16:
            raise ValueError("Backup filesystem has fewer than 16 available inodes")


def guarded_copy(root, source, destination):
    while block := source.read(CHUNK):
        require_space(root, RESERVE + len(block))
        destination.write(block)
        destination.flush()


def completed_backup(path):
    match = BACKUP_NAME.fullmatch(path.name)
    if not match or path.is_symlink() or not path.is_dir():
        return None
    version = match["version"]
    payloads = [f"neosecra-{version}-db.sql.gz.age", f"neosecra-{version}-config.tar.gz.age"]
    names = ["MANIFEST", *payloads, *(f"{name}.sha256" for name in payloads)]
    try:
        contents = {entry.name: entry for entry in path.iterdir()}
        if set(contents) != set(names) or any(entry.is_symlink() or not entry.is_file() for entry in contents.values()):
            return None
        lines = contents["MANIFEST"].read_text(encoding="utf-8").splitlines()
        metadata = dict(line.split(": ", 1) for line in lines if ": " in line)
        if (metadata.get("product") not in {"assessment", "neosecra-security-health", "security-health"}
                or metadata.get("encrypted") != "age" or metadata.get("version") != version):
            return None
        created_at = datetime.fromisoformat(metadata["backup_time"].replace("Z", "+00:00"))
        if created_at.tzinfo is None:
            return None
        digests = {}
        for name in payloads:
            sidecar = contents[f"{name}.sha256"].read_text(encoding="ascii").strip()
            digest, separator, filename = sidecar.partition("  ")
            if (not separator or filename != name or not re.fullmatch(r"[0-9a-f]{64}", digest)
                    or f"  - {name} ({digest})" not in lines):
                return None
            with contents[name].open("rb") as stream:
                if stream.readline(32) != b"age-encryption.org/v1\n" or not stream.read(1):
                    return None
            digests[name] = digest
    except (OSError, ValueError, KeyError):
        return None
    return created_at, names, digests


def valid_checksums(path, digests):
    for name, expected in digests.items():
        digest = hashlib.sha256()
        with (path / name).open("rb") as stream:
            for block in iter(lambda: stream.read(CHUNK), b""):
                digest.update(block)
        if digest.hexdigest() != expected:
            return False
    return True


def apply_retention(root, rollback_version, current_backup, apply, now=None):
    entries = list(root.iterdir())
    backups = [(details, path) for path in entries if (details := completed_backup(path))]
    backups.sort(key=lambda item: (item[0][0], item[1].name), reverse=True)
    protected = {Path(current_backup).resolve()}
    # Keep the exact implicit rollback choice as well as the current operation's backup.
    rollback_entries = [
        path for path in entries if path.name.endswith(f"-{rollback_version}")
        and not path.is_symlink() and path.is_dir()
    ]
    if rollback_entries:
        protected.add(max(rollback_entries, key=lambda path: (path.stat().st_mtime_ns, path.name)).resolve())
    verified_count = 0
    cutoff = (now or datetime.now(timezone.utc)) - timedelta(days=30)
    for (created, names, digests), path in backups:
        required = created >= cutoff or path.resolve() in protected
        if verified_count >= 3 and required:
            continue
        try:
            if not valid_checksums(path, digests):
                print(f"Retained: {path.name} has an invalid checksum")
                continue
        except OSError:
            print(f"Retained: {path.name} could not be checksum verified")
            continue
        verified_count += 1
        if verified_count <= 3 or required:
            continue
        if not apply:
            print(f"Eligible after verification: {path.name}")
            continue
        # Remove only the known files. Never recursively delete a tree.
        retiring = root / f".retiring-{path.name}"
        if retiring.exists() or retiring.is_symlink():
            raise ValueError(f"An interrupted retention operation needs inspection: {retiring.name}")
        path.rename(retiring)
        for name in names:
            (retiring / name).unlink()
        retiring.rmdir()
        print(f"Rotated verified backup: {path.name}")
    print(f"Backup retention: checked {verified_count} checksums, {len(entries) - len(backups)} unmanaged or incomplete")


def main():
    parser = argparse.ArgumentParser(description="Capacity and retention for encrypted Assessment upgrade backups")
    commands = parser.add_subparsers(dest="command", required=True)
    preflight = commands.add_parser("preflight")
    preflight.add_argument("root", type=Path)
    preflight.add_argument("database_bytes", type=int)
    guard = commands.add_parser("guard")
    guard.add_argument("root", type=Path)
    retain = commands.add_parser("retain")
    retain.add_argument("root", type=Path)
    retain.add_argument("rollback_version")
    retain.add_argument("current_backup")
    retain.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    try:
        root = args.root.resolve(strict=True)
        if args.command == "preflight":
            if args.database_bytes <= 0:
                raise ValueError("Database size could not be measured")
            required = RESERVE + args.database_bytes * 2
            require_space(root, required)
            print(f"Backup space verified: estimated {required} bytes with reserve")
        elif args.command == "guard":
            guarded_copy(root, sys.stdin.buffer, sys.stdout.buffer)
        else:
            apply_retention(root, args.rollback_version, args.current_backup, args.apply)
    except (OSError, ValueError) as exc:
        parser.exit(12, f"Assessment backup protection: {exc}\n")


if __name__ == "__main__":
    main()
