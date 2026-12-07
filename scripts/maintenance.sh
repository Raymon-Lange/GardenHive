#!/bin/bash
# maintenance.sh — Monthly upkeep for GardenHive
#
# Updates deps (patch/minor only), rebuilds the dev stack with fresh base
# images, runs the test suites, audits security, and checks production health.
# Never commits or pushes — changed package files are left for you to review.
#
# Usage:
#   ./scripts/maintenance.sh                # full run
#   ./scripts/maintenance.sh --check        # report only, change nothing
#   ./scripts/maintenance.sh --skip-e2e     # skip Playwright
#   ./scripts/maintenance.sh --skip-health  # skip production checks (offline)
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

DOMAIN="www.garden-hive.com"
APEX_DOMAIN="garden-hive.com"
CERT_WARN_DAYS=14
DOMAIN_WARN_DAYS=30
PKG_DIRS=("backend" "frontend" ".")
COMPOSE=(docker compose -f docker-compose.yml -f docker-compose.dev.yml)

CHECK_ONLY=false
SKIP_E2E=false
SKIP_HEALTH=false

for arg in "$@"; do
  case "$arg" in
    --check)       CHECK_ONLY=true ;;
    --skip-e2e)    SKIP_E2E=true ;;
    --skip-health) SKIP_HEALTH=true ;;
    -h|--help)     sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $arg"; exit 2 ;;
  esac
done

PASSED=()
FAILED=()
WARNINGS=()

section() {
  echo ""
  echo "🌿 GardenHive — $1"
  echo "──────────────────────────────────────"
}
ok()   { echo "  ✓ $1"; PASSED+=("$1"); }
fail() { echo "  ✗ $1"; FAILED+=("$1"); }
warn() { echo "  ⚠ $1"; WARNINGS+=("$1"); }
pkg_label() { [ "$1" = "." ] && echo "root" || echo "$1"; }

# ── 1. Preflight ───────────────────────────────────────────────────────────────
section "Preflight"
echo "  Branch: $(git rev-parse --abbrev-ref HEAD)"
$CHECK_ONLY && echo "  Mode:   check only (no changes)"
if ! git diff --quiet -- '*package.json' '*package-lock.json'; then
  warn "package files already have uncommitted changes — updates will mix with them"
fi

# ── 2. Dependencies ────────────────────────────────────────────────────────────
section "Dependencies (patch/minor)"
for dir in "${PKG_DIRS[@]}"; do
  label="$(pkg_label "$dir")"
  echo ""
  echo "  [$label] npm outdated"
  (cd "$ROOT/$dir" && npm outdated) || true
  if ! $CHECK_ONLY; then
    echo "  [$label] npm update"
    if (cd "$ROOT/$dir" && npm update); then
      ok "deps updated: $label"
    else
      fail "npm update: $label"
    fi
  fi
done
if ! $CHECK_ONLY; then
  echo ""
  echo "  [root] npx playwright install chromium (browser must match the Playwright version)"
  if npx playwright install chromium; then
    ok "Playwright browser installed"
  else
    fail "npx playwright install chromium"
  fi
fi
echo ""
echo "  Major versions are NOT applied — do those one at a time on their own branch."

# ── 3. Base images ─────────────────────────────────────────────────────────────
if ! $CHECK_ONLY; then
  section "Rebuild dev stack with fresh base images"
  if "${COMPOSE[@]}" build --pull && "${COMPOSE[@]}" up -d; then
    ok "dev stack rebuilt (--pull)"
  else
    fail "docker build/up"
  fi
fi

# ── 4. Tests ───────────────────────────────────────────────────────────────────
if ! $CHECK_ONLY; then
  section "Tests"
  TEST_ARGS=()
  $SKIP_E2E && TEST_ARGS=(--backend --frontend)
  if "$ROOT/scripts/test.sh" "${TEST_ARGS[@]}"; then
    ok "tests"
  else
    fail "tests (see output above)"
  fi
fi

# ── 5. Security ────────────────────────────────────────────────────────────────
section "Security"
for dir in "${PKG_DIRS[@]}"; do
  label="$(pkg_label "$dir")"
  echo ""
  echo "  [$label] npm audit --audit-level=high"
  if (cd "$ROOT/$dir" && npm audit --audit-level=high); then
    ok "npm audit: $label"
  else
    fail "npm audit: $label has HIGH/CRITICAL issues — fix now"
  fi
done

echo ""
if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
  REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"
  if [ -n "$REPO" ] && ALERTS="$(gh api "repos/$REPO/dependabot/alerts?state=open&per_page=100" 2>/dev/null)"; then
    COUNT="$(echo "$ALERTS" | jq 'length')"
    if [ "$COUNT" -eq 0 ]; then
      ok "GitHub Dependabot: no open alerts"
    else
      echo "$ALERTS" | jq -r 'group_by(.security_advisory.severity)[] | "    \(.[0].security_advisory.severity): \(length)"'
      warn "GitHub Dependabot: $COUNT open alert(s) — https://github.com/$REPO/security"
    fi
  else
    echo "  – Dependabot alerts skipped (not enabled or no access)"
  fi
else
  echo "  – Dependabot alerts skipped (gh not logged in)"
fi

# ── 6. Production health ───────────────────────────────────────────────────────
if ! $SKIP_HEALTH; then
  section "Production health ($DOMAIN)"

  for path in "/" "/api/health"; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://$DOMAIN$path" || true)"
    if [ "$code" = "200" ]; then
      ok "HTTP $path → 200"
    else
      fail "HTTP $path → ${code:-no response}"
    fi
  done

  CERT_END="$(echo | openssl s_client -servername "$DOMAIN" -connect "$DOMAIN:443" 2>/dev/null \
    | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2 || true)"
  if [ -n "$CERT_END" ]; then
    days=$(( ($(date -d "$CERT_END" +%s) - $(date +%s)) / 86400 ))
    if [ "$days" -lt "$CERT_WARN_DAYS" ]; then
      warn "TLS cert expires in $days days ($CERT_END) — check auto-renewal"
    else
      ok "TLS cert valid for $days more days"
    fi
  else
    fail "TLS cert could not be read"
  fi

  DOMAIN_END="$(curl -s --max-time 15 "https://rdap.verisign.com/com/v1/domain/$APEX_DOMAIN" \
    | jq -r '.events[]? | select(.eventAction=="expiration") | .eventDate' 2>/dev/null || true)"
  if [ -n "$DOMAIN_END" ]; then
    days=$(( ($(date -d "$DOMAIN_END" +%s) - $(date +%s)) / 86400 ))
    if [ "$days" -lt "$DOMAIN_WARN_DAYS" ]; then
      warn "Domain $APEX_DOMAIN expires in $days days — renew it"
    else
      ok "Domain registered for $days more days"
    fi
  else
    warn "Domain expiry could not be read (RDAP)"
  fi
fi

# ── 7. Manual reminders ────────────────────────────────────────────────────────
section "Manual checks (can't be automated from here)"
echo "  [ ] MongoDB backups ran this month — and try a test restore now and then"
echo "  [ ] Skim Logtail for new errors"
echo "  [ ] Skim Umami for unusual traffic"
echo "  [ ] Review the GitHub Security tab"
echo "  [ ] Review the bug backlog"

# ── 8. Summary ─────────────────────────────────────────────────────────────────
section "Summary"
if ! $CHECK_ONLY; then
  CHANGES="$(git diff --stat -- '*package.json' '*package-lock.json')"
  if [ -n "$CHANGES" ]; then
    echo "$CHANGES"
  else
    echo "  No package changes."
  fi
  echo ""
fi

echo "  ✓ ${#PASSED[@]} passed   ⚠ ${#WARNINGS[@]} warnings   ✗ ${#FAILED[@]} failed"
for w in "${WARNINGS[@]}"; do echo "  ⚠ $w"; done
for f in "${FAILED[@]}"; do echo "  ✗ $f"; done

if ! $CHECK_ONLY; then
  echo ""
  echo "  Next: test the app by hand, then commit on a branch, e.g."
  echo "    git checkout -b chore/monthly-deps-$(date +%Y-%m)"
fi

[ ${#FAILED[@]} -eq 0 ] || exit 1
