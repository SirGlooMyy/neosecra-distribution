from datetime import datetime, timedelta, timezone
import hashlib
import importlib.util
import io
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[1]
POLICY = ROOT / "deployment" / "v1" / "backup" / "retention.py"
spec = importlib.util.spec_from_file_location("assessment_retention", POLICY)
retention = importlib.util.module_from_spec(spec)
spec.loader.exec_module(retention)
NOW = datetime(2026, 12, 16, 12, tzinfo=timezone.utc)


def make_backup(root, days, version="1.3.93"):
    date = NOW - timedelta(days=days)
    path = root / f"{date:%Y%m%dT%H%M%SZ}-{version}"
    path.mkdir()
    lines = ["product: neosecra-security-health", f"version: {version}",
             "encrypted: age", f"backup_time: {date.isoformat()}", "files:"]
    for kind in ("db.sql.gz", "config.tar.gz"):
        name = f"neosecra-{version}-{kind}.age"
        body = b"age-encryption.org/v1\nfixture ciphertext"
        (path / name).write_bytes(body)
        digest = hashlib.sha256(body).hexdigest()
        (path / f"{name}.sha256").write_text(f"{digest}  {name}\n", encoding="ascii")
        lines.append(f"  - {name} ({digest})")
    (path / "MANIFEST").write_text("\n".join(lines) + "\n", encoding="utf-8")
    return path


def test_preflight_measures_the_backup_mount_before_writing(tmp_path, monkeypatch, capsys):
    available = retention.RESERVE + 200
    monkeypatch.setattr(retention.shutil, "disk_usage", lambda path: (
        SimpleNamespace(free=available) if path == tmp_path else pytest.fail("wrong mount")
    ))
    monkeypatch.setattr(retention.sys, "argv", ["retention", "preflight", str(tmp_path), "101"])
    with pytest.raises(SystemExit) as error:
        retention.main()
    assert error.value.code == 12
    assert "requires at least" in capsys.readouterr().err
    assert list(tmp_path.iterdir()) == []
    monkeypatch.setattr(retention.sys, "argv", ["retention", "preflight", str(tmp_path), "100"])
    retention.main()
    assert "Backup space verified" in capsys.readouterr().out


def test_stream_stops_before_consuming_the_reserve(tmp_path, monkeypatch):
    free = iter([retention.RESERVE + 4, retention.RESERVE + 3])
    monkeypatch.setattr(retention, "CHUNK", 4)
    monkeypatch.setattr(retention.shutil, "disk_usage", lambda path: SimpleNamespace(free=next(free)))
    out = io.BytesIO()
    with pytest.raises(ValueError, match="free bytes"):
        retention.guarded_copy(tmp_path, io.BytesIO(b"11112222"), out)
    assert out.getvalue() == b"1111"


def test_retention_keeps_recent_newest_three_and_rollback(tmp_path, capsys):
    recent = make_backup(tmp_path, 20)
    second = make_backup(tmp_path, 31)
    third = make_backup(tmp_path, 32)
    eligible = make_backup(tmp_path, 45)
    rollback = make_backup(tmp_path, 55, "1.3.90")
    current = make_backup(tmp_path, 65, "1.3.92")
    corrupt = make_backup(tmp_path, 40)
    next(corrupt.glob("*-db.sql.gz.age")).write_bytes(b"age-encryption.org/v1\nchanged")
    pinned = make_backup(tmp_path, 70)
    (pinned / ".keep").touch()
    unknown = tmp_path / "preupgrade-release-1.3.92"
    unknown.mkdir()
    held = (recent, second, third, rollback, current, corrupt, pinned, unknown)

    retention.apply_retention(tmp_path, "1.3.90", current, False, now=NOW)
    assert eligible.is_dir()
    assert "Eligible after verification" in capsys.readouterr().out

    retention.apply_retention(tmp_path, "1.3.90", current, True, now=NOW)
    assert not eligible.exists()
    assert all(directory.is_dir() for directory in held)
    retention.apply_retention(tmp_path, "1.3.90", current, True, now=NOW)
    assert all(directory.is_dir() for directory in held)


def test_upgrade_checks_capacity_before_backup_and_rotates_after_switch():
    script = (ROOT / "deployment" / "v1" / "upgrade" / "upgrade.sh").read_text(encoding="utf-8")
    before_backup = script.index("preflight_assessment_upgrade_backup || die")
    backup = script.index('ASSESSMENT_BACKUP_SPACE_GUARD="$BACKUP_SPACE_GUARD" bash')
    switch = script.rindex('switch_current "$TARGET"')
    retention_call = script.index("retain_assessment_upgrade_backups || warn")
    assert before_backup < backup < switch < retention_call
