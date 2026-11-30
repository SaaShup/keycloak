#!/usr/bin/env bash
set -euo pipefail

TEMPLATE="/opt/keycloak/paashup/realm-template.json"
IMPORT_DIR="/opt/keycloak/data/import"

: "${BASE_DOMAIN:=}"
: "${KEYCLOAK_REALM:=paashup}"
: "${KEYCLOAK_ADMIN_GROUP:=SaasHup-Admins}"
: "${KEYCLOAK_SEED_USERNAME:=saashup}"
: "${KEYCLOAK_SEED_PASSWORD:=}"
: "${KEYCLOAK_SEED_EMAIL:=contact@saashup.com}"
: "${GRAFANA_OIDC_CLIENT_ID:=grafana}"
: "${GRAFANA_OIDC_CLIENT_SECRET:=}"
: "${GRAFANA_OIDC_REDIRECT_URI:=https://${BASE_DOMAIN}/dashboard/login/generic_oauth}"
: "${SAASHUP_OIDC_CLIENT_ID:=saashup}"
: "${SAASHUP_OIDC_CLIENT_SECRET:=}"
: "${SAASHUP_OIDC_REDIRECT_PATH:=/oidc/callback}"
: "${SAASHUP_OIDC_REDIRECT_URI:=https://${BASE_DOMAIN}${SAASHUP_OIDC_REDIRECT_PATH}}"
: "${PAASBOX_OIDC_CLIENT_ID:=paasbox}"
: "${PAASBOX_OIDC_CLIENT_SECRET:=}"
: "${PAASBOX_OIDC_REDIRECT_URI:=https://${BASE_DOMAIN}/datacenter/*}"
: "${PAASBOX_POST_LOGOUT_REDIRECT_URIS:=https://${BASE_DOMAIN}/datacenter/*}"
: "${GRAFANA_POST_LOGOUT_REDIRECT_URIS:=https://${BASE_DOMAIN}/dashboard##https://${BASE_DOMAIN}/dashboard/*}"
: "${SAASHUP_POST_LOGOUT_REDIRECT_URIS:=https://${BASE_DOMAIN}/*}"
: "${WEB_ORIGIN:=https://${BASE_DOMAIN}}"

: "${KEYCLOAK_APP_NAME:=SaaShup}"
: "${KEYCLOAK_LOGO_URL:=../img/saashup-logo.svg}"
: "${THEME_PRIMARY_COLOR:=#0d6efd}"
: "${THEME_SECONDARY_COLOR:=color-mix(in srgb, ${THEME_PRIMARY_COLOR} 75%, black)}"
: "${THEME_BACKGROUND_URL:=../img/keycloak-bg-darken.svg}"
: "${THEME_LOGO_WIDTH:=220px}"
: "${THEME_LOGO_HEIGHT:=80px}"
: "${THEME_REALMS:=}"

generate_secret() {
  head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32
}

if [[ -z "$GRAFANA_OIDC_CLIENT_SECRET" ]]; then
  GRAFANA_OIDC_CLIENT_SECRET="$(generate_secret)"
fi

if [[ -z "$SAASHUP_OIDC_CLIENT_SECRET" ]]; then
  SAASHUP_OIDC_CLIENT_SECRET="$(generate_secret)"
fi

if [[ -z "$PAASBOX_OIDC_CLIENT_SECRET" ]]; then
  PAASBOX_OIDC_CLIENT_SECRET="$(generate_secret)"
fi

mime_type_for() {
  case "$1" in
    *.svg) printf 'image/svg+xml' ;;
    *.png) printf 'image/png' ;;
    *.jpg|*.jpeg) printf 'image/jpeg' ;;
    *.gif) printf 'image/gif' ;;
    *.webp) printf 'image/webp' ;;
    *) printf 'application/octet-stream' ;;
  esac
}

resolve_image_ref() {
  local ref="$1"
  case "$ref" in
    ""|http://*|https://*|data:*) printf '%s' "$ref" ;;
    *)
      if [[ -f "$ref" ]]; then
        printf 'data:%s;base64,%s' "$(mime_type_for "$ref")" "$(base64 -w0 "$ref")"
      else
        printf '%s' "$ref"
      fi
      ;;
  esac
}

KEYCLOAK_LOGO_URL="$(resolve_image_ref "$KEYCLOAK_LOGO_URL")"
THEME_BACKGROUND_URL="$(resolve_image_ref "$THEME_BACKGROUND_URL")"

DISPLAY_NAME_HTML="${KEYCLOAK_APP_NAME}"

if [[ -n "$KEYCLOAK_LOGO_URL" ]]; then
  LOGO_CSS_RULE="#kc-header-wrapper.pf-v5-c-brand { background: url('${KEYCLOAK_LOGO_URL}') no-repeat center / contain; width: ${THEME_LOGO_WIDTH}; height: ${THEME_LOGO_HEIGHT}; margin: 0 auto; font-size: 0; color: transparent; }"
else
  LOGO_CSS_RULE=""
fi

sed_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//|/\\|}"
  s="${s//&/\\&}"
  printf '%s' "$s"
}

identity_provider_json() {
  local alias="$1" provider_id="$2" client_id="$3" client_secret="$4"
  printf '{"alias":"%s","providerId":"%s","enabled":true,"trustEmail":true,"firstBrokerLoginFlowAlias":"first broker login auto-link","config":{"clientId":"%s","clientSecret":"%s","useJwksUrl":"true"}}' \
    "$alias" "$provider_id" "$client_id" "$client_secret"
}

providers=()
if [[ -n "${GOOGLE_CLIENT_ID:-}" && -n "${GOOGLE_CLIENT_SECRET:-}" ]]; then
  providers+=("$(identity_provider_json google google "$GOOGLE_CLIENT_ID" "$GOOGLE_CLIENT_SECRET")")
fi
if [[ -n "${GITHUB_CLIENT_ID:-}" && -n "${GITHUB_CLIENT_SECRET:-}" ]]; then
  providers+=("$(identity_provider_json github github "$GITHUB_CLIENT_ID" "$GITHUB_CLIENT_SECRET")")
fi

IDENTITY_PROVIDERS_JSON="[]"
if [[ ${#providers[@]} -gt 0 ]]; then
  IDENTITY_PROVIDERS_JSON="[$(IFS=,; echo "${providers[*]}")]"
fi

# No default password here, same reasoning as KC_BOOTSTRAP_ADMIN_PASSWORD:
# no image should ship with a hardcoded, well-known user/password. Without
# it, the seed user is simply not created.
SEED_USERS_JSON="[]"
if [[ -n "$KEYCLOAK_SEED_PASSWORD" ]]; then
  SEED_USERS_JSON=$(printf '[{"username":"%s","email":"%s","emailVerified":true,"enabled":true,"firstName":"%s","lastName":"SaaShup","credentials":[{"type":"password","value":"%s","temporary":false}],"groups":["/%s","/PaaSBox-Writers"]}]' \
    "$KEYCLOAK_SEED_USERNAME" "$KEYCLOAK_SEED_EMAIL" "$KEYCLOAK_SEED_USERNAME" "$KEYCLOAK_SEED_PASSWORD" "$KEYCLOAK_ADMIN_GROUP")
else
  echo "KEYCLOAK_SEED_PASSWORD is empty: skipping creation of the seed user '${KEYCLOAK_SEED_USERNAME}'" >&2
fi

mkdir -p "$IMPORT_DIR"
REALM_FILE="${IMPORT_DIR}/${KEYCLOAK_REALM}-realm.json"

sed \
  -e "s|\${KEYCLOAK_REALM}|$(sed_escape "$KEYCLOAK_REALM")|g" \
  -e "s|\${KEYCLOAK_ADMIN_GROUP}|$(sed_escape "$KEYCLOAK_ADMIN_GROUP")|g" \
  -e "s|\${SEED_USERS_JSON}|$(sed_escape "$SEED_USERS_JSON")|g" \
  -e "s|\${GRAFANA_OIDC_CLIENT_ID}|$(sed_escape "$GRAFANA_OIDC_CLIENT_ID")|g" \
  -e "s|\${GRAFANA_OIDC_CLIENT_SECRET}|$(sed_escape "$GRAFANA_OIDC_CLIENT_SECRET")|g" \
  -e "s|\${GRAFANA_OIDC_REDIRECT_URI}|$(sed_escape "$GRAFANA_OIDC_REDIRECT_URI")|g" \
  -e "s|\${SAASHUP_OIDC_CLIENT_ID}|$(sed_escape "$SAASHUP_OIDC_CLIENT_ID")|g" \
  -e "s|\${SAASHUP_OIDC_CLIENT_SECRET}|$(sed_escape "$SAASHUP_OIDC_CLIENT_SECRET")|g" \
  -e "s|\${SAASHUP_OIDC_REDIRECT_URI}|$(sed_escape "$SAASHUP_OIDC_REDIRECT_URI")|g" \
  -e "s|\${GRAFANA_POST_LOGOUT_REDIRECT_URIS}|$(sed_escape "$GRAFANA_POST_LOGOUT_REDIRECT_URIS")|g" \
  -e "s|\${SAASHUP_POST_LOGOUT_REDIRECT_URIS}|$(sed_escape "$SAASHUP_POST_LOGOUT_REDIRECT_URIS")|g" \
  -e "s|\${PAASBOX_OIDC_CLIENT_ID}|$(sed_escape "$PAASBOX_OIDC_CLIENT_ID")|g" \
  -e "s|\${PAASBOX_OIDC_CLIENT_SECRET}|$(sed_escape "$PAASBOX_OIDC_CLIENT_SECRET")|g" \
  -e "s|\${PAASBOX_OIDC_REDIRECT_URI}|$(sed_escape "$PAASBOX_OIDC_REDIRECT_URI")|g" \
  -e "s|\${PAASBOX_POST_LOGOUT_REDIRECT_URIS}|$(sed_escape "$PAASBOX_POST_LOGOUT_REDIRECT_URIS")|g" \
  -e "s|\${WEB_ORIGIN}|$(sed_escape "$WEB_ORIGIN")|g" \
  -e "s|\${IDENTITY_PROVIDERS_JSON}|$(sed_escape "$IDENTITY_PROVIDERS_JSON")|g" \
  -e "s|\${KEYCLOAK_APP_NAME}|$(sed_escape "$KEYCLOAK_APP_NAME")|g" \
  -e "s|\${DISPLAY_NAME_HTML}|$(sed_escape "$DISPLAY_NAME_HTML")|g" \
  "$TEMPLATE" > "$REALM_FILE"

BRAND_CSS="/opt/keycloak/paashup/brand.css"
sed \
  -e "s|\${THEME_PRIMARY_COLOR}|$(sed_escape "$THEME_PRIMARY_COLOR")|g" \
  -e "s|\${THEME_SECONDARY_COLOR}|$(sed_escape "$THEME_SECONDARY_COLOR")|g" \
  -e "s|\${THEME_BACKGROUND_URL}|$(sed_escape "$THEME_BACKGROUND_URL")|g" \
  -e "s|\${LOGO_CSS_RULE}|$(sed_escape "$LOGO_CSS_RULE")|g" \
  /opt/keycloak/paashup/brand-template.css > "$BRAND_CSS"

# Content hash in the file name: theme resource URLs (/resources/<kc version>/...)
# never change across restarts, so Keycloak's on-disk gzip cache and any CDN in
# front (Cloudflare) would keep serving a stale brand.css otherwise.
BRAND_CSS_FILE="brand-$(sha256sum "$BRAND_CSS" | head -c 12).css"

for theme in login admin; do
  css_dir="/opt/keycloak/themes/paashup/${theme}/resources/css"
  mkdir -p "$css_dir"
  rm -f "$css_dir"/brand*.css
  cp "$BRAND_CSS" "${css_dir}/${BRAND_CSS_FILE}"
  sed \
    -e "s|\${BRAND_CSS_FILE}|$(sed_escape "$BRAND_CSS_FILE")|g" \
    -e "s|\${KEYCLOAK_APP_NAME}|$(sed_escape "$KEYCLOAK_APP_NAME")|g" \
    -e "s|\${WEB_ORIGIN}|$(sed_escape "$WEB_ORIGIN")|g" \
    "/opt/keycloak/paashup/${theme}-theme-template.properties" > "/opt/keycloak/themes/paashup/${theme}/theme.properties"
done

# ${KEYCLOAK_REALM} is themed by realm-template.json at import time. Any
# *other* realm listed in THEME_REALMS already exists on the server (it's
# not created by this script), so it has to be themed via the admin REST
# API once Keycloak is up, using kcadm.sh (no curl/jq in this image).
EXTRA_THEME_REALMS=()
if [[ -n "$THEME_REALMS" ]]; then
  IFS=', ' read -ra _requested_theme_realms <<< "$THEME_REALMS"
  for realm in "${_requested_theme_realms[@]}"; do
    [[ -z "$realm" ]] && continue
    if [[ "$realm" == "master" ]]; then
      echo "THEME_REALMS: skipping 'master', it is never themed" >&2
      continue
    fi
    if [[ "$realm" == "$KEYCLOAK_REALM" ]]; then
      continue
    fi
    EXTRA_THEME_REALMS+=("$realm")
  done
fi

# Keycloak explicitly warns, and docs.keycloak.org/server/containers
# recommends, that it must be PID 1 (via `exec`) for graceful shutdown to
# work. So THEME_REALMS is applied from a detached background job started
# *before* the exec below, instead of wrapping/backgrounding kc.sh itself.
if [[ ${#EXTRA_THEME_REALMS[@]} -gt 0 ]]; then
  if [[ -z "${KC_BOOTSTRAP_ADMIN_PASSWORD:-}" ]]; then
    echo "THEME_REALMS is set but KC_BOOTSTRAP_ADMIN_PASSWORD is empty: cannot reach the admin API, skipping theming of ${EXTRA_THEME_REALMS[*]}" >&2
  else
    : "${KC_HTTP_PORT:=8080}"
    KC_SERVER_URL="http://127.0.0.1:${KC_HTTP_PORT}${KC_HTTP_RELATIVE_PATH:-}"
    (
      kcadm_creds=(--no-config --server "$KC_SERVER_URL" --realm master \
        --user "${KC_BOOTSTRAP_ADMIN_USERNAME:-admin}" --password "$KC_BOOTSTRAP_ADMIN_PASSWORD")

      ready=0
      for _ in $(seq 1 60); do
        if /opt/keycloak/bin/kcadm.sh get "realms/master" "${kcadm_creds[@]}" >/dev/null 2>&1; then
          ready=1
          break
        fi
        sleep 2
      done

      if [[ "$ready" -ne 1 ]]; then
        echo "Gave up waiting for Keycloak to apply THEME_REALMS to ${EXTRA_THEME_REALMS[*]}" >&2
      else
        for realm in "${EXTRA_THEME_REALMS[@]}"; do
          if /opt/keycloak/bin/kcadm.sh update "realms/${realm}" -s loginTheme=paashup -s adminTheme=paashup "${kcadm_creds[@]}" >/dev/null 2>&1; then
            echo "Applied paashup theme to realm '${realm}'"
          else
            echo "Failed to apply paashup theme to realm '${realm}' (does it exist?)" >&2
          fi
        done
      fi
    ) &
    disown
  fi
fi

exec /opt/keycloak/bin/kc.sh "$@" --import-realm
