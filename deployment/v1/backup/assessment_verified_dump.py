"""Development entry point; assembled Assessment packages ship the standalone verifier."""

import argparse
import subprocess
import sys

from app.config import settings
from app.shared import db_backup


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stream", action="store_true")
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    try:
        return db_backup.stream_verified_dump(settings.database_url, verify_only=args.verify_only)
    except db_backup.BackupError as error:
        print(str(error), file=sys.stderr)
    except (OSError, UnicodeError, subprocess.SubprocessError):
        print("Assessment verified backup stream could not be completed", file=sys.stderr)
    return 12


if __name__ == "__main__":
    raise SystemExit(main())
