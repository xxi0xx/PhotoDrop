#!/bin/sh
# PhotoDrop deployment audit.
#
# Run it on the server, from the folder that holds your Compose files and .env:
#
#   sh audit-deployment.sh            # or: sh audit-deployment.sh /path/to/deployment
#
# It only reads: it never changes files, containers or settings. It prints
# variable NAMES and verdicts, never values, so the report is safe to share.
# Secret values stay in shell variables or inside the container. The exceptions
# are non-secret facts: image references, versions, file names, modes and owners.
#
# Options:
#   --service NAME   Compose service name (default: photodrop)
#   --offline        skip checks that leave this server (public URL, GitHub,
#                    identity provider, Immich)
#   -h, --help       show this help
#
# Exit status: 0 no failures, 1 at least one failure, 2 the audit couldn't run.

set -u
set +x
umask 077
export LC_ALL=C

SERVICE=photodrop
OFFLINE=0
DIR=.
while [ $# -gt 0 ]; do
	case $1 in
	--service) [ $# -ge 2 ] || { echo "--service needs a name" >&2; exit 2; }; SERVICE=$2; shift ;;
	--offline) OFFLINE=1 ;;
	-h|--help) sed -n '2,20s/^# \{0,1\}//p' "$0"; exit 0 ;;
	-*) echo "unknown option: $1" >&2; exit 2 ;;
	*) DIR=$1 ;;
	esac
	shift
done
cd "$DIR" 2>/dev/null || { echo "cannot open $DIR" >&2; exit 2; }

PASSES=0 WARNS=0 FAILS=0
pass() { PASSES=$((PASSES + 1)); printf '  [PASS] %s\n' "$*"; }
warn() { WARNS=$((WARNS + 1)); printf '  [WARN] %s\n' "$*"; }
fail() { FAILS=$((FAILS + 1)); printf '  [FAIL] %s\n' "$*"; }
info() { printf '  [INFO] %s\n' "$*"; }
section() { printf '\n== %s ==\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
contains() { case ",$1," in *",$2,"*) return 0 ;; esac; return 1; }
# A file mode allows group or other access when its last two digits aren't 0.
mode_open() { case $1 in *00) return 1 ;; esac; return 0; }

printf 'PhotoDrop deployment audit\n'
printf 'Read-only. Prints names and verdicts, never secret values.\n'

# ---------------------------------------------------------------------------
section "Tools"
have docker || { fail "docker is not installed or not on PATH"; exit 2; }
docker info >/dev/null 2>&1 || { fail "can't reach the Docker daemon (try sudo, or a user in the docker group)"; exit 2; }
COMPOSE_VERSION=$(docker compose version --short 2>/dev/null) || { fail "Docker Compose v2 (docker compose) is missing"; exit 2; }
pass "Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), Compose $COMPOSE_VERSION"
FETCH=
if have curl; then FETCH=curl; elif have wget; then FETCH=wget; fi
[ -n "$FETCH" ] || info "neither curl nor wget is installed; public URL and release checks are skipped"

# ---------------------------------------------------------------------------
section ".env"
# Prints the last value .env assigns to a key. Used only for non-secret keys.
envfile_get() {
	[ -f .env ] || return 0
	awk -v want="$1" '
		{ sub(/\r$/, "") }
		/^[[:space:]]*(#|$)/ { next }
		{ line = $0; sub(/^[[:space:]]*export[[:space:]]+/, "", line)
		  eq = index(line, "="); if (!eq) next
		  key = substr(line, 1, eq - 1); gsub(/[[:space:]]/, "", key)
		  if (key == want) { v = substr(line, eq + 1); sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+#.*$/, "", v)
		    if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2); val = v; found = 1 } }
		END { if (found) print val }' .env
}
ENV_KEYS=
if [ ! -f .env ]; then
	info "no .env in this folder; settings come from the Compose files or the shell"
else
	set -- $(stat -c '%a %u' .env 2>/dev/null)
	if [ $# -eq 2 ]; then
		if mode_open "$1"; then warn ".env is readable by group or other (mode $1); run: chmod 600 .env"
		else pass ".env mode $1"; fi
	fi
	grep -q "$(printf '\r')" .env && warn ".env has Windows (CRLF) line endings; convert it with: sed -i 's/\\r\$//' .env"
	ENV_KEYS=$(awk '
		{ sub(/\r$/, "") }
		/^[[:space:]]*(#|$)/ { next }
		{ line = $0; sub(/^[[:space:]]*export[[:space:]]+/, "", line)
		  eq = index(line, "="); if (!eq) next
		  key = substr(line, 1, eq - 1); gsub(/[[:space:]]/, "", key); print key }' .env)
	BAD_LINES=$(awk '
		{ sub(/\r$/, "") }
		/^[[:space:]]*(#|$)/ { next }
		{ line = $0; sub(/^[[:space:]]*export[[:space:]]+/, "", line) }
		line !~ /^[A-Za-z_][A-Za-z0-9_]*=/ { printf "%s%d", sep, NR; sep = "," }' .env)
	[ -z "$BAD_LINES" ] || warn ".env lines that aren't KEY=VALUE (no spaces around =): $BAD_LINES"
	DUPES=$(printf '%s\n' "$ENV_KEYS" | sort | uniq -d | tr '\n' ' ' | sed 's/ *$//')
	if [ -n "$DUPES" ]; then warn ".env sets these more than once; the LAST one wins: $DUPES"
	else pass "no duplicate keys in .env"; fi
	COMMENTED=$(awk '/^[[:space:]]*#[[:space:]]*(export[[:space:]]+)?PHOTODROP_[A-Z0-9_]*=/ {
		l = $0; sub(/^[[:space:]]*#[[:space:]]*(export[[:space:]]+)?/, "", l); print substr(l, 1, index(l, "=") - 1) }' .env | sort -u)
	ONLY_COMMENTED=
	for key in $COMMENTED; do
		printf '%s\n' "$ENV_KEYS" | grep -qx "$key" || ONLY_COMMENTED="$ONLY_COMMENTED $key"
	done
	[ -z "$ONLY_COMMENTED" ] || info "commented out in .env, so not set:$ONLY_COMMENTED"
fi

# ---------------------------------------------------------------------------
section "Compose files"
# Compose reads COMPOSE_FILE from the shell first, then from .env.
CF=${COMPOSE_FILE:-}
CF_SOURCE="shell"
[ -n "$CF" ] || { CF=$(envfile_get COMPOSE_FILE); CF_SOURCE=".env"; }
SEP=${COMPOSE_PATH_SEPARATOR:-:}
LOADED=
if [ -n "$CF" ]; then
	OLDIFS=$IFS; IFS=$SEP
	for f in $CF; do LOADED="$LOADED
$f"; done
	IFS=$OLDIFS
	info "COMPOSE_FILE (from $CF_SOURCE) loads: $(printf '%s' "$CF" | tr "$SEP" ' ')"
else
	for f in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
		if [ -f "$f" ]; then
			LOADED=$f
			base=${f%.*}; ext=${f##*.}
			[ -f "$base.override.$ext" ] && LOADED="$LOADED
$base.override.$ext"
			break
		fi
	done
	info "default files load: $(printf '%s' "$LOADED" | tr '\n' ' ')"
fi
LOADED=$(printf '%s\n' "$LOADED" | sed '/^$/d')
for f in $LOADED; do [ -f "$f" ] || fail "listed Compose file is missing: $f"; done

if ! docker compose config --quiet >/dev/null 2>&1; then
	fail "docker compose config fails; run 'docker compose config --quiet' privately to see why"
	exit 1
fi
pass "Compose files parse"
docker compose config --services 2>/dev/null | grep -qx "$SERVICE" || { fail "no service named '$SERVICE' (use --service NAME)"; exit 1; }

# Which loaded files set image: for the service, and which ones only sit in the folder.
SETTERS=
for f in $LOADED; do
	[ -f "$f" ] && grep -Eq '^[[:space:]]+image:.*photodrop' "$f" && SETTERS="$SETTERS $f"
done
SETTERS=${SETTERS# }
case $SETTERS in
"") ;;
*" "*) warn "several loaded files set image: ($SETTERS); the last one wins: ${SETTERS##* }" ;;
*) pass "only $SETTERS sets the image" ;;
esac
WINNER=${SETTERS##* }
if [ -n "$WINNER" ] && ! grep -Eq '^[[:space:]]+image:.*\$\{?PHOTODROP_IMAGE' "$WINNER" && [ -n "$(envfile_get PHOTODROP_IMAGE)" ]; then
	warn "$WINNER hard-codes the image, so PHOTODROP_IMAGE in .env is ignored; remove that image: line"
fi
for f in compose*.y*ml docker-compose*.y*ml; do
	[ -f "$f" ] || continue
	printf '%s\n' "$LOADED" | grep -qx "$f" && continue
	if grep -Eq '^[[:space:]]+image:.*photodrop' "$f"; then
		warn "$f isn't loaded but sets its own image; if it's ever added to COMPOSE_FILE it overrides your version (rename or remove its image: line)"
	fi
done

CONFIG_YAML=$(docker compose config 2>/dev/null)
CONFIG_IMAGE=$(docker compose config --images "$SERVICE" 2>/dev/null | head -n1)
case $CONFIG_IMAGE in
"") fail "the service has no image" ;;
photodrop:local) fail "image is photodrop:local (PHOTODROP_IMAGE is unset); set PHOTODROP_IMAGE=ghcr.io/xxi0xx/photodrop:<version>" ;;
*@sha256:*) pass "image pinned by digest: $CONFIG_IMAGE" ;;
*:[0-9]*.[0-9]*.[0-9]*) pass "image: $CONFIG_IMAGE" ;;
*) warn "image uses a moving tag: $CONFIG_IMAGE; pin an exact version such as :1.3.0" ;;
esac
CONFIG_VERSION=
case $CONFIG_IMAGE in *@*) ;; *:*) CONFIG_VERSION=${CONFIG_IMAGE##*:} ;; esac
if printf '%s\n' "$CONFIG_YAML" | awk -v s="$SERVICE" '
	/^services:/ { in_s = 1; next } in_s && /^[^ ]/ { in_s = 0 }
	in_s && $0 == "  " s ":" { in_svc = 1; next } in_svc && /^  [^ ]/ { in_svc = 0 }
	in_svc && /^    build:/ { found = 1 } END { exit !found }'; then
	info "the service also has build:, so always upgrade with 'docker compose up --no-build'"
fi

# ---------------------------------------------------------------------------
section "Container"
CID=$(docker compose ps -q "$SERVICE" 2>/dev/null | head -n1)
RUNNING=0
if [ -z "$CID" ]; then
	fail "no '$SERVICE' container; start it with: docker compose up --no-build --wait -d"
else
	set -- $(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.RestartCount}} {{if .HostConfig.RestartPolicy.Name}}{{.HostConfig.RestartPolicy.Name}}{{else}}no{{end}}' "$CID")
	STATUS=$1 HEALTH=$2 RESTARTS=$3 POLICY=$4
	if [ "$STATUS" = running ]; then RUNNING=1; pass "running"; else fail "container is $STATUS"; fi
	case $HEALTH in
	healthy) pass "health check: healthy" ;;
	none) warn "no health check reported" ;;
	*) fail "health check: $HEALTH" ;;
	esac
	[ "$RESTARTS" = 0 ] || warn "restarted $RESTARTS times since it was created"
	[ "$POLICY" = no ] && warn "restart policy is 'no'; add restart: unless-stopped so it survives reboots"

	WANT_HASH=$(docker compose config --hash "$SERVICE" 2>/dev/null | awk '{print $2}')
	HAVE_HASH=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$CID")
	if [ -n "$WANT_HASH" ] && [ "$WANT_HASH" = "$HAVE_HASH" ]; then
		pass "container matches the current Compose files and .env"
	else
		fail "container is out of date with the Compose files or .env; recreate it: docker compose up --no-build --force-recreate --wait -d"
	fi
	USED=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$CID" | tr ',' '\n' | sed 's#.*/##' | tr '\n' ' ' | sed 's/ *$//')
	info "container was created from: $USED"

	RUN_IMAGE=$(docker inspect --format '{{.Config.Image}}' "$CID")
	if [ "$RUN_IMAGE" = "$CONFIG_IMAGE" ]; then
		RUN_ID=$(docker inspect --format '{{.Image}}' "$CID")
		TAG_ID=$(docker image inspect --format '{{.Id}}' "$CONFIG_IMAGE" 2>/dev/null)
		if [ -n "$TAG_ID" ] && [ "$RUN_ID" != "$TAG_ID" ]; then
			warn "a newer $CONFIG_IMAGE was pulled but the container still runs the old one; recreate it"
		else
			pass "running the configured image"
		fi
	else
		fail "running $RUN_IMAGE, but the Compose files say $CONFIG_IMAGE; recreate it"
	fi
fi

if [ "$RUNNING" = 1 ]; then
	VERSION_LINE=$(docker exec "$CID" photodrop version 2>/dev/null)
	RUN_VERSION=$(printf '%s' "$VERSION_LINE" | awk '{print $2}')
	if [ -z "$RUN_VERSION" ]; then
		fail "couldn't run 'photodrop version' in the container"
	elif [ -n "$CONFIG_VERSION" ] && [ "$RUN_VERSION" != "$CONFIG_VERSION" ]; then
		fail "app reports $VERSION_LINE but the image tag says $CONFIG_VERSION"
	else
		pass "app reports $VERSION_LINE"
	fi
	APP_UID=$(docker exec "$CID" sh -c 'awk "/^Uid:/ {print \$2}" /proc/1/status' 2>/dev/null)
	case $APP_UID in
	10001) pass "app runs as UID 10001" ;;
	0) fail "app runs as root; remove any user: override so the entrypoint can drop to 10001" ;;
	*) warn "app runs as UID ${APP_UID:-unknown}, not 10001" ;;
	esac
	if [ "$OFFLINE" = 0 ] && [ -n "$FETCH" ] && [ -n "$RUN_VERSION" ]; then
		API=https://api.github.com/repos/xxi0xx/PhotoDrop/releases/latest
		if [ "$FETCH" = curl ]; then LATEST=$(curl -fsS --max-time 10 "$API" 2>/dev/null)
		else LATEST=$(wget -q -T 10 -O - "$API" 2>/dev/null); fi
		LATEST=$(printf '%s' "$LATEST" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\([^"]*\)".*/\1/p' | head -n1)
		if [ -z "$LATEST" ]; then info "couldn't look up the latest release"
		elif [ "$LATEST" = "$RUN_VERSION" ]; then pass "$RUN_VERSION is the latest release"
		else info "latest release is $LATEST (running $RUN_VERSION); see CHANGELOG.md before upgrading"; fi
	fi
fi

# ---------------------------------------------------------------------------
# The environment the app sees. From the running container when there is one;
# otherwise from the Compose configuration. Values never leave these variables.
if [ "$RUNNING" = 1 ]; then
	APPENV=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$CID")
	ENV_SOURCE="the running container"
else
	APPENV=$(printf '%s\n' "$CONFIG_YAML" | awk -v s="$SERVICE" '
		/^services:/ { in_s = 1; next } in_s && /^[^ ]/ { in_s = 0 }
		in_s && $0 == "  " s ":" { in_svc = 1; next } in_svc && /^  [^ ]/ { in_svc = 0 }
		in_svc && /^    environment:/ { in_env = 1; next } in_env && /^    [^ ]/ { in_env = 0 }
		in_env && /^      [A-Za-z_][A-Za-z0-9_]*:/ {
			l = $0; sub(/^      /, "", l); k = substr(l, 1, index(l, ":") - 1); v = substr(l, index(l, ":") + 1)
			sub(/^ /, "", v); if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2); print k "=" v }')
	ENV_SOURCE="the Compose configuration (container not running)"
fi
getenv() { printf '%s\n' "$APPENV" | sed -n "s/^$1=//p" | tail -n1; }
isset() { [ -n "$(getenv "$1")" ]; }
lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }
# Runs a check inside the container as the app user; the command sees the app's
# environment, so secrets are expanded there and never pass through this script.
inapp() { docker exec -u 10001 "$CID" sh -c "$1" 2>/dev/null; }
# Same, with T set to an Immich target's variable prefix (validated below).
inapp_target() { docker exec -u 10001 -e "T=$1" "$CID" sh -c "$2" 2>/dev/null; }

section "Settings (from $ENV_SOURCE)"
KNOWN="PHOTODROP_ADMIN_AUTH PHOTODROP_ADMIN_PASSWORD PHOTODROP_BASE_URL PHOTODROP_DATA_DIR PHOTODROP_LISTEN_ADDR
PHOTODROP_MAX_FILE_SIZE PHOTODROP_OIDC_ALLOWED_GROUPS PHOTODROP_OIDC_ALLOWED_SUBJECTS PHOTODROP_OIDC_CLIENT_ID
PHOTODROP_OIDC_CLIENT_SECRET PHOTODROP_OIDC_GROUPS_CLAIM PHOTODROP_OIDC_HOST_GROUPS PHOTODROP_OIDC_HOST_SUBJECTS
PHOTODROP_OIDC_ISSUER PHOTODROP_OIDC_SCOPES PHOTODROP_RATE_LIMIT_DISABLED PHOTODROP_RATE_LIMIT_MULTIPLIER
PHOTODROP_S3_ACCESS_KEY_ID PHOTODROP_S3_BACKENDS PHOTODROP_S3_BUCKET PHOTODROP_S3_ENDPOINT PHOTODROP_S3_PATH_STYLE
PHOTODROP_S3_PREFIX PHOTODROP_S3_PRESIGN_TTL PHOTODROP_S3_REGION PHOTODROP_S3_SECRET_ACCESS_KEY PHOTODROP_S3_SESSION_TOKEN
PHOTODROP_SECRETS_KEY_FILE PHOTODROP_SECRETS_PREVIOUS_KEY_FILES PHOTODROP_STORAGE_BACKEND_KEY PHOTODROP_STORAGE_PROVIDER
PHOTODROP_TRUSTED_PROXY_CIDRS PHOTODROP_TURNSTILE_SECRET_KEY PHOTODROP_TURNSTILE_SITE_KEY PHOTODROP_UPLOAD_SESSION_MAX_ASSETS
PHOTODROP_UPLOAD_SESSION_MAX_BYTES PHOTODROP_UPLOAD_SESSION_TTL PHOTODROP_IMMICH_TARGET PHOTODROP_IMMICH_TARGETS"
APP_KEYS=$(printf '%s\n' "$APPENV" | sed -n 's/^\(PHOTODROP_[A-Za-z0-9_]*\)=.*/\1/p' | sort -u)
known_key() {
	printf '%s\n' $KNOWN | grep -qx "$1" && return 0
	case $1 in
	PHOTODROP_IMMICH_*_URL|PHOTODROP_IMMICH_*_API_KEY|PHOTODROP_IMMICH_*_PUBLIC_URL|PHOTODROP_IMMICH_*_LINK_MATCH) return 0 ;;
	PHOTODROP_S3_*) return 0 ;;
	esac
	return 1
}
UNKNOWN=
for key in $(printf '%s\n%s\n' "$APP_KEYS" "$ENV_KEYS" | grep '^PHOTODROP_' | sort -u); do
	[ "$key" = PHOTODROP_IMAGE ] && continue
	known_key "$key" && continue
	case $key in
	PHOTODROP_TEST_*|PHOTODROP_BROWSER_FIXTURE*) fail "$key is a test-only setting; remove it from production" ;;
	*) UNKNOWN="$UNKNOWN $key" ;;
	esac
done
[ -z "$UNKNOWN" ] || warn "PhotoDrop doesn't read these (typo?):$UNKNOWN"
if [ -n "$ENV_KEYS" ]; then
	MISSING=
	for key in $(printf '%s\n' "$ENV_KEYS" | grep '^PHOTODROP_' | sort -u); do
		[ "$key" = PHOTODROP_IMAGE ] && continue
		known_key "$key" || continue
		printf '%s\n' "$APP_KEYS" | grep -qx "$key" || MISSING="$MISSING $key"
	done
	if [ -n "$MISSING" ]; then
		fail "set in .env but not passed to the app (add them to the service's environment: or env_file:):$MISSING"
	else
		pass "every PHOTODROP_ setting in .env reaches the app"
	fi
fi

AUTH=$(lower "$(getenv PHOTODROP_ADMIN_AUTH)"); AUTH=${AUTH:-password}
case $AUTH in
password|oidc|password+oidc) pass "sign-in mode: $AUTH" ;;
*) fail "PHOTODROP_ADMIN_AUTH must be password, oidc or password+oidc" ;;
esac
PW=$(getenv PHOTODROP_ADMIN_PASSWORD)
case $AUTH in
*password*)
	if [ ${#PW} -ge 12 ] && [ ${#PW} -le 72 ]; then pass "admin password is set and 12-72 characters"
	else fail "admin password must be 12-72 characters"; fi ;;
*) [ -z "$PW" ] || info "PHOTODROP_ADMIN_PASSWORD is set but unused in oidc mode; you can remove it" ;;
esac
unset PW

BASE=$(getenv PHOTODROP_BASE_URL)
case $BASE in
"") fail "PHOTODROP_BASE_URL is empty; guest links, OIDC and Immich linking need the public origin" ;;
https://*/*) fail "PHOTODROP_BASE_URL must be an origin only, with no path or trailing slash" ;;
https://*) pass "PHOTODROP_BASE_URL is an https origin" ;;
http://*) warn "PHOTODROP_BASE_URL uses http; sign-in cookies need https in production" ;;
*) fail "PHOTODROP_BASE_URL must start with https://" ;;
esac

PROXIES=$(getenv PHOTODROP_TRUSTED_PROXY_CIDRS)
if contains "$(printf '%s' "$PROXIES" | tr -d ' ')" 0.0.0.0/0 || contains "$(printf '%s' "$PROXIES" | tr -d ' ')" ::/0; then
	fail "PHOTODROP_TRUSTED_PROXY_CIDRS trusts every address; list only your reverse proxy's network"
elif [ -n "$PROXIES" ]; then pass "trusted proxies are limited to specific networks"
else info "no trusted proxies; behind a reverse proxy, rate limits then see the proxy's address for everyone"; fi
case $(lower "$(getenv PHOTODROP_RATE_LIMIT_DISABLED)") in true|1|yes) warn "rate limiting is disabled" ;; esac
if isset PHOTODROP_TURNSTILE_SITE_KEY && isset PHOTODROP_TURNSTILE_SECRET_KEY; then pass "Turnstile: both keys set"
elif isset PHOTODROP_TURNSTILE_SITE_KEY || isset PHOTODROP_TURNSTILE_SECRET_KEY; then fail "Turnstile needs both the site key and the secret key"
fi

STORAGE=$(lower "$(getenv PHOTODROP_STORAGE_PROVIDER)")
case ${STORAGE:-local} in
local) info "storage: local (in the data directory)" ;;
s3)
	missing=
	for k in PHOTODROP_S3_BUCKET PHOTODROP_S3_ACCESS_KEY_ID PHOTODROP_S3_SECRET_ACCESS_KEY; do isset "$k" || missing="$missing $k"; done
	if [ -n "$missing" ]; then fail "S3 storage is missing:$missing"; else pass "S3 storage settings present"; fi ;;
*) info "storage provider: ${STORAGE}" ;;
esac
isset PHOTODROP_S3_BACKENDS && info "named storage backends: $(getenv PHOTODROP_S3_BACKENDS | tr ',' ' ')"

# --- OIDC ---
LINK_EMAIL=0
TARGETS=$(getenv PHOTODROP_IMMICH_TARGETS); [ -n "$TARGETS" ] || TARGETS=$(getenv PHOTODROP_IMMICH_TARGET)
for key in $(printf '%s' "$TARGETS" | tr ',' ' '); do
	P=PHOTODROP_IMMICH_$(printf '%s' "$key" | tr 'a-z-' 'A-Z_')_
	[ "$(lower "$(getenv "${P}LINK_MATCH")")" = email ] && LINK_EMAIL=1
done
case $AUTH in
*oidc*)
	section "Identity provider (OIDC)"
	ISSUER=$(getenv PHOTODROP_OIDC_ISSUER)
	case $ISSUER in
	https://*) pass "issuer is https" ;;
	"") fail "PHOTODROP_OIDC_ISSUER is empty" ;;
	*) fail "PHOTODROP_OIDC_ISSUER must be https" ;;
	esac
	isset PHOTODROP_OIDC_CLIENT_ID && pass "client ID is set" || fail "PHOTODROP_OIDC_CLIENT_ID is empty"
	isset PHOTODROP_OIDC_CLIENT_SECRET && pass "client secret is set" || fail "PHOTODROP_OIDC_CLIENT_SECRET is empty"
	if isset PHOTODROP_OIDC_ALLOWED_SUBJECTS || isset PHOTODROP_OIDC_ALLOWED_GROUPS; then pass "administrator allowlist is set"
	else fail "set PHOTODROP_OIDC_ALLOWED_GROUPS or _SUBJECTS, or no one can sign in as administrator"; fi
	if isset PHOTODROP_OIDC_HOST_GROUPS || isset PHOTODROP_OIDC_HOST_SUBJECTS; then pass "host allowlist is set"
	else info "no host allowlist; only administrators can sign in"; fi
	SCOPES=" $(getenv PHOTODROP_OIDC_SCOPES) "; [ "$SCOPES" != "  " ] || SCOPES=" openid profile email "
	case $SCOPES in *" openid "*) pass "scopes include openid" ;; *) fail "PHOTODROP_OIDC_SCOPES must include openid" ;; esac
	if [ "$LINK_EMAIL" = 1 ]; then
		case $SCOPES in *" email "*) pass "scopes include email (needed for LINK_MATCH=email)" ;; *) fail "LINK_MATCH=email needs the email scope" ;; esac
	fi
	if isset PHOTODROP_OIDC_ALLOWED_GROUPS || isset PHOTODROP_OIDC_HOST_GROUPS; then
		case $SCOPES in *" profile "*) ;; *) warn "group allowlists are set but scopes lack profile; authentik sends groups with profile" ;; esac
	fi
	if [ "$RUNNING" = 1 ] && [ "$OFFLINE" = 0 ]; then
		inapp 'i=$PHOTODROP_OIDC_ISSUER; d=$(wget -q -T 10 -O - "${i%/}/.well-known/openid-configuration") || exit 2
			d=$(printf %s "$d" | tr -d " \n\t"); case $d in *"\"issuer\":\"$i\""*) exit 0 ;; esac; exit 3'
		case $? in
		0) pass "discovery document reachable from the container and its issuer matches exactly" ;;
		2) fail "the container can't fetch the issuer's discovery document" ;;
		*) fail "the discovery document's issuer differs from PHOTODROP_OIDC_ISSUER (check the trailing slash)" ;;
		esac
	fi ;;
esac

# --- Secrets key ---
section "Secrets key"
KEYFILE=$(getenv PHOTODROP_SECRETS_KEY_FILE)
DATA=$(getenv PHOTODROP_DATA_DIR); DATA=${DATA:-/data}
MOUNTS=
[ -z "$CID" ] || MOUNTS=$(docker inspect --format '{{range .Mounts}}{{.Type}}|{{.Source}}|{{.Destination}}{{println}}{{end}}' "$CID")
mount_source() { printf '%s\n' "$MOUNTS" | awk -F'|' -v d="$1" '$3 == d { print $2 }' | head -n1; }
if [ -z "$KEYFILE" ]; then
	info "no secrets key; hosts can't link Immich accounts"
else
	if [ "$RUNNING" = 1 ]; then
		set -- $(inapp 'f=$PHOTODROP_SECRETS_KEY_FILE; [ -r "$f" ] || { echo unreadable; exit; }; stat -L -c "%u %a" "$f"; base64 -d < "$f" 2>/dev/null | wc -c')
		if [ "${1:-}" = unreadable ] || [ $# -lt 2 ]; then fail "the app user (10001) can't read the key file inside the container"
		else
			if mode_open "$2"; then fail "key file is accessible to group or other (mode $2); chmod 400 it"
			else pass "key file readable by the app, mode $2"; fi
			[ "${3:-0}" = 32 ] && pass "key decodes to 32 bytes" || info "couldn't confirm the key length here; the startup log check below is authoritative"
		fi
	fi
	SRC=$(mount_source "$KEYFILE")
	if [ -n "$SRC" ] && [ -e "$SRC" ]; then
		set -- $(stat -L -c '%u %a' "$SRC" 2>/dev/null)
		if [ $# -eq 2 ]; then
			[ "$1" = 10001 ] && pass "host key file owned by UID 10001" || warn "host key file owned by UID $1; run: sudo chown 10001:10001 <key file>"
			mode_open "$2" && fail "host key file mode $2; run: sudo chmod 400 <key file>" || pass "host key file mode $2"
		else
			info "couldn't stat the host key file (run with sudo for this check)"
		fi
		DSRC=$(mount_source "$DATA")
		case $SRC in
		"$DSRC"/*) fail "the key file is inside the data directory, so every /data backup carries it; keep it outside /data" ;;
		*) pass "key file is outside the data directory" ;;
		esac
	elif [ -n "$CID" ]; then
		info "the key file isn't its own mount (a Docker secret); host-side owner and mode checks skipped"
	else
		info "a key file is configured; start the container to check it"
	fi
	PREV=$(getenv PHOTODROP_SECRETS_PREVIOUS_KEY_FILES)
	[ -z "$PREV" ] || warn "previous keys are still configured; once 'photodrop rotate-secrets' has finished, remove PHOTODROP_SECRETS_PREVIOUS_KEY_FILES"
fi

# --- Immich ---
if [ -n "$TARGETS" ]; then
	section "Immich"
	DEFAULT=$(getenv PHOTODROP_IMMICH_TARGET)
	if [ -n "$DEFAULT" ] && ! contains "$TARGETS" "$DEFAULT"; then fail "PHOTODROP_IMMICH_TARGET isn't in PHOTODROP_IMMICH_TARGETS"; fi
	KEYS_UPPER=
	for key in $(printf '%s' "$TARGETS" | tr ',' ' '); do
		if ! printf '%s' "$key" | grep -Eq '^[a-z][a-z0-9]*(-[a-z0-9]+)*$'; then fail "target key '$key' must be lowercase letters, digits and single dashes"; continue; fi
		U=$(printf '%s' "$key" | tr 'a-z-' 'A-Z_'); KEYS_UPPER="$KEYS_UPPER $U"
		P=PHOTODROP_IMMICH_${U}_
		URL=$(getenv "${P}URL")
		MATCH=$(lower "$(getenv "${P}LINK_MATCH")"); MATCH=${MATCH:-subject}
		case $MATCH in subject|email) ;; *) fail "$key: ${P}LINK_MATCH must be subject or email" ;; esac
		if [ -z "$URL" ]; then
			isset "${P}API_KEY" && fail "$key: API key set without ${P}URL" || info "$key: historical target (no URL)"
			continue
		fi
		case $URL in http://*|https://*) ;; *) fail "$key: ${P}URL must be http(s)"; continue ;; esac
		if isset "${P}API_KEY"; then info "$key: API key configured (the administrator's account), link match: $MATCH"
		else info "$key: link-only (no API key), link match: $MATCH"; fi
		PUB=$(getenv "${P}PUBLIC_URL")
		case $PUB in ""|https://*) ;; *) warn "$key: ${P}PUBLIC_URL should be https" ;; esac
		[ "$RUNNING" = 1 ] && [ "$OFFLINE" = 0 ] || continue
		# Everything below runs inside the container, so it uses the same network
		# as the app; the API key is expanded there and never reaches this script.
		set -- $(inapp_target "$P" 'eval "u=\${${T}URL}"; u=${u%/}
			v=$(wget -q -T 10 -O - "$u/api/server/version") || { echo unreachable; exit; }
			printf %s "$v" | tr -d " \n" | sed -n "s/.*\"major\":\([0-9]*\).*\"minor\":\([0-9]*\).*\"patch\":\([0-9]*\).*/\1 \2 \3/p"')
		if [ "${1:-}" = unreachable ] || [ $# -lt 3 ]; then fail "$key: the container can't reach Immich's API"; continue; fi
		if [ "$1" -gt 3 ] || { [ "$1" -eq 3 ] && { [ "$2" -gt 4 ] || { [ "$2" -eq 4 ] && [ "$3" -ge 2 ]; }; }; }; then
			pass "$key: Immich $1.$2.$3 is reachable from the container"
		else
			fail "$key: Immich $1.$2.$3 is older than 3.4.2; linking needs 3.4.2 or later"
		fi
		OAUTH=$(inapp_target "$P" 'eval "u=\${${T}URL}"; wget -q -T 10 -O - "${u%/}/api/server/features" | tr -d " \n" | grep -o "\"oauth\":[a-z]*"')
		case $OAUTH in
		*true) pass "$key: Immich OAuth sign-in is enabled" ;;
		*false) if [ -n "$KEYFILE" ]; then fail "$key: Immich OAuth is off, so hosts can't link"; else info "$key: Immich OAuth is off"; fi ;;
		*) warn "$key: couldn't read Immich's features" ;;
		esac
		if isset "${P}API_KEY"; then
			R=$(inapp_target "$P" 'eval "u=\${${T}URL}"; eval "k=\${${T}API_KEY}"; u="${u%/}/api/api-keys/me"
				if ! b=$(wget -q -T 10 -O - --header "x-api-key: $k" "$u"); then
					case $(wget -T 10 -O /dev/null --header "x-api-key: $k" "$u" 2>&1) in
					*" 401"*|*" 403"*) echo rejected ;; *) echo unreachable ;; esac
					exit
				fi
				b=$(printf %s "$b" | tr -d " \n")
				case $b in *"\"all\""*) echo all ;; esac
				for p in album.create album.read asset.upload albumAsset.create; do
					case $b in *"\"$p\""*|*"\"all\""*) ;; *) echo "missing:$p" ;; esac
				done
				echo ok')
			case $R in
			*rejected*) fail "$key: Immich rejects the configured API key" ;;
			*unreachable*) warn "$key: couldn't check the configured API key" ;;
			*missing:*) fail "$key: the configured API key lacks:$(printf '%s\n' "$R" | sed -n 's/^missing:/ /p' | tr -d '\n')" ;;
			*all*) warn "$key: the configured API key has every permission; a key with album.create, album.read, asset.upload and albumAsset.create is enough" ;;
			*ok*) pass "$key: the configured API key works and has the four needed permissions" ;;
			*) warn "$key: couldn't check the configured API key" ;;
			esac
		fi
	done
	ORPHANS=
	for k in $APP_KEYS; do
		case $k in PHOTODROP_IMMICH_TARGET|PHOTODROP_IMMICH_TARGETS) continue ;; PHOTODROP_IMMICH_*) ;; *) continue ;; esac
		rest=${k#PHOTODROP_IMMICH_}; ok=0
		for U in $KEYS_UPPER; do case $rest in "$U"_URL|"$U"_API_KEY|"$U"_PUBLIC_URL|"$U"_LINK_MATCH) ok=1 ;; esac; done
		[ "$ok" = 1 ] || ORPHANS="$ORPHANS $k"
	done
	[ -z "$ORPHANS" ] || warn "these don't belong to any target in PHOTODROP_IMMICH_TARGETS:$ORPHANS"
fi

# --- Data ---
section "Data"
if [ -n "$CID" ]; then
	DSRC=$(printf '%s\n' "$MOUNTS" | awk -F'|' -v d="$DATA" '$3 == d { print $1 "|" $2 }' | head -n1)
	case $DSRC in
	"") fail "nothing is mounted at $DATA; the database lives only in the container" ;;
	volume\|*) info "$DATA is a named or anonymous volume; make sure your backups include it" ;;
	bind\|*)
		pass "$DATA is a bind mount from the host"
		SRC=${DSRC#bind|}
		set -- $(stat -c '%u %a' "$SRC" 2>/dev/null)
		if [ $# -eq 2 ]; then
			[ "$1" = 10001 ] && pass "host data folder owned by UID 10001" || warn "host data folder owned by UID $1, not 10001"
			mode_open "$2" && warn "host data folder mode $2; 700 keeps uploads and the database private" || pass "host data folder mode $2"
		fi
		set -- $(df -P "$SRC" 2>/dev/null | awk 'NR == 2 { gsub(/%/, "", $5); print int($4 / 1048576), $5 }')
		if [ $# -eq 2 ]; then
			if [ "$1" -lt 5 ] || [ "$2" -ge 90 ]; then warn "data disk: ${1} GiB free, ${2}% used"
			else pass "data disk: ${1} GiB free, ${2}% used"; fi
		fi ;;
	esac
	if [ "$RUNNING" = 1 ]; then
		inapp 'test -s "${PHOTODROP_DATA_DIR:-/data}/photodrop.db"' && pass "database file present" || fail "no database file in $DATA"
	fi
fi
info "backups: can't be checked from here; keep a recent stopped backup of $DATA, and the secrets key backed up separately"

# --- Logs ---
if [ -n "$CID" ]; then
	section "Logs since the container last started"
	STARTED=$(docker inspect --format '{{.State.StartedAt}}' "$CID")
	LOGS=$(docker logs --since "$STARTED" "$CID" 2>&1)
	if [ -n "$KEYFILE" ] && [ "$RUNNING" = 1 ]; then
		case $LOGS in
		*'"msg":"secrets key loaded"'*) pass "startup log: secrets key loaded" ;;
		*) fail "startup log doesn't say 'secrets key loaded'" ;;
		esac
	fi
	ERRORS=$(printf '%s\n' "$LOGS" | grep -c '"level":"ERROR"')
	WARNINGS=$(printf '%s\n' "$LOGS" | grep -c '"level":"WARN"')
	if [ "$ERRORS" = 0 ] && [ "$WARNINGS" = 0 ]; then pass "no errors or warnings logged"
	else
		warn "$ERRORS errors and $WARNINGS warnings logged; read them privately with: docker compose logs $SERVICE"
		# Show a message (and its error, if any) only when it is plain words, so no
		# address, path or value can leak.
		printf '%s\n' "$LOGS" | grep -E '"level":"(ERROR|WARN)"' |
			sed -n -e 's/.*"msg":"\([^"]*\)".*"error":"\(\([^"\\]\|\\.\)*\)".*/\1: \2/p' -e 't' -e 's/.*"msg":"\([^"]*\)".*/\1/p' |
			sed 's/\\"/"/g' | sort | uniq -c | sort -rn | head -n 8 |
			while read -r n msg; do
				case $msg in *[!A-Za-z\ \;\,\'\(\)_:\"-]*) printf '         %sx (message withheld: contains addresses or values)\n' "$n" ;;
				*) printf '         %sx %s\n' "$n" "$msg" ;; esac
			done
	fi
fi

# --- Public URL ---
if [ "$OFFLINE" = 0 ] && [ -n "$FETCH" ]; then
	case $BASE in
	https://*|http://*)
		section "Public URL"
		if [ "$FETCH" = curl ]; then CODE=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$BASE/healthz" 2>/dev/null)
		else wget -q -T 10 -O /dev/null "$BASE/healthz" 2>/dev/null && CODE=200 || CODE=failed; fi
		case $CODE in
		200) pass "PHOTODROP_BASE_URL/healthz answers through your reverse proxy" ;;
		*) fail "PHOTODROP_BASE_URL/healthz didn't answer 200 (got ${CODE:-nothing}); check the reverse proxy, DNS and TLS" ;;
		esac ;;
	esac
fi

# --- Manual ---
section "Check by hand (not visible from this server)"
info "authentik, Immich's provider: redirect URI <your PhotoDrop origin>/api/admin/destinations/immich/callback"
[ "$LINK_EMAIL" = 1 ] && info "authentik, PhotoDrop's provider: Preview shows email_verified: true for each host; users can't change their own email"
info "Immich: Auto Register is off, and each host has an Immich account"
info "a copy of the secrets key is stored somewhere other than the data backups"

printf '\nSummary: %d passed, %d warnings, %d failed\n' "$PASSES" "$WARNS" "$FAILS"
[ "$FAILS" = 0 ]
