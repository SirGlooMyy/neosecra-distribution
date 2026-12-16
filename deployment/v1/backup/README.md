# V1 Backup & Restore (Skeleton)

| Script | Status | What it does |
|---|---|---|
| `backup.sh` | SAFE / read-only | Runs `pg_dump` on the running V1 DB and writes a checksummed `MANIFEST`. Does **not** modify data. |
| `restore.sh` | SKELETON (non-applying) | Inspects a backup and prints the manual restore procedure. `--confirm` is refused. |

## Backup

```
backup/backup.sh --target /backups/neosecra-v1-<date>
```

- `pg_dump` is **read-only** — safe to run against a live stack.
- Output contains `neosecra-<version>-db.sql.gz.age`,
  `neosecra-<version>-config.tar.gz.age`, checksums and `MANIFEST`.
- Configure `age` and `BACKUP_AGE_RECIPIENT` or `BACKUP_AGE_RECIPIENTS_FILE`.
  Missing encryption settings or a stopped stack fail closed.

Assessment uses the signed backup helper and the running backend's verified
RLS backup context by default. The launcher runs the installed backend image
without starting its application service, including during rollback.
It streams the SQL to the existing
gzip/age pipeline. The helper verifies RLS scope and COPY row counts before
the encrypted artifacts are published. A failed verification aborts the
backup without falling back to another database role. Other products keep
their existing PostgreSQL dump path.

Upgrade tooling runs from the installed source release. For existing
Assessment versions that lack the verified helper, validate and provision
compatible signed updater tooling before scheduling the first upgrade to this
runtime. Publishing a new destination package alone cannot change the
pre-backup launcher on an older host.

## What is NOT in a backup (on purpose)

- `.env.v1` and configuration snapshots are included only in the encrypted
  config bundle; they are not published as plaintext backup artifacts.
- Volume/file snapshots (`uploads`, `reports`) — **not** auto-archived by this
  skeleton. Snapshot them separately if needed (e.g. `docker run --rm -v
  neosecra-v1_uploads:/d -v "$PWD:/o" alpine tar czf /o/uploads.tgz -C /d .`).
- Restore is **not implemented** — see `restore.sh`.

## Restore (manual, destructive)

```
restore/restore.sh --target <backup-dir>          # inspect + print steps
# then perform the DB reload manually under DBA supervision
```

Always validate a backup by restoring into an **isolated** instance before
relying on it for production rollback.

## Signed backup-restore rollback

`upgrade/rollback.sh --to <version> --auth <signed-auth.json>` locates the newest
`${BACKUP_ROOT}/*-<version>` pre-upgrade backup. `--from-backup <dir>` selects the
operator/upgrade-provided directory; product trigger files cannot select it.
Encrypted DB dumps take precedence over old `*-db.sql` dumps, which remain
readable with a legacy plaintext warning.

For encrypted dumps, `BACKUP_AGE_IDENTITY_FILE` must name a regular non-symlink
file with mode 0600 and root-only access. Decryption/decompression and a nonempty
SQL stream are verified before any changes, including in `--dry-run`. Before
stopping services, rollback calls `backup.sh` for an encrypted safety backup;
it requires the recipient setting even when restoring a legacy dump. SQL is
decrypted directly into strict `psql` replay, never into a plaintext file.
When the stack is stopped, rollback first starts only the current `postgres`
service and polls `pg_isready`, bounded by host `timeout` to 60 seconds. The
safety backup is always required and encrypted. Readiness failure exits 12 and
leaves postgres running for diagnosis; `--dry-run` never starts services.
`ROLLBACK_DB_WAIT_TIMEOUT` (1–60 seconds, default 60) and
`ROLLBACK_DB_WAIT_INTERVAL` (1–60 seconds, default 2) can shorten test waits.
Missing/unsafe identity, missing `age`, unreadable dumps or failed safety backup
stop rollback before service shutdown or schema reset. Keep the on-device
identity root-only: encryption protects copies exported off-device.

## Rotation

Standalone backups require an off-host copy and retention per
your policy. Never store backups on the same volume as the live database.


### Assessment upgrade backup capacity and retention

Before writing a pre-upgrade backup, the Assessment updater reads the size of
the live PostgreSQL database through its existing maintenance connection and
checks the filesystem that holds BACKUP_ROOT. The estimate reserves twice the
reported database size plus 1 GiB of free space. It also checks available
inodes. The stream stops before consuming the 1 GiB reserve even when the
estimate is exceeded. A failed attempt does not proceed to the migration.

After a successful upgrade, the updater reports rotation candidates by
default. Set BACKUP_RETENTION_MODE=apply in the installation configuration
after reviewing the report to allow rotation during future successful
upgrades. Rotation preserves the newest three checksum-verified encrypted
backups, every backup made in the last 30 days, the backup for the current
transaction, and the previous version's rollback selection. A backup folder
with an extra .keep file is also excluded. It only handles canonical,
complete encrypted backup directories whose files match their manifest and
checksums. Manually copied, incomplete, corrupt, plaintext and unrecognized
directories remain available for operator review.

Checksums verify the saved ciphertext. Keep an off-host copy and periodically
restore an encrypted backup into an isolated database to verify recoverability.
