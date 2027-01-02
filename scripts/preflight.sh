#!/bin/sh
# Checks the machine before `make up`: Docker and Compose, memory and disk, the eight sibling
# repositories (on the shared-network layout) and every file the stack mounts from them, that no
# other pacod stack holds the shared container names, the admin password's length, the HTTPS
# certificate and the stack's ports. Prints what it finds; exits 1 on a blocking problem.
set -eu
cd "$(dirname "$0")/.."

port=${STACK_HTTP_PORT:-8800}
fail=0
ok() { printf '  ok    %s\n' "$1"; }
warn() { printf '  warn  %s\n' "$1"; }
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }

echo "preflight:"

if ! docker info >/dev/null 2>&1; then
	bad "Docker is not running (start Docker Desktop or the daemon)"
	exit 1
fi
ok "Docker $(docker version --format '{{.Server.Version}}')"

cv=$(docker compose version --short 2>/dev/null || echo 0)
major=${cv%%.*}
minor=$(echo "$cv" | cut -d. -f2)
if [ "$major" -gt 2 ] || { [ "$major" -eq 2 ] && [ "$minor" -ge 26 ]; }; then
	ok "Docker Compose $cv"
else
	bad "Docker Compose $cv is too old: 2.26 or newer is needed (include, !reset, !override)"
fi

mem=$(docker info --format '{{.MemTotal}}')
gib=$(( (mem + 536870912) / 1073741824 ))
if [ "$mem" -lt 7500000000 ]; then
	warn "Docker has about ${gib} GiB of memory; the full stack with the embedding model wants 8 GB (Docker Desktop: Settings > Resources). EMBEDDINGS_BACKEND=auto picks the light stand-in below that"
else
	ok "Docker memory about ${gib} GiB"
fi
case ",${STACK_PROFILES:-}," in *,ingestion,*)
	[ "$gib" -ge 16 ] || warn "STACK_PROFILES has ingestion, whose service alone may use 7 GiB: with ${gib} GiB for Docker, expect containers to be killed (exit 137)" ;;
esac

# The published images need less than a build of them (STACK_IMAGES_NEXT: what make up-hub and make
# up-build are about to choose; else the stack's own choice, scripts/images-from.sh).
case ${STACK_IMAGES_NEXT:-$(cat .state/images-from 2>/dev/null || true)} in
	hub*) need_gib=25 what="the published images and the models need" ;;
	*) need_gib=45 what="the first build needs" ;;
esac
free_gib=$(df -k . | awk 'NR==2 {print int($4 / 1048576)}')
if [ "$free_gib" -lt "$need_gib" ]; then
	warn "${free_gib} GiB of free disk; $what about $need_gib GiB"
else
	ok "free disk ${free_gib} GiB"
fi

for r in pacod-id pacod-gw pacod-ap pacod-cms pacod-kb pacod-benchmark pacod-broker pacod-aggregator; do
	if [ ! -d "../$r" ]; then
		bad "../$r is missing: the stack runs on the eight sibling checkouts' files, with published images too"
		continue
	fi
	if [ ! -d "../$r/platform" ]; then
		bad "../$r has no platform/ directory: check out the branch with the shared-network layout (pacod-net)"
		continue
	fi
	branch=$(git -C "../$r" branch --show-current 2>/dev/null || echo '?')
	# The listeners only servers reach moved to pacod-admin-net in every repository at once; a
	# checkout from before would call addresses that no longer answer, or refuse the aliases as
	# listen addresses (pacod-id and pacod-gw before 3872f32 and the gateway's network commit).
	case $r in pacod-id) app=deploy/compose/docker-compose.yml ;; pacod-gw|pacod-broker|pacod-aggregator) app=deploy/docker-compose.yml ;;
		pacod-ap) app=pacod-api/docker-compose.yml ;; *) app=docker-compose.yml ;; esac
	if ! grep -q pacod-admin-net "../$r/$app" 2>/dev/null; then
		bad "../$r ($branch) is from before pacod-admin-net: check out its branch pacod-admin-net, or one based on it (a private branch: rebase it onto pacod-admin-net)"
		continue
	fi
	# overlays/ap.yml adds the log directories to pacod-ap's one-shot ap-volumes; without the service
	# compose refuses the whole stack ("neither an image nor a build context").
	if [ "$r" = pacod-ap ] && ! grep -q '^  ap-volumes:' "../$r/$app"; then
		bad "../$r ($branch) is older than the stack (its images still run as root): git -C ../$r pull"
		continue
	fi
	ok "../$r ($branch)"
done

# Every file and folder the stack mounts from a sibling checkout (platform.yml, overlays/). A
# checkout older than the stack lacks some of them, and compose then makes an empty directory in
# the place of each: the service reading it fails, and says so only in its own log (pacod-caddy:
# "Could not import /etc/caddy/sites/ap-agents.caddy: is a directory").
# What to do about a source the sibling lacks on disk, from what its git says: restore a file the
# checkout has (git counts it deleted, so no pull brings it back), or pull a checkout that is older,
# named by branch and commit, since a pull that does not move it has a reason `git status` gives.
mount_fix() { # mount_fix REPO PATH-IN-REPO
	if git -C "../$1" cat-file -e "HEAD:$2" 2>/dev/null; then
		echo "../$1 has it, but not on disk, so a pull will not bring it back: git -C ../$1 checkout -- $2"
	elif at=$(git -C "../$1" log -1 --format=%h 2>/dev/null); then
		branch=$(git -C "../$1" branch --show-current 2>/dev/null || true)
		echo "../$1 (${branch:-detached} at $at) is older than the stack: git -C ../$1 pull; if that says up to date, git -C ../$1 status says why (another branch, local changes)"
	else
		echo "../$1 is older than the stack (git -C ../$1 pull)"
	fi
}
mount_problems=0
for src in $(sed -n 's#^[[:space:]]*-[[:space:]]*\(\.\./pacod-[a-z-]*/[^:]*\):.*#\1#p' platform.yml overlays/*.yml | sort -u); do
	repo=$(printf '%s\n' "$src" | cut -d/ -f2)
	[ -d "../$repo" ] || continue # reported above
	rel=${src#../$repo/}
	case ${src##*/} in
	*.*) # a file
		if [ -d "$src" ]; then
			bad "$src is a directory where ../$repo has a file, left by a start that found the file missing: remove it (sudo rmdir $src); then $(mount_fix "$repo" "$rel")"
			mount_problems=1
		elif [ ! -f "$src" ]; then
			bad "$src is missing: $(mount_fix "$repo" "$rel")"
			mount_problems=1
		fi ;;
	*) # a folder, which an earlier failed start may also have left empty
		if [ ! -d "$src" ] || [ -z "$(ls -A "$src" 2>/dev/null)" ]; then
			bad "$src is missing or empty: $(mount_fix "$repo" "$rel")"
			mount_problems=1
		fi ;;
	esac
done
[ "$mount_problems" = 1 ] || ok "every file the stack mounts from the sibling checkouts is there"

# The shared names (pacod-*) exist once per host: another pacod stack must be stopped first. The
# stack's nightly reset runs outside its compose project (Makefile: scheduler).
others=$(docker ps --format '{{.Names}} {{.Label "com.docker.compose.project"}}' |
	awk '$2 != "pacod-stack" && $1 != "pacod-stack-reset" && ($1 ~ /^(pacod|gw|ap|cms|kb|bench|broker|agg|id)-/) {print $1 " (" $2 ")"}')
if [ -n "$others" ]; then
	bad "other pacod containers are running; stop their stacks first: $(echo "$others" | tr '\n' ' ')"
else
	ok "no other pacod stack is running"
fi

# The admin's password (stack.local.env): pacod-id refuses a role holder's shorter than 12
# characters and stops at every start. Left empty, `make up` generates one of 24.
pw=${STACK_ADMIN_PASSWORD:-}
if [ -z "$pw" ]; then
	ok "admin password: generated (make urls shows it)"
elif [ "${#pw}" -lt 12 ]; then
	bad "STACK_ADMIN_PASSWORD has ${#pw} characters; pacod-id needs 12 or more (stack.local.env)"
else
	ok "admin password: ${#pw} characters"
fi

# HTTPS: the certificate and key stack.env names, in its certificates' directory (certs/README.md):
# STACK_CERTS_DIR, absolute or relative to the configuration's directory (STACK_CONFIG, from the
# Makefile: the deployment's or this checkout's), else that directory's certs/ (render-env.sh).
certs=${STACK_CERTS_DIR:-certs}
case $certs in /*) ;; *) certs=${STACK_CONFIG:-.}/$certs ;; esac
if [ -n "${STACK_CERTS_DIR:-}" ]; then
	if [ -d "$certs" ]; then
		certs=$(cd "$certs" && pwd -P)
		ok "certificates in $certs (STACK_CERTS_DIR)"
	else
		bad "STACK_CERTS_DIR=$STACK_CERTS_DIR: $certs is not a directory"
	fi
fi
# The edge sees that directory alone, mounted at /etc/caddy/tls: a link in it to a file outside it
# (certbot's live/ links into archive/) leads nowhere there, and the edge does not start.
if [ -d "$certs" ]; then
	real=$(cd "$certs" && pwd -P)
	links=$(find "$real" -type l 2>/dev/null || true)
	ifs=$IFS
	IFS='
'
	for l in $links; do
		t=$(readlink "$l")
		case $t in /*) ;; *) t=$(dirname "$l")/$t ;; esac
		d=$(cd "$(dirname "$t")" 2>/dev/null && pwd -P) || d=
		case $d/ in
			"$real"/*) ;;
			*) bad "$l is a link to $(readlink "$l"), outside $real: the edge sees only that directory, so the link leads nowhere there; put the file itself in it (certs/README.md)" ;;
		esac
	done
	IFS=$ifs
fi
cert=${STACK_TLS_CERT:-}
key=${STACK_TLS_KEY:-}
ports="$port"
if [ -n "$cert$key" ]; then
	ports="$port ${STACK_HTTPS_PORT:-443}"
	if [ -z "$cert" ] || [ -z "$key" ]; then
		bad "set both STACK_TLS_CERT and STACK_TLS_KEY in stack.env, or neither (plain HTTP)"
	elif [ ! -f "$certs/$cert" ] || [ ! -f "$certs/$key" ]; then
		bad "$certs/$cert and $certs/$key must exist, and the user who runs make must reach them: the HTTPS certificate and its key (certs/README.md)"
	# A key the user who runs make cannot read is not looked into: on Linux it is root's, mode 600,
	# as certs/README.md says (only the edge reads it).
	elif ! grep -q -- '-----BEGIN CERTIFICATE-----' "$certs/$cert" ||
		{ [ -r "$certs/$key" ] && ! grep -q -- '-----BEGIN .*PRIVATE KEY-----' "$certs/$key"; }; then
		bad "$certs/$cert or $certs/$key is not PEM (a certificate, an unencrypted private key)"
	elif grep -q '^PLACEHOLDER' "$certs/$cert"; then
		warn "$certs/$cert is the self-signed placeholder: browsers warn and the products' sign-in fails until the real certificate is there"
	elif [ -r "$certs/$key" ]; then
		ok "certificate $certs/$cert"
	else
		ok "certificate $certs/$cert (its key not read here: root's, for the edge alone)"
	fi
	# What counts is that the edge reads both: on Linux it runs as root without the capability to
	# bypass file permissions (cap_drop ALL), so only root's bits as owner, as group or as others
	# count. Not where Docker's root is not the host's (rootless, userns-remap), nor through Docker
	# Desktop's file sharing (macOS, Windows), which does not apply them.
	if [ "$(uname -s)" = Linux ] && ! docker info --format '{{json .SecurityOptions}}' 2>/dev/null | grep -q -E 'rootless|userns'; then
		for f in "$cert" "$key"; do
			[ -n "$f" ] && [ -f "$certs/$f" ] || continue
			set -- $(stat -L -c '%u %g %a' "$certs/$f")
			mode=$((0$3))
			if [ "$1" = 0 ]; then can=$((mode & 0400)); elif [ "$2" = 0 ]; then can=$((mode & 0040)); else can=$((mode & 0004)); fi
			[ "$can" != 0 ] ||
				bad "$certs/$f: the edge cannot read it (root without the capability to bypass file permissions): sudo chown root:root $certs/$f, mode 600, or chmod 644 it (certs/README.md)"
		done
	fi
	# The one certificate serves every site: the stack's (*.STACK_DOMAIN) and the websites'
	# (*.STACK_SITE_DOMAIN), those only with the CMS (STACK_PRODUCTS: no other product brings it, so
	# it runs when the list is empty or names it or all).
	cms_runs=false
	for name in $(printf %s "${STACK_PRODUCTS:-all}" | tr '[:upper:],' '[:lower:] '); do
		case ${name#pacod-} in all | cms) cms_runs=true ;; esac
	done
	if [ "$cms_runs" = true ]; then
		hosts="${STACK_STUDIO_SUBDOMAIN:-studio}.$STACK_DOMAIN ${STACK_CMS_SUBDOMAIN:-cms}.${STACK_SITE_DOMAIN:-$STACK_DOMAIN}"
	else
		hosts="id.$STACK_DOMAIN"
	fi
	if [ -f "$certs/$cert" ] && command -v openssl >/dev/null; then
		for h in $hosts; do
			openssl x509 -noout -checkhost "$h" -in "$certs/$cert" 2>/dev/null | grep -q 'does match' ||
				warn "$certs/$cert does not cover $h: browsers refuse it there (certs/README.md)"
		done
	fi
fi

# A production stack (STACK_MODE=production, README: Production): real mail, no nightly reset, an
# admin password of its own, HTTPS with a real certificate.
if [ "${STACK_MODE:-demo}" = production ]; then
	if [ -n "${STACK_RESET_TIME:-}" ]; then
		bad "STACK_MODE=production with STACK_RESET_TIME=$STACK_RESET_TIME: a nightly reset would put a baseline back over the data; set it empty"
	else
		ok "production: no nightly reset"
	fi
	if [ -z "${STACK_SMTP_HOST:-}" ]; then
		bad "STACK_MODE=production without STACK_SMTP_HOST: sign-up confirmations and password resets would only reach the mail sink"
	else
		ok "production: mail through ${STACK_SMTP_HOST}:${STACK_SMTP_PORT:-587}"
	fi
	[ -n "${STACK_ADMIN_PASSWORD:-}" ] || bad "STACK_MODE=production: set STACK_ADMIN_PASSWORD in stack.local.env (not a generated one)"
	if [ -z "$cert" ]; then
		bad "STACK_MODE=production without HTTPS (STACK_TLS_CERT, STACK_TLS_KEY)"
	elif [ -f "$certs/$cert" ] && grep -q '^PLACEHOLDER' "$certs/$cert"; then
		bad "STACK_MODE=production with the self-signed placeholder certificate"
	fi
fi

for pt in $ports; do
	if docker ps --format '{{.Names}} {{.Label "com.docker.compose.project"}}' | grep -q '^pacod-caddy pacod-stack$'; then
		ok "port $pt is the stack's own"
	elif (command -v lsof >/dev/null && lsof -nP -iTCP:"$pt" -sTCP:LISTEN >/dev/null 2>&1); then
		bad "port $pt is in use; free it or change the port in stack.env"
	else
		ok "port $pt is free"
	fi
done

# The forwarders for applications on other machines, when stack.env names their address: their
# ports (render-env.sh checks the addresses and who may call them).
edge_port() { # edge_port CONTAINER BIND PORT
	[ -n "$2" ] || return 0
	if docker ps --format '{{.Names}} {{.Label "com.docker.compose.project"}}' | grep -q "^$1 pacod-stack\$"; then
		ok "port $3 is the stack's own ($1)"
	elif (command -v lsof >/dev/null && lsof -nP -iTCP:"$3" -sTCP:LISTEN >/dev/null 2>&1); then
		bad "port $3 ($1 on $2) is in use; free it or change its port in stack.env"
	else
		ok "port $3 is free ($1 on $2)"
	fi
}
edge_port id-internal-edge "${STACK_ID_INTERNAL_BIND:-}" "${STACK_ID_INTERNAL_PORT:-8071}"
edge_port gw-admin-edge "${STACK_GW_ADMIN_BIND:-}" "${STACK_GW_ADMIN_PORT:-8081}"

exit $fail
