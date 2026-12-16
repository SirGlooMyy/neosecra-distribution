"""Stream an Assessment dump after checking RLS policy and COPY completeness."""

import argparse
import subprocess
import sys

from app.config import settings
from app.shared import db_backup


def forward(lines, output):
    for line in lines:
        if output is not None:
            output.write(line)
        yield line


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    try:
        env = db_backup.backup_env(settings.database_url)
        run = db_backup.subprocess_runner(env)
        expected = db_backup.preflight(run)
        supported = None
        if expected.client_major > expected.server_major:
            supported = db_backup._query(run, db_backup.SETTINGS_SQL)
            if not isinstance(supported, list) or not supported or not all(isinstance(item, str) for item in supported):
                raise db_backup.BackupError("Restore target session settings could not be verified")
        with subprocess.Popen(
            db_backup.dump_command("--format=plain", "--lock-wait-timeout=30s"),
            env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, encoding="utf-8",
        ) as dump:
            lines = dump.stdout
            if supported is not None:
                lines = db_backup.filter_restore_header(lines, supported)
            try:
                db_backup.verify_dump(forward(lines, None if args.verify_only else sys.stdout), expected)
                if dump.wait(timeout=60) != 0:
                    raise db_backup.BackupError("PostgreSQL returned a failed exit status for the backup stream")
                if not args.verify_only:
                    sys.stdout.flush()
            finally:
                if dump.poll() is None:
                    dump.kill()
        print(f"Assessment backup COPY verification passed for {len(expected)} RLS tables", file=sys.stderr)
        return 0
    except db_backup.BackupError as error:
        print(str(error), file=sys.stderr)
    except (OSError, UnicodeError, subprocess.SubprocessError):
        print("Assessment verified backup stream could not be completed", file=sys.stderr)
    return 12


if __name__ == "__main__":
    raise SystemExit(main())
