#!/usr/bin/env bash
# Assessment-specific upgrade steps, kept apart from the generic transaction in
# upgrade/upgrade.sh so they can be exercised on their own.  Source after
# common.sh and docker.sh.  Every function is a no-op or the historic behaviour
# for any other product identity.
set -Euo pipefail

# Canonical product of the running installation (same mapping as the agent).
upgrade_product_code() {
  case "$(printf '%s' "${NEOSECRA_PRODUCT:-assessment}" | tr '[:upper:]' '[:lower:]')" in
    assessment|neosecra-security-health|security-health) printf 'assessment' ;;
    *) printf '%s' "$(printf '%s' "${NEOSECRA_PRODUCT:-assessment}" | tr '[:upper:]' '[:lower:]')" ;;
  esac
}
is_assessment_runtime() { [[ "$(upgrade_product_code)" == "assessment" ]]; }

# The CLI and agent must enforce the same signed version floor. Older installs
# are accepted only for the source schema revisions covered by migration proof.
check_assessment_upgrade_source() {
  is_assessment_runtime || return 0
  local current="$1" minimum="$2" mode revision
  mode="$(python3 - "$current" "$minimum" <<'PY'
import re
import sys

def version(value):
    match = re.fullmatch(r"([0-9]+)\.([0-9]+)\.([0-9]+)(?:-([0-9A-Za-z.-]+))?", value)
    if not match:
        raise ValueError("invalid version")
    return (*map(int, match.groups()[:3]), match.group(4) is None)

try:
    current = version(sys.argv[1])
    minimum = version(sys.argv[2]) if sys.argv[2] else None
    legacy = current < (1, 3, 48, 1)
    if (legacy and minimum is None) or (minimum is not None and current < minimum):
        raise ValueError("unsupported source")
except ValueError:
    raise SystemExit(1)
print("legacy" if legacy else "current")
PY
  )" || { err "Source version is below the signed Assessment upgrade floor or has invalid metadata"; return 4; }
  [[ "$mode" == legacy ]] || return 0
  revision="$(run_compose exec -T postgres psql -U "$(env_value POSTGRES_USER neosecra)" \
    -d "$(env_value POSTGRES_DB neosecra_assessment)" -At -v ON_ERROR_STOP=1 \
    -c 'SELECT version_num FROM alembic_version')" || return 12
  case "${revision//$'\r'/}" in
    070_encrypt_user_secrets|071_report_compaction_v2) ;;
    *) err "Legacy Assessment database schema is outside the verified direct upgrade path"; return 12 ;;
  esac
}

# A named volume created by an older image can still be root-owned.
# Keep existing schedule data and make only the scheduler volume writable.
prepare_assessment_beat_schedule() {
  local declared_services
  declared_services="$(run_compose config --services)" || return 1
  grep -Fxq beat <<< "${declared_services//$'\r'/}" || return 0
  run_compose run --rm --no-deps -T --user 0:0 --entrypoint sh beat -ec '
    test -d /app/.celery && test ! -L /app/.celery
    chown 1001:1001 /app/.celery
    chmod u+rwx /app/.celery
    find /app/.celery -maxdepth 1 -name "celerybeat-schedule*" -type f \
      -exec chown -h 1001:1001 {} + -exec chmod u+rw {} +
  '
}

# Measure the running source database and its actual host backup filesystem.
preflight_assessment_upgrade_backup() {
  local database_bytes
  mkdir -p -- "${BACKUP_ROOT}" || return 12
  database_bytes="$(run_compose exec -T postgres psql -U "$(env_value POSTGRES_USER neosecra)" \
    -d "$(env_value POSTGRES_DB neosecra_assessment)" -At -v ON_ERROR_STOP=1 \
    -c 'SELECT pg_database_size(current_database())')" || return 12
  python3 "${V1_ROOT}/backup/retention.py" preflight "${BACKUP_ROOT}" "$database_bytes"
}

retain_assessment_upgrade_backups() {
  if ! is_assessment_runtime || [[ -z "${BACKUP_TARGET:-}" ]]; then return 0; fi
  local -a flags=()
  case "$(env_value BACKUP_RETENTION_MODE report)" in
    report) ;;
    apply) flags=(--apply) ;;
    *) warn "Unknown BACKUP_RETENTION_MODE; leaving backup retention in report mode" ;;
  esac
  python3 "${ORIGINAL_V1_ROOT}/backup/retention.py" retain "${BACKUP_ROOT}" "$CURRENT" "$BACKUP_TARGET" "${flags[@]}"
}

# Switch every application service to the new release together.
#
# Assessment: the beat scheduler runs the same image as backend/worker and must
# not be left on the old release, and the optional DAST scanner services follow
# the new pinned images when the dast profile is enabled (docker compose only
# recreates them when their image or configuration really changed).  Other
# products keep exactly the historic command.
switch_application_services() {
  if ! is_assessment_runtime; then
    run_compose up -d --force-recreate backend worker frontend
    return $?
  fi
  local declared_services
  local -a services=(backend worker frontend)
  declared_services="$(run_compose config --services)" || return 1
  if grep -Fxq beat <<< "${declared_services//$'\r'/}"; then
    services=(backend worker beat frontend)
  fi
  run_compose up -d --force-recreate "${services[@]}" || return 1
  if dast_overlay_active; then
    run_compose up -d zap dast-egress || return 1
  fi
  return 0
}

# Carry an operator-managed frontend site, but use the new signed template
# if the previous site's bytes still match its packaged default. A legacy
# release has no baseline: preserve an existing differing local site.
preserve_assessment_frontend_site() {
  is_assessment_runtime || return 0
  local current="$1" staged="$2" relative=config/nginx/security-health.conf
  if [[ "$(basename "$current")" == v1 && -f "$current/../$relative" ]]; then
    current="$(cd "$current/.." && pwd -P)" || return 1
  fi
  local source="$current/$relative" target="$staged/$relative" baseline
  [[ -e "$source" || -L "$source" ]] || return 0
  [[ -f "$source" && ! -L "$source" && -f "$target" && ! -L "$target" ]] || return 1
  if [[ -e "$source.sha256" || -L "$source.sha256" ]]; then
    [[ -f "$source.sha256" && ! -L "$source.sha256" ]] || return 1
    baseline="$(<"$source.sha256")"
    [[ "$baseline" =~ ^[0-9a-f]{64}$ ]] || return 1
    local source_digest
    read -r source_digest _ < <(sha256sum -- "$source") || return 1
    if [[ "$baseline" == "$source_digest" ]]; then return 0; fi
  else
    # The unmodified, HTTP-only legacy default predates the baseline sidecar.
    # Its exact committed bytes may be replaced by the signed TLS-enabled site;
    # any different operator-managed configuration is still preserved.
    local legacy_digest
    read -r legacy_digest _ < <(sha256sum -- "$source") || return 1
    if [[ "$legacy_digest" == a400aaacbe6156a7e1dc5b7a447289e6bd4ea52f7e6236563fef9d9812858c4e ]]; then return 0; fi
  fi
  if cmp -s -- "$source" "$target"; then return 0; fi
  cp -p -- "$source" "$target" || return 1
  if [[ -d "$staged/v1" && ! -L "$staged/v1" ]]; then
    mkdir -p -- "$staged/v1/config/nginx" || return 1
    cp -p -- "$target" "$staged/v1/$relative" || return 1
    if [[ -f "$target.sha256" ]]; then cp -p -- "$target.sha256" "$staged/v1/$relative.sha256" || return 1; fi
  fi
}

# Validate the deployed auth route over TLS with an intentionally incomplete
# request. It exercises the real API validation without a credential attempt
# against an operator's account. Fresh installs still check the initial admin.
verify_admin_login_for_upgrade() {
  if ! is_assessment_runtime; then
    verify_initial_admin_login_via_frontend
    return $?
  fi
  local ca_cert="${NEOSECRA_FRONTEND_CA_CERT:-${V1_ROOT}/config/tls/server.crt}"
  if [[ "$ca_cert" != /* || "$ca_cert" == *:* || ! -s "$ca_cert" || ! -r "$ca_cert" ]]; then
    err "Frontend authentication probe requires a readable TLS trust certificate"
    return 1
  fi
  log "Verifying the authentication endpoint through the frontend API proxy..."
  if run_compose run --rm --no-deps -T --volume "$ca_cert:/tmp/neosecra-frontend-probe-ca.crt:ro" backend python - <<'PY' >/dev/null
import json
import ssl
import sys
import urllib.error
import urllib.request

request = urllib.request.Request(
    "https://frontend/api/v1/auth/login",
    data=b"{}",
    headers={"Content-Type": "application/json"},
    method="POST",
)
try:
    ctx = ssl.create_default_context(cafile="/tmp/neosecra-frontend-probe-ca.crt")
    with urllib.request.urlopen(request, timeout=10, context=ctx) as response:
        status = response.status
        body = b""
except urllib.error.HTTPError as exc:
    status = exc.code
    body = exc.read(8192) if status == 422 else b""
except Exception as exc:
    print(f"authentication endpoint request failed: {type(exc).__name__}", file=sys.stderr)
    sys.exit(1)

try:
    errors = json.loads(body)["detail"] if status == 422 else []
    fields = {tuple(error["loc"]) for error in errors if error.get("type") == "missing"}
except (TypeError, KeyError, AttributeError, ValueError):
    fields = set()
if not {("body", "email"), ("body", "password")} <= fields:
    print(f"authentication endpoint did not return the expected validation response (HTTP {status})", file=sys.stderr)
    sys.exit(1)
PY
  then
    ok "Authentication endpoint reachable through the frontend API proxy"
    return 0
  fi
  return 1
}
