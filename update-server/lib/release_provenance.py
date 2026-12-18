"""Stage signed release explanations without changing migration policy."""
import json
import sys
from pathlib import Path

from channel import merge_extra


path = Path(sys.argv[1])
if path.stat().st_size > 128 * 1024:
    raise SystemExit("[ERROR] release provenance metadata is too large")
try:
    data = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, ValueError) as exc:
    raise SystemExit("[ERROR] invalid release provenance metadata") from exc

fields = {
    "schema_version", "version", "source_commit", "package_sha256",
    "migration_required", "purpose", "impact", "admin_action", "release_notes",
}
if not isinstance(data, dict) or set(data) != fields:
    raise SystemExit("[ERROR] release provenance metadata fields are invalid")
merge_extra(sys.argv[2], {"release_provenance": data})
