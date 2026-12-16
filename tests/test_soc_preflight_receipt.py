"""Exercise stable receipt validation with the checked-in SOC gate."""

import hashlib
import json
import sys
from pathlib import Path

import pytest


GATE = Path(__file__).resolve().parents[1] / "ci" / "prerelease-gate-soc.sh"
REV_120 = "120_soc_intake_processing_state"
REV_149 = "149_licenses_tables"
GENERIC_PROOF = "previous_backend_target_schema_health_verified"
LEGACY_PROOF = "previous_backend_schema120_health_verified"


@pytest.mark.parametrize(
    ("manifest_revision", "receipt_revision", "proof", "expected_error"),
    [
        (REV_149, REV_149, GENERIC_PROOF, None),
        (REV_120, REV_120, LEGACY_PROOF, None),
        (REV_149, REV_120, GENERIC_PROOF, "does not bind release inputs"),
        (REV_149, REV_149, LEGACY_PROOF, "lacks previous backend health"),
        ("", "", GENERIC_PROOF, "does not bind release inputs"),
    ],
)
def test_preflight_receipt_binds_previous_backend_health_to_target_schema(
    tmp_path, monkeypatch, manifest_revision, receipt_revision, proof, expected_error,
):
    release = tmp_path / "release"
    sbom = release / "sbom"
    sbom.mkdir(parents=True)
    commit = "a" * 40
    version = "1.0.6"
    manifest = release / "release-manifest.yaml"
    manifest.write_text(
        f'product: neosecra-soc\nedition: soc\nversion: {version}\n'
        f'channel: stable\nbuild_commit: {commit}\ndatabase_revision: "{manifest_revision}"\n'
        'verification:\n  release_package_ready: true\n  rollback_runtime_verified: true\n'
        '  rollback_pointer: /var/lib/neosecra/soc/rollback-pointer\n',
        encoding="utf-8",
    )
    (release / "checksums.sha256").write_text(
        f"{hashlib.sha256(manifest.read_bytes()).hexdigest()}  release/release-manifest.yaml\n",
        encoding="utf-8",
    )
    for name in ("ai", "backend", "caddy", "frontend", "nginx", "postgres", "redis"):
        (sbom / f"{name}.spdx.json").write_text(
            json.dumps({"spdxVersion": "SPDX-2.3", "packages": [{}]}), encoding="utf-8"
        )
    digests = {}
    for label in ("archive", "bundle", "images_lock"):
        artifact = tmp_path / label
        artifact.write_text(label, encoding="utf-8")
        digests[f"{label}_sha256"] = hashlib.sha256(artifact.read_bytes()).hexdigest()
    receipt = tmp_path / "receipt.json"
    receipt.write_text(json.dumps({
        **digests,
        "format": "soc-stable-preflight-v1",
        "version": version,
        "source_revision": commit,
        "previous_images_lock_sha256": "b" * 64,
        "poc_backup_path": "/var/backups/neosecra-soc/test",
        "target_database_revision": receipt_revision,
        "poc_backup_checksum_verified": True,
        "isolated_postgres_restore_verified": True,
        "isolated_redis_restore_verified": True,
        proof: True,
    }), encoding="utf-8")
    gate_script = GATE.read_text(encoding="utf-8").rsplit("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
    args = [
        GATE, tmp_path, *(tmp_path / name for name in ("archive", "bundle", "images_lock")),
        version, "minisign-package-v1", receipt,
    ]
    monkeypatch.setattr(sys, "argv", [str(arg) for arg in args])
    code = compile(gate_script, str(GATE), "exec")
    if expected_error:
        with pytest.raises(SystemExit, match=expected_error):
            exec(code, {})
    else:
        exec(code, {})
