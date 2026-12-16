#!/usr/bin/env bash
# neosecra verify — post-install health verification
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
V1_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${V1_ROOT}/lib/common.sh"
source "${V1_ROOT}/lib/manifest.sh"
source "${V1_ROOT}/lib/state.sh"
source "${V1_ROOT}/lib/docker.sh"

TIMEOUT=60; FAILS=0; TARGET=""; EXPECTED_REVISION=""
usage() { cat <<EOF
neosecra verify — stack health verification
Usage: neosecra verify [--timeout 60] [--target X.Y.Z] [--expected-revision <rev>] [--help]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)    usage; exit 0 ;;
    --timeout)    shift; TIMEOUT="$1" ;;
    --target)     shift; TARGET="$1" ;;
    --expected-revision) shift; EXPECTED_REVISION="$1" ;;
    *) usage; die "unexpected argument: $1" 2 ;;
  esac
  shift
done

VERSION="$(read_version)"
log "NeoSecra Assessment verify — version ${VERSION}"

chk_pass() { ok "$1"; }
chk_fail() { err "$1"; FAILS=$((FAILS+1)); }

require_compose_v2
stack_is_running || die "Stack not running — start with: neosecra install" 1

# --- PostgreSQL ---
PGUSER="$(env_value POSTGRES_USER neosecra)"
PGDB="$(env_value POSTGRES_DB neosecra_assessment)"
run_compose exec -T postgres pg_isready -U "$PGUSER" -d "$PGDB" >/dev/null 2>&1 && \
  chk_pass "PostgreSQL healthy" || chk_fail "PostgreSQL not healthy"

# --- Redis ---
run_compose exec -T redis redis-cli ping 2>/dev/null | grep -q PONG && \
  chk_pass "Redis healthy" || chk_fail "Redis not healthy"

PRODUCT_CODE="$(env_value PRODUCT_CODE assessment)"
if [[ ! "$PRODUCT_CODE" =~ ^(assessment|pish|soc|hotspot|license|distribution)$ ]]; then
  die "SECURITY VIOLATION: Invalid PRODUCT_CODE '${PRODUCT_CODE}'" 1
fi

# --- Backend ---
BACKEND_PORT="$(env_value BACKEND_PORT 23800)"
BASE="http://127.0.0.1:${BACKEND_PORT}"
HEALTHY=0
health_file="$(mktemp)"
for _ in $(seq 1 "$TIMEOUT"); do
  code=$(curl -s -o "$health_file" -w '%{http_code}' "${BASE}/api/v1/health" 2>/dev/null || true)
  if [[ "$code" == "200" ]]; then
    if [[ "$PRODUCT_CODE" == "pish" ]]; then
      # Phish health check logic
      database=$(grep -oE '"database"[[:space:]]*:[[:space:]]*"[^"]*"' "$health_file" 2>/dev/null | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
      if [[ "$database" == "connected" ]]; then
        chk_pass "Backend healthy, product=Phish, release=${VERSION}"
        HEALTHY=1
        break
      fi
    else
      # Assessment health check logic
      edition=$(grep -oE '"edition"[[:space:]]*:[[:space:]]*"[^"]*"' "$health_file" 2>/dev/null | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
      app_version=$(grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$health_file" 2>/dev/null | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
      database=$(grep -oE '"database"[[:space:]]*:[[:space:]]*"[^"]*"' "$health_file" 2>/dev/null | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
      if [[ "$edition" == "security_health" ]] && [[ "$database" == "connected" ]] && grep -Eq '"product"[[:space:]]*:[[:space:]]*"NeoSecra"' "$health_file"; then
        chk_pass "Backend healthy, product=NeoSecra Assessment, edition=${edition}, release=${VERSION}, app_health_version=${app_version:-unknown}"
        HEALTHY=1
        break
      fi
    fi
  fi
  sleep 1
done
rm -f "$health_file"
[[ $HEALTHY -eq 1 ]] || chk_fail "Backend not healthy within ${TIMEOUT}s"

# --- Worker ---
run_compose ps --status running worker 2>/dev/null | grep -q worker && \
  chk_pass "Worker running" || chk_fail "Worker not running"
if [[ "$PRODUCT_CODE" == "assessment" ]]; then
  services="$(run_compose config --services)" || die "Could not enumerate Assessment services" 1
  if grep -Fxq beat <<< "${services//$'\r'/}"; then
    wait_service_healthy beat "$TIMEOUT"
  fi
fi

# --- Frontend ---
FRONTEND_PORT="$(env_value FRONTEND_PORT 23300)"
FRONTEND_TLS_PORT="$(env_value FRONTEND_TLS_PORT 9443)"
FRONTEND_OK=0
f_code="000"
for _ in $(seq 1 "$TIMEOUT"); do
  f_code=$(curl --cacert "${NEOSECRA_FRONTEND_CA_CERT:-${V1_ROOT}/config/tls/server.crt}" --silent --show-error --max-time 3 -o /dev/null -w '%{http_code}' "https://127.0.0.1:${FRONTEND_TLS_PORT}" 2>/dev/null || true)
  if [[ "$f_code" =~ ^(200|304|301|302)$ ]]; then
    chk_pass "Frontend responds (HTTPS ${f_code})"
    FRONTEND_OK=1
    break
  fi
  sleep 1
done
[[ "$FRONTEND_OK" -eq 1 ]] || chk_fail "Frontend HTTPS ${f_code:-?}"

# --- HTTP → HTTPS redirect ---
REDIR_OK=0
r_code=$(curl -s --max-time 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${FRONTEND_PORT}/" 2>/dev/null || true)
if [[ "$r_code" == "301" ]]; then
  chk_pass "HTTP port redirects to HTTPS (301)"
  REDIR_OK=1
fi
[[ "$REDIR_OK" -eq 1 ]] || chk_fail "HTTP port did not redirect (got ${r_code:-?})"

# --- Frontend API proxy ---
FRONTEND_API_OK=0
fp_code="000"
for _ in $(seq 1 "$TIMEOUT"); do
  fp_code=$(curl --cacert "${NEOSECRA_FRONTEND_CA_CERT:-${V1_ROOT}/config/tls/server.crt}" --silent --show-error --max-time 3 -o /dev/null -w '%{http_code}' "https://127.0.0.1:${FRONTEND_TLS_PORT}/api/v1/health" 2>/dev/null || true)
  if [[ "$fp_code" == "200" ]]; then
    chk_pass "Frontend API proxy responds (HTTPS 200)"
    FRONTEND_API_OK=1
    break
  fi
  sleep 1
done
[[ "$FRONTEND_API_OK" -eq 1 ]] || chk_fail "Frontend API proxy HTTPS ${fp_code:-?}"

# --- API endpoints ---
if [[ $HEALTHY -eq 1 ]]; then
  if [[ "$PRODUCT_CODE" == "pish" ]]; then
    ep_list="/api/v1/health /api/v1/auth/login /api/v1/campaigns /api/v1/recipients /api/v1/reports"
  else
    ep_list="/api/v1/health /api/v1/auth/login /api/v1/auth/me /api/v1/customers /api/v1/fortigate /api/v1/active-directory /api/v1/veeam /api/v1/m365 /api/v1/scans /api/v1/findings /api/v1/reports"
  fi

  for ep in $ep_list; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "${BASE}${ep}" 2>/dev/null || true)
    # Reachability probe (no auth token): 2xx/3xx/401/403/404 all prove the API
    # is alive and routing — module roots legitimately answer 404, protected
    # endpoints 401, /scans 307. Only 000 (unreachable) and 5xx are failures.
    # Strict credential verification lives in verify_initial_admin_login_via_frontend.
    if [[ "$code" == "000" ]]; then
      chk_fail "  ${ep} unreachable"
    elif [[ "$code" =~ ^5[0-9][0-9]$ ]]; then
      chk_fail "  ${ep} returned ${code} (server error)"
    else
      chk_pass "  ${ep} (${code})"
    fi
  done
fi

# --- Negative SOC gates ---
if [[ $HEALTHY -eq 1 ]]; then
  for path in "/api/v1/soc" "/api/v1/soc/health" "/api/v1/soc/alerts" "/api/v1/assets"; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "${BASE}${path}" 2>/dev/null || true)
    [[ "$code" == "404" ]] && chk_pass "V2/SOC route absent: ${path}" || chk_fail "V2/SOC route exposed: ${path} returned ${code:-?}"
  done
fi

# --- Migration revision (U2: read from TARGET manifest, not current) ---
expected_rev=""
if [[ -n "$EXPECTED_REVISION" ]]; then
  expected_rev="$EXPECTED_REVISION"
elif [[ -n "$TARGET" ]]; then
  target_manifest="$(release_dir "$TARGET")/release-manifest.yaml"
  [[ -f "$target_manifest" ]] && expected_rev="$(manifest_field database_revision "$target_manifest" 2>/dev/null || true)"
fi
# Fallback: try container alembic heads directly
if [[ -z "$expected_rev" ]]; then
  expected_rev="$(manifest_field database_revision 2>/dev/null || true)"
fi
if [[ -z "$expected_rev" ]]; then
  expected_rev=$(run_compose exec -T backend alembic heads 2>/dev/null | head -1 | cut -d' ' -f1 || true)
fi

cur_rev=$(run_compose exec -T backend alembic current 2>/dev/null || true)
if [[ -n "$expected_rev" && "$cur_rev" == *"$expected_rev"* ]]; then
  chk_pass "Migration revision at expected head: ${expected_rev}"
else
  chk_fail "Migration revision is not at expected head: ${expected_rev:-unknown}"
fi

# --- Log fatal checks without printing logs ---
if run_compose logs --tail=200 backend worker 2>/dev/null | grep -Eiq 'fatal migration|traceback|database migration failed'; then
  chk_fail "Application logs contain a fatal migration/runtime error"
else
  chk_pass "Application logs contain no fatal migration/runtime error"
fi

# --- Product identity ---
check_product_identity

# --- Version ---
act_ver=$(read_installed_version 2>/dev/null || echo "?")
chk_pass "Active version: ${act_ver}"

echo ""
if [[ $FAILS -eq 0 ]]; then
  ok "Verify PASSED"
  exit 0
else
  err "Verify FAILED — ${FAILS} failure(s)"
  exit 1
fi
