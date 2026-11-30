#!/usr/bin/env bash
# Builds the image, starts it with different env vars and checks the imported
# realm through the admin REST API.
# Usage: tests/smoke-test.sh [image]   (no arg = build from ./Dockerfile)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${1:-saashup-keycloak:test}"
PORT="${PORT:-18080}"
NAME="kc-smoke-$$"
ADMIN_PASSWORD="smoke-admin-pw"
FAILED=0

[[ $# -eq 0 ]] && docker build -t "$IMAGE" "$ROOT"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; FAILED=1; }

check() { # description, actual, expected
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected '$3', got '$2')"; fi
}
check_nonempty() { # description, actual
  if [[ -n "$2" && "$2" != "null" ]]; then pass "$1"; else fail "$1 (empty)"; fi
}

wait_ready() {
  for _ in $(seq 1 90); do
    curl -fs "http://localhost:$PORT/auth/realms/master" >/dev/null 2>&1 && return 0
    sleep 2
  done
  docker logs "$NAME" | tail -50
  echo "Keycloak did not start" >&2; exit 1
}

start() { # docker run args...
  cleanup
  docker run -d --name "$NAME" -p "$PORT:8080" \
    -e KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PASSWORD" "$@" "$IMAGE" start-dev >/dev/null
  wait_ready
}

# Like start(), but with "start" instead of "start-dev": "start-dev" forces
# an in-memory DB, wiping anything created after boot on every restart. Case
# 3 needs data (a realm created via the admin API) to survive a restart.
start_persistent() { # docker run args...
  cleanup
  docker run -d --name "$NAME" -p "$PORT:8080" \
    -e KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PASSWORD" "$@" "$IMAGE" start >/dev/null
  wait_ready
}

api() { curl -fs -H "Authorization: Bearer $TOKEN" "http://localhost:$PORT/auth/admin/realms/$1"; }
api_post() { curl -fs -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d "$2" "http://localhost:$PORT/auth/admin/realms${1:+/$1}"; }

# Polls docker logs for a pattern (THEME_REALMS theming runs in the
# background, so it can lag a bit after Keycloak itself is ready).
wait_for_log() { # pattern, timeout seconds
  for _ in $(seq 1 "${2:-30}"); do
    docker logs "$NAME" 2>&1 | grep -qF "$1" && return 0
    sleep 1
  done
  return 1
}

login() {
  TOKEN="$(curl -fs -d client_id=admin-cli -d username=admin -d "password=$ADMIN_PASSWORD" \
    -d grant_type=password "http://localhost:$PORT/auth/realms/master/protocol/openid-connect/token" | jq -r .access_token)"
}

client() { api "$REALM/clients?clientId=$1" | jq -c '.[0]'; }

# Fetches the brand CSS the login page actually links to (sets CSS_PATH and CSS).
fetch_brand_css() {
  local redirect page
  redirect="$(jq -rn '"https://example.com/dashboard/login/generic_oauth"|@uri')"
  page="$(curl -fs "http://localhost:$PORT/auth/realms/$REALM/protocol/openid-connect/auth?client_id=grafana&response_type=code&scope=openid&redirect_uri=$redirect")"
  CSS_PATH="$(grep -oE '/auth/resources/[^"]*/css/brand-[0-9a-f]{12}\.css' <<<"$page" | head -1)"
  CSS="$(curl -fs "http://localhost:$PORT$CSS_PATH")"
}
css_var() { grep -oE -e "--$1: [^;]*" <<<"$CSS" | head -1 | sed "s/^--$1: //"; }

REALM=paashup

echo "== Case 1: defaults (BASE_DOMAIN only)"
start -e BASE_DOMAIN=example.com -e KEYCLOAK_SEED_PASSWORD=seed-pw
login
check "realm exists" "$(api "$REALM" | jq -r .realm)" "$REALM"
check "admin group exists" "$(api "$REALM/groups?search=SaasHup-Admins" | jq -r '.[0].name')" "SaasHup-Admins"
SEED_USER_ID="$(api "$REALM/users?username=saashup&exact=true" | jq -r '.[0].id')"
check "seed user exists" "$(api "$REALM/users?username=saashup&exact=true" | jq -r '.[0].username')" "saashup"
check "seed user groups" "$(api "$REALM/users/$SEED_USER_ID/groups" | jq -r '[.[].name]|sort|join(",")')" "PaaSBox-Writers,SaasHup-Admins"

G="$(client grafana)"; S="$(client saashup)"
check "grafana redirectUris" "$(jq -r '.redirectUris|join(",")' <<<"$G")" "https://example.com/dashboard/login/generic_oauth"
check "grafana webOrigins" "$(jq -r '.webOrigins|join(",")' <<<"$G")" "https://example.com"
check "grafana post logout uris" "$(jq -r '.attributes["post.logout.redirect.uris"]' <<<"$G")" "https://example.com/dashboard##https://example.com/dashboard/*"
check "saashup redirectUris" "$(jq -r '.redirectUris|join(",")' <<<"$S")" "https://example.com/oidc/callback"
check "saashup webOrigins" "$(jq -r '.webOrigins|join(",")' <<<"$S")" "https://example.com"
check "saashup post logout uris" "$(jq -r '.attributes["post.logout.redirect.uris"]' <<<"$S")" "https://example.com/*"
check_nonempty "grafana secret generated" "$(api "$REALM/clients/$(jq -r .id <<<"$G")/client-secret" | jq -r .value)"
P="$(client paasbox)"
check "paasbox redirectUris" "$(jq -r '.redirectUris|join(",")' <<<"$P")" "https://example.com/datacenter/*"
check "paasbox webOrigins" "$(jq -r '.webOrigins|join(",")' <<<"$P")" "https://example.com"
check "paasbox post logout uris" "$(jq -r '.attributes["post.logout.redirect.uris"]' <<<"$P")" "https://example.com/datacenter/*"
check_nonempty "paasbox secret generated" "$(api "$REALM/clients/$(jq -r .id <<<"$P")/client-secret" | jq -r .value)"
check "paasbox-write realm role exists" "$(api "$REALM/roles/paasbox-write" | jq -r .name)" "paasbox-write"
check "default realm roles kept" "$(api "$REALM/roles/default-roles-$REALM" | jq -r .name)" "default-roles-$REALM"
PW="$(api "$REALM/groups?search=PaaSBox-Writers&exact=true" | jq -r '.[0].id')"
check "paasbox writers group maps paasbox-write" "$(api "$REALM/groups/$PW/role-mappings/realm" | jq -r '[.[].name]|join(",")')" "paasbox-write"
check_nonempty "saashup secret generated" "$(api "$REALM/clients/$(jq -r .id <<<"$S")/client-secret" | jq -r .value)"
check "auto-link flow exists" "$(api "$REALM/authentication/flows" | jq -r '[.[]|select(.alias=="first broker login auto-link")]|length')" "1"
check "no identity providers" "$(api "$REALM/identity-provider/instances" | jq length)" "0"

fetch_brand_css
check_nonempty "login page links hashed brand css" "$CSS_PATH"
DEFAULT_CSS_PATH="$CSS_PATH"
check "primary color default" "$(css_var pf-v5-global--primary-color--100)" "#0d6efd"
check "card top color follows primary" "$(css_var keycloak-card-top-color)" "#0d6efd"
check "secondary color default (primary darkened)" "$(css_var pf-v5-global--primary-color--200)" "color-mix(in srgb, #0d6efd 75%, black)"
check "link color is secondary" "$(css_var pf-v5-global--link--Color)" "color-mix(in srgb, #0d6efd 75%, black)"
check "link hover color is secondary" "$(css_var pf-v5-global--link--Color--hover)" "color-mix(in srgb, #0d6efd 75%, black)"

echo "== Case 2: overrides + identity providers"
start -e BASE_DOMAIN=example.com -e KEYCLOAK_REALM=other \
  -e GRAFANA_OIDC_CLIENT_SECRET=fixed-grafana-secret \
  -e GRAFANA_POST_LOGOUT_REDIRECT_URIS=https://logout.example.org/bye \
  -e SAASHUP_POST_LOGOUT_REDIRECT_URIS=https://a.example.org/*##https://b.example.org/* \
  -e GOOGLE_CLIENT_ID=gid -e GOOGLE_CLIENT_SECRET=gsecret \
  -e GITHUB_CLIENT_ID=hid -e GITHUB_CLIENT_SECRET=hsecret \
  -e THEME_PRIMARY_COLOR='#8F9E29' -e THEME_SECONDARY_COLOR='#5a6419'
login
REALM=other
check "custom realm exists" "$(api "$REALM" | jq -r .realm)" "other"
check "no seed user without KEYCLOAK_SEED_PASSWORD" "$(api "$REALM/users?username=saashup&exact=true" | jq -r 'length')" "0"
G="$(client grafana)"; S="$(client saashup)"
check "grafana post logout override" "$(jq -r '.attributes["post.logout.redirect.uris"]' <<<"$G")" "https://logout.example.org/bye"
check "saashup post logout override" "$(jq -r '.attributes["post.logout.redirect.uris"]' <<<"$S")" "https://a.example.org/*##https://b.example.org/*"
check "grafana fixed secret" "$(api "$REALM/clients/$(jq -r .id <<<"$G")/client-secret" | jq -r .value)" "fixed-grafana-secret"
check "idp aliases" "$(api "$REALM/identity-provider/instances" | jq -r '[.[].alias]|sort|join(",")')" "github,google"
check "idps use auto-link flow" "$(api "$REALM/identity-provider/instances" | jq -r '[.[].firstBrokerLoginFlowAlias]|unique|join(",")')" "first broker login auto-link"

fetch_brand_css
check_nonempty "login page links hashed brand css" "$CSS_PATH"
if [[ "${CSS_PATH##*/}" != "${DEFAULT_CSS_PATH##*/}" ]]; then pass "brand css file name changes with colors"; else fail "brand css file name changes with colors (still ${CSS_PATH##*/})"; fi
check "primary color override" "$(css_var pf-v5-global--primary-color--100)" "#8F9E29"
check "card top color follows primary" "$(css_var keycloak-card-top-color)" "#8F9E29"
check "secondary color override (button hover)" "$(css_var pf-v5-global--primary-color--200)" "#5a6419"
check "link color is secondary" "$(css_var pf-v5-global--link--Color)" "#5a6419"
check "link hover color is secondary" "$(css_var pf-v5-global--link--Color--hover)" "#5a6419"

echo "== Case 3: THEME_REALMS applies the theme to other, pre-existing realms"
start_persistent -e BASE_DOMAIN=example.com -e THEME_REALMS='extra, master'
login
wait_for_log "THEME_REALMS: skipping 'master'" 60
check "master realm is skipped" "$?" "0"
wait_for_log "Failed to apply paashup theme to realm 'extra'" 60
check "extra realm not themed before it exists" "$?" "0"
check "master theme untouched" "$(api master | jq -r '.loginTheme // "null"')" "null"

check "create realm extra" "$(api_post "" '{"realm":"extra","enabled":true}')" "201"
docker restart "$NAME" >/dev/null
wait_ready
login
wait_for_log "Applied paashup theme to realm 'extra'" 60
check "extra realm themed after restart" "$?" "0"
check "extra loginTheme" "$(api extra | jq -r .loginTheme)" "paashup"
check "extra adminTheme" "$(api extra | jq -r .adminTheme)" "paashup"
check "master theme still untouched" "$(api master | jq -r '.loginTheme // "null"')" "null"

echo
if [[ $FAILED -eq 0 ]]; then echo "All checks passed"; else echo "Some checks failed"; exit 1; fi
