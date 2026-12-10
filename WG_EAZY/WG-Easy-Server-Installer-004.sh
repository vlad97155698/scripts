#!/usr/bin/env bash
# WG-Easy-Server-Installer-004.sh
# Fresh Debian/Ubuntu VPS -> wg-easy v15.5.0 -> batch .conf export.
# Client names: NL_203.0.113.5-1, NL_203.0.113.5-2, ...
# Run as root. This script DOES NOT migrate, reset or remove existing WG peers.
set -Eeuo pipefail
umask 077

SCRIPT_VERSION='004'
WG_IMAGE='ghcr.io/wg-easy/wg-easy:15.5.0'
WG_UDP_PORT=51820
WG_UI_PORT=51821
BASE_DIR='/opt/wg-easy-installer'
COMPOSE_FILE="$BASE_DIR/docker-compose.yml"
DATA_DIR="$BASE_DIR/data"
META_FILE="$BASE_DIR/installer.meta"
OUT_BASE='/root/wg-configs'
API_URL="http://127.0.0.1:${WG_UI_PORT}"

PASSWORD="${WG_ADMIN_PASSWORD:-}"
PASSWORD_FILE=''
ADMIN_USER='admin'
COUNT=0
COUNTRY=''
HOST='auto'
EXPORT_EXISTING=0
CURL_AUTH_FILE=''
INIT_OVERRIDE=''
INIT_CONTAINER_ACTIVE=0
STARTED_THIS_RUN=0
RESUME_INTERRUPTED=0

log() { printf '\n[wg-easy-004] %s\n' "$*"; }
warn() { printf '\n[wg-easy-004][WARN] %s\n' "$*" >&2; }
die() { printf '\n[wg-easy-004][ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
WG-Easy-Server-Installer-004.sh — fresh VPS installer for wg-easy v15.5.0.

Usage:
  sudo bash WG-Easy-Server-Installer-004.sh --country NL --count 30
  sudo bash WG-Easy-Server-Installer-004.sh --country DE --count 10 --host 203.0.113.5
  sudo bash WG-Easy-Server-Installer-004.sh --country NL --export-existing
  sudo bash WG-Easy-Server-Installer-004.sh --country NL --no-clients
  sudo bash WG-Easy-Server-Installer-004.sh --country DE --count 25 --resume-install

Options:
  --country NL|DE|PL...  Two-letter country code (auto-detected if omitted)
  --host auto|IPv4      Public IPv4 endpoint; auto by default
  --count N             Number of NEW clients (default: 0)
  --no-clients          Equivalent to --count 0
  --resume-install      Resume ONLY an interrupted installation belonging to
                        this installer; never replace the existing container
  --export-existing     Re-download ONLY missing .conf for previously created
                        clients matching COUNTRY_IP-N; never overwrite files
  --admin-user NAME     Initial wg-easy admin username (default: admin)
  --password PASS       Admin password (discouraged: visible in shell history/ps)
  --password-file PATH  Read admin password from a root-only file
  --help                Display help

If no password flag/environment is provided, prompt silently at runtime.
Alternative: export WG_ADMIN_PASSWORD in the current shell (not recommended
for multi-user hosts). The script does NOT store an admin password on disk.

Security:
  - UI only on 127.0.0.1:51821 (access using an SSH port forward).
  - UDP 51820 exposed publicly for WireGuard clients.
  - No automatic upgrades or resets of existing wg-easy deployments.
  - Fresh installations only; existing v14/v15 deployments are not migrated.
  - No password, client .conf or data directories should be committed to Git.

Exports:
  /root/wg-configs/NL_203.0.113.5/NL_203.0.113.5-1.conf
  /root/wg-configs/NL_203.0.113.5_batch_YYYYmmdd-HHMMSS.zip
USAGE
}

cleanup() {
  local code=$?
  trap - EXIT
  if [[ "$INIT_CONTAINER_ACTIVE" == 1 && -f "$COMPOSE_FILE" ]]; then
    warn 'Cleaning transient INIT_* credentials from the bootstrap container.'
    # Recreate without INIT_*; leave persisted peer/database state untouched.
    docker compose -p wg-easy-installer -f "$COMPOSE_FILE" up -d --force-recreate \
      >/dev/null 2>&1 || warn 'Could not recreate bootstrap container. Check docker inspect wg-easy for INIT_PASSWORD exposure before continuing.'
  fi
  [[ -z "$INIT_OVERRIDE" ]] || rm -f -- "$INIT_OVERRIDE"
  [[ -z "$CURL_AUTH_FILE" ]] || rm -f -- "$CURL_AUTH_FILE"
  exit "$code"
}
trap cleanup EXIT

while (( $# > 0 )); do
  case "$1" in
    --password|--password-file|--country|--host|--count|--admin-user)
      [[ $# -ge 2 ]] || die "Missing value after $1"
      case "$1" in
        --password) PASSWORD="$2" ;;
        --password-file) PASSWORD_FILE="$2" ;;
        --country) COUNTRY="$2" ;;
        --host) HOST="$2" ;;
        --count) COUNT="$2" ;;
        --admin-user) ADMIN_USER="$2" ;;
      esac
      shift 2 ;;
    --no-clients) COUNT=0; shift ;;
    --export-existing) EXPORT_EXISTING=1; shift ;;
    --resume-install) RESUME_INTERRUPTED=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --refresh-endpoints) die 'Destructive --refresh-endpoints was REMOVED. Use manual reviewed migration.' ;;
    *) die "Unknown option: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || die 'Run as root (sudo bash ...).'
[[ "$COUNT" =~ ^[0-9]+$ ]] || die '--count must be a nonnegative integer.'
(( COUNT <= 200 )) || die '--count > 200 rejected: run separate batches after reviewing available WG addresses.'
[[ "$ADMIN_USER" =~ ^[A-Za-z0-9_.-]+$ ]] || die '--admin-user: only A-Z, a-z, 0-9, _, ., - are allowed.'
[[ -z "$PASSWORD_FILE" || -f "$PASSWORD_FILE" ]] || die '--password-file path does not exist.'
if [[ -n "$PASSWORD_FILE" ]]; then
  PASSWORD="$(cat -- "$PASSWORD_FILE")"
fi
if [[ -z "$PASSWORD" ]]; then
  [[ -t 0 ]] || die 'No password provided and there is no interactive terminal. Use --password-file.'
  read -r -s -p 'WG-Easy admin password (12+ characters): ' PASSWORD
  printf '\n'
fi
(( ${#PASSWORD} >= 12 )) || die 'Admin password must be at least 12 characters.'
[[ "$PASSWORD" != *$'\n'* && "$PASSWORD" != *$'\r'* ]] || die 'Password must not contain newline characters.'

# Prevent simultaneous runs on the same VPS.
mkdir -p /run/lock
exec 9>/run/lock/wg-easy-installer-004.lock
flock -n 9 || die 'Another installer operation is already running.'

require_ip() {
  python3 - "$1" <<'PY'
import ipaddress, sys
try:
    addr = ipaddress.IPv4Address(sys.argv[1]); assert addr.is_global
except (ValueError, AssertionError):
    sys.exit(1)
PY
}

install_tools() {
  command -v apt-get >/dev/null 2>&1 || die 'Supported: Debian/Ubuntu with apt-get.'
  local required=(curl ca-certificates jq zip python3 iproute2 iptables kmod util-linux)
  local missing=() item
  for item in "${required[@]}"; do
    case "$item" in
      ca-certificates) [[ -f /etc/ssl/certs/ca-certificates.crt ]] || missing+=("$item") ;;
      *) command -v "$item" >/dev/null 2>&1 || missing+=("$item") ;;
    esac
  done
  if (( ${#missing[@]} > 0 )); then
    log "Installing dependencies: ${missing[*]}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
  fi
}

install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    log 'Installing Docker Engine using the official get.docker.com installer.'
    local tmp
    tmp="$(mktemp /tmp/docker-setup.XXXXXX)"
    curl -fsSL https://get.docker.com -o "$tmp" || { rm -f "$tmp"; die 'Docker installer download failed.'; }
    sh "$tmp" || { rm -f "$tmp"; die 'Docker installation failed.'; }
    rm -f "$tmp"
  fi
  systemctl enable --now docker >/dev/null
  docker info >/dev/null 2>&1 || die 'Docker daemon is unavailable.'
  docker compose version >/dev/null 2>&1 || die 'Docker Compose v2 plugin missing. Install docker-compose-plugin before proceeding.'
}

public_ipv4() {
  local endpoint ip
  for endpoint in 'https://api.ipify.org' 'https://icanhazip.com' 'https://ifconfig.me/ip'; do
    ip="$(curl -4fsS --connect-timeout 4 --max-time 8 "$endpoint" 2>/dev/null | tr -d '[:space:]' || true)"
    if require_ip "$ip" 2>/dev/null; then printf '%s\n' "$ip"; return 0; fi
  done
  return 1
}

country_for_ip() {
  local cc
  cc="$(curl -4fsS --connect-timeout 4 --max-time 8 'https://ipapi.co/country/' 2>/dev/null | tr -d '[:space:]' || true)"
  [[ "$cc" =~ ^[A-Z]{2}$ ]] || return 1
  printf '%s\n' "$cc"
}

ensure_endpoint() {
  if [[ "$HOST" == auto ]]; then
    HOST="$(public_ipv4)" || die 'Cannot determine public IPv4. Specify --host X.X.X.X.'
  fi
  require_ip "$HOST" || die "Invalid/non-public IPv4 endpoint: $HOST"
  COUNTRY="${COUNTRY^^}"
  if [[ -z "$COUNTRY" ]]; then
    COUNTRY="$(country_for_ip)" || die 'Cannot auto-detect country. Supply --country NL.'
  fi
  [[ "$COUNTRY" =~ ^[A-Z]{2}$ ]] || die 'Country code must be two letters (NL, DE, PL...).'
  PREFIX="${COUNTRY}_${HOST}-"
  OUTDIR="${OUT_BASE}/${COUNTRY}_${HOST}"
}

# Password is only sent via a root-readable curl config file; never on the curl command line.
write_auth_file() {
  CURL_AUTH_FILE="$(mktemp /tmp/wg-easy-004-auth.XXXXXXXX)"
  local user_pass="$ADMIN_USER:$PASSWORD"
  user_pass="${user_pass//\\/\\\\}"
  user_pass="${user_pass//\"/\\\"}"
  printf 'user = "%s"\n' "$user_pass" > "$CURL_AUTH_FILE"
  chmod 600 "$CURL_AUTH_FILE"
}

api() {
  curl -fsS --connect-timeout 5 --max-time 30 --config "$CURL_AUTH_FILE" "$@"
}

list_clients() { api "${API_URL}/api/client"; }

check_auth() {
  local response="$1"
  jq -e 'type == "array"' <<< "$response" >/dev/null || die 'WG-Easy API did not return a clients array. Check the API/image version.'
}

wait_api() {
  # Inspect HTTP status separately; an incorrect password should not look like
  # a slow startup for 120 seconds. Avoid printing API response/credentials.
  local i code response_file bad_auth=0
  response_file="$(mktemp /tmp/wg-easy-004-response.XXXXXXXX)"
  for ((i=0; i<120; i++)); do
    code="$(curl -sS --connect-timeout 5 --max-time 10 --config "$CURL_AUTH_FILE" \
      -o "$response_file" -w '%{http_code}' "${API_URL}/api/client" 2>/dev/null || true)"
    if [[ "$code" == '200' ]]; then
      if jq -e 'type == "array"' < "$response_file" >/dev/null 2>&1; then
        rm -f -- "$response_file"
        return 0
      fi
      rm -f -- "$response_file"
      die 'API returned HTTP 200 but unexpected JSON; review WG-Easy API version.'
    elif [[ "$code" == '401' || "$code" == '403' ]]; then
      (( bad_auth+=1 ))
      if (( bad_auth >= 6 )); then
        rm -f -- "$response_file"
        die "API HTTP $code (authentication denied). Check username/password. If the admin password was reset, rerun with the NEW password and --resume-install for unfinished setups."
      fi
    else
      bad_auth=0
    fi
    sleep 1
  done
  rm -f -- "$response_file"
  warn 'WG-Easy API not ready. Last container log messages:'
  docker logs --tail 35 wg-easy >&2 || true
  die 'Timed out waiting for authenticated WG-Easy v15 API. Review container logs.'
}

write_compose_file() {
  mkdir -p "$BASE_DIR" "$DATA_DIR"
  chmod 700 "$BASE_DIR" "$DATA_DIR"
  cat > "$COMPOSE_FILE" <<'YAML'
# Generated by WG-Easy-Server-Installer-004.sh (wg-easy v15.5.0).
# UI is bound ONLY to localhost. Use ssh -L to manage remotely.
services:
  wg-easy:
    image: ghcr.io/wg-easy/wg-easy:15.5.0
    container_name: wg-easy
    restart: unless-stopped
    environment:
      INSECURE: 'true'   # HTTP is safe only because UI is bound to 127.0.0.1
      DISABLE_IPV6: 'true'
    volumes:
      - /opt/wg-easy-installer/data:/etc/wireguard
      - /lib/modules:/lib/modules:ro
    ports:
      - '51820:51820/udp'
      - '127.0.0.1:51821:51821/tcp'
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    sysctls:
      net.ipv4.ip_forward: '1'
      net.ipv4.conf.all.src_valid_mark: '1'
YAML
  chmod 600 "$COMPOSE_FILE"
}

compose() { docker compose -p wg-easy-installer -f "$COMPOSE_FILE" "$@"; }

fresh_install() {
  if docker container inspect wg-easy >/dev/null 2>&1; then
    die 'An existing container named wg-easy is present. Refusing to overwrite or migrate it.'
  fi
  if [[ -d /root/.wg-easy ]] && [[ -n "$(find /root/.wg-easy -mindepth 1 -print -quit 2>/dev/null)" ]]; then
    die 'Existing v14-style /root/.wg-easy data found. Migration requires a separate reviewed procedure.'
  fi
  if [[ -d "$DATA_DIR" ]] && [[ -n "$(find "$DATA_DIR" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
    die "Existing unmanaged data found at $DATA_DIR; refusing to reinitialize."
  fi
  [[ ! -e "$COMPOSE_FILE" ]] || die "Unmanaged compose file exists at $COMPOSE_FILE; refusing to overwrite."

  # Check kernel networking support before provisioning.
  if command -v modprobe >/dev/null; then modprobe wireguard 2>/dev/null || true; fi
  iptables -t nat -L -n >/dev/null 2>&1 || die 'Kernel NAT/iptables support is unavailable. Check VPS virtualization and modules.'

  write_compose_file
  INIT_OVERRIDE="$(mktemp "$BASE_DIR/bootstrap.XXXXXXXX.yml")"
  local j_user j_pass j_host
  j_user="$(jq -cn --arg v "$ADMIN_USER" '$v')"
  j_pass="$(jq -cn --arg v "$PASSWORD" '$v')"
  # JSON quoting does not protect '$' from Docker Compose interpolation.
  # Escape every dollar sign as '$$' in Compose YAML values (not the password).
  j_pass="${j_pass//\$/\$\$}"
  j_host="$(jq -cn --arg v "$HOST" '$v')"
  cat > "$INIT_OVERRIDE" <<YAML
services:
  wg-easy:
    environment:
      INIT_ENABLED: 'true'
      INIT_USERNAME: ${j_user}
      INIT_PASSWORD: ${j_pass}
      INIT_HOST: ${j_host}
      INIT_PORT: '51820'
YAML
  chmod 600 "$INIT_OVERRIDE"
  log "Downloading and starting $WG_IMAGE at $HOST ..."
  docker pull "$WG_IMAGE" >/dev/null
  INIT_CONTAINER_ACTIVE=1
  docker compose -p wg-easy-installer -f "$COMPOSE_FILE" -f "$INIT_OVERRIDE" up -d
  wait_api
  log 'Bootstrap complete. Recreating container without INIT_PASSWORD in environment.'
  compose up -d --force-recreate
  INIT_CONTAINER_ACTIVE=0
  rm -f -- "$INIT_OVERRIDE"; INIT_OVERRIDE=''
  wait_api
  printf 'version=%s\nhost=%s\ncountry=%s\nimage=%s\n' \
    "$SCRIPT_VERSION" "$HOST" "$COUNTRY" "$WG_IMAGE" > "$META_FILE"
  chmod 600 "$META_FILE"
  STARTED_THIS_RUN=1
  log 'WG-Easy installed successfully. Existing data will be preserved on subsequent runs.'
}


resume_interrupted_installation() {
  # Intended only for installations started by this same script that stopped
  # before installer.meta was written (e.g. original broken password bootstrap).
  # Explicit opt-in; NEVER recreate containers or reset persisted WG data.
  [[ -f "$COMPOSE_FILE" ]] || die "Missing $COMPOSE_FILE. Cannot resume safely."
  [[ -f "$DATA_DIR/wg-easy.db" ]] || die 'Missing wg-easy.db. Refusing to adopt unknown installation.'
  docker container inspect wg-easy >/dev/null 2>&1 || die 'Expected wg-easy container is missing; manual assessment required.'
  local project image_name mounted_data
  project="$(docker inspect wg-easy --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || true)"
  image_name="$(docker inspect wg-easy --format '{{.Config.Image}}' 2>/dev/null || true)"
  mounted_data="$(docker inspect wg-easy --format '{{range .Mounts}}{{if eq .Destination "/etc/wireguard"}}{{.Source}}{{end}}{{end}}' 2>/dev/null || true)"
  [[ "$project" == 'wg-easy-installer' ]] || die 'Container not owned by this installer; refusing to adopt.'
  [[ "$image_name" == "$WG_IMAGE" ]] || die "Wrong container image $image_name; refusing to adopt."
  [[ "$mounted_data" == "$DATA_DIR" ]] || die 'Wrong container data mount; refusing to adopt.'
  [[ "$(docker inspect wg-easy --format '{{.State.Running}}' 2>/dev/null || true)" == 'true' ]] || \
    die 'Container is stopped; inspect why before resuming. No restart was attempted.'
  log 'Recognized an interrupted 004 installation; verifying current admin credentials without restarting container.'
  wait_api
  # Admin authenticated and the original container/data mount are intact.
  # Do not edit Docker Compose, database or peers. Save ownership metadata only.
  printf 'version=%s\nhost=%s\ncountry=%s\nimage=%s\n' \
    "$SCRIPT_VERSION" "$HOST" "$COUNTRY" "$WG_IMAGE" > "$META_FILE"
  chmod 600 "$META_FILE"
  log 'Interrupted installation adopted successfully. No existing peers modified.'
}

load_existing_installation() {
  [[ -f "$COMPOSE_FILE" ]] || die 'Installer metadata exists but compose file is missing.'
  [[ -d "$DATA_DIR" ]] || die 'Installer metadata exists but data directory is missing.'
  local old_host old_country old_version
  old_host="$(sed -n 's/^host=//p' "$META_FILE" | head -n1)"
  old_country="$(sed -n 's/^country=//p' "$META_FILE" | head -n1)"
  old_version="$(sed -n 's/^version=//p' "$META_FILE" | head -n1)"
  [[ "$old_version" == "$SCRIPT_VERSION" ]] || die 'Metadata version mismatch; manual review required.'
  [[ "$old_host" == "$HOST" && "$old_country" == "$COUNTRY" ]] || \
    die "Endpoint/country changed ($old_country $old_host -> $COUNTRY $HOST). No automatic migration for existing peers."
  if docker container inspect wg-easy >/dev/null 2>&1; then
    local project
    project="$(docker inspect wg-easy --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || true)"
    [[ "$project" == 'wg-easy-installer' ]] || die 'Existing wg-easy container is not owned by this installer.'
  else
    log 'Installer-owned container missing: starting from persisted compose/data.'
    compose up -d
  fi
  if [[ "$(docker inspect wg-easy --format '{{.State.Running}}' 2>/dev/null || true)" != 'true' ]]; then
    log 'Container is not running: starting using existing Docker configuration.'
    compose up -d
  fi
  wait_api
  log 'Existing installation verified; no peers or configs have been removed.'
}

get_next_number() {
  local clients_json="$1" largest
  largest="$(jq -r --arg p "$PREFIX" \
    '.[] | (.name // empty) | select(startswith($p)) | ltrimstr($p) | select(test("^[0-9]+$"))' \
    <<< "$clients_json" | sort -n | tail -n1)"
  printf '%s\n' "$(( ${largest:-0} + 1 ))"
}

fetch_and_save_config() {
  local id="$1" name="$2" outfile tmp
  [[ "$name" =~ ^[A-Z]{2}_[0-9.]+-[0-9]+$ ]] || die "Unexpected client name from API: $name"
  outfile="${OUTDIR}/${name}.conf"
  if [[ -e "$outfile" ]]; then
    log "Already present, preserving: $outfile"
    return 1
  fi
  tmp="$(mktemp "${OUTDIR}/.download.XXXXXXXX")"
  if ! api "${API_URL}/api/client/${id}/configuration" -o "$tmp"; then
    rm -f "$tmp"
    die "Config download failed for '$name' (id=$id). The peer was NOT deleted; use --export-existing to recover."
  fi
  if ! (grep -Eq '^\[Interface\]' "$tmp" && \
        grep -Eq '^PrivateKey[[:space:]]*=' "$tmp" && \
        grep -Eq '^\[Peer\]' "$tmp" && \
        grep -Eq '^PublicKey[[:space:]]*=' "$tmp" && \
        grep -Eq '^Endpoint[[:space:]]*=' "$tmp"); then
    rm -f "$tmp"
    die "Invalid WireGuard file for '$name'. Peer remains in WG-Easy; use --export-existing after investigation."
  fi
  chmod 600 "$tmp"
  mv -- "$tmp" "$outfile"
  printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$name" "$id" >> "${OUTDIR}/manifest.tsv"
  log "Saved: $outfile"
  return 0
}

export_existing_missing() {
  local json row id name downloaded=0
  json="$(list_clients)"; check_auth "$json"
  while IFS= read -r row; do
    id="$(jq -r '.id' <<< "$row")"
    name="$(jq -r '.name' <<< "$row")"
    [[ "$name" == "$PREFIX"* ]] || continue
    [[ "$name" =~ ^[A-Z]{2}_[0-9.]+-[0-9]+$ ]] || continue
    if [[ ! -e "${OUTDIR}/${name}.conf" ]]; then
      fetch_and_save_config "$id" "$name" && downloaded=$((downloaded+1))
    fi
  done < <(jq -c '.[]' <<< "$json")
  log "Recovered missing configs: $downloaded"
}

create_clients() {
  local initial next i name payload created id clients_after
  initial="$(list_clients)"; check_auth "$initial"
  next="$(get_next_number "$initial")"
  log "Creating $COUNT clients starting at number $next (prefix $PREFIX)"
  for ((i=0; i<COUNT; i++)); do
    name="${PREFIX}$((next + i))"
    payload="$(jq -cn --arg name "$name" '{name:$name, expiresAt:null}')"
    log "Creating peer: $name"
    if ! created="$(api -X POST -H 'Content-Type: application/json' --data "$payload" "${API_URL}/api/client")"; then
      die "API refused to create '$name'. Existing clients remain untouched."
    fi
    id="$(jq -r 'if type=="object" then (.id // .client.id // empty) else empty end' <<< "$created" 2>/dev/null || true)"
    if [[ -z "$id" ]]; then
      clients_after="$(list_clients)"; check_auth "$clients_after"
      id="$(jq -r --arg n "$name" '.[] | select(.name==$n) | .id' <<< "$clients_after" | head -n1)"
    fi
    [[ -n "$id" && "$id" != null ]] || die "Created '$name' but cannot find its id. Do not re-create blindly; inspect WG-Easy and use --export-existing."
    fetch_and_save_config "$id" "$name" || die 'New config filename unexpectedly already exists; refusing to overwrite.'
  done
}

create_batch_zip() {
  # ZIP is a snapshot of ALL local .conf for this VPS; archive name is unique per run.
  local stamp zipfile
  stamp="$(date -u +%Y%m%d-%H%M%S)-$$"
  zipfile="${OUT_BASE}/${COUNTRY}_${HOST}_batch_${stamp}.zip"
  (cd "$OUTDIR" && zip -q "$zipfile" ./*.conf)
  chmod 600 "$zipfile"
  log "ZIP snapshot: $zipfile"
}

main() {
  install_tools
  ensure_endpoint
  log "Target: ${COUNTRY}, ${HOST}; new peers: ${COUNT}; export-existing: ${EXPORT_EXISTING}"
  install_docker
  write_auth_file
  if [[ -f "$META_FILE" ]]; then
    (( RESUME_INTERRUPTED == 0 )) || die '--resume-install is unnecessary: installation metadata already exists.'
    load_existing_installation
  elif (( RESUME_INTERRUPTED == 1 )); then
    resume_interrupted_installation
  else
    if [[ -f "$COMPOSE_FILE" ]] || docker container inspect wg-easy >/dev/null 2>&1; then
      die 'Existing/incomplete WG-Easy installation detected. If originally created by 004, verify it and use --resume-install. No containers/data were changed.'
    fi
    fresh_install
  fi
  if command -v ufw >/dev/null 2>&1 && ufw status | grep -q '^Status: active'; then
    if ! ufw status | grep -Eq '(^| )51820/udp[[:space:]]+ALLOW'; then
      warn 'UFW active: allowing WireGuard UDP/51820; review any cloud/provider firewall separately.'
      ufw allow 51820/udp >/dev/null
    fi
  fi
  if (( COUNT > 0 || EXPORT_EXISTING == 1 )); then
    mkdir -p "$OUTDIR"
    chmod 700 "$OUT_BASE" "$OUTDIR"
    if (( EXPORT_EXISTING == 1 )); then export_existing_missing; fi
    if (( COUNT > 0 )); then create_clients; fi
    if compgen -G "$OUTDIR/*.conf" >/dev/null; then create_batch_zip; fi
  fi
  log 'Done. Server config remains in /opt/wg-easy-installer/data.'
  printf '\nServer: %s (%s)\nImage: %s\nWireGuard: UDP/%d\nWeb UI: http://127.0.0.1:%d (LOCAL ONLY)\n' \
    "$HOST" "$COUNTRY" "$WG_IMAGE" "$WG_UDP_PORT" "$WG_UI_PORT"
  printf 'From your PC: ssh -L %d:127.0.0.1:%d root@%s\n' "$WG_UI_PORT" "$WG_UI_PORT" "$HOST"
  printf 'Exports: %s/%s_%s/\n' "$OUT_BASE" "$COUNTRY" "$HOST"
  printf 'Remember: back up /opt/wg-easy-installer/data and distribute .conf privately.\n'
}

main
