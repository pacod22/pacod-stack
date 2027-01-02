#!/bin/sh
# Renders the central configuration (stack.env), the generated secrets (.state/secrets.env) and
# the bootstrap's credentials (.state/bootstrap.env) into the variable names each repository's
# compose file reads. Nothing in the repositories is edited: compose.yml passes these files to
# each `include` as its env_file.
#
#   .state/env/stack.env           every include: addresses, sites, secrets, credentials
#   .state/env/<product>.env       the product's own names (later file wins), e.g. cms's and
#                                  kb's PACOD_GW_API_KEY, each its own gateway key
#   .state/env/id.container.env    pacod-id's container environment (its config's ${...})
#   .state/pacod-id.toml           pacod-id's configuration: config/pacod-id.toml with the clients of
#                                  other applications (id-apps/), .state/env/id-apps.env their secrets
#   .state/env/bootstrap-id.env    what pacod-ap's bootstrap scripts read as deploy/secrets/id.env
#   .state/env/providers.env       the provider keys, read by the gateway bootstrap only
#   .state/compose.yml             compose.yml with the products that run (STACK_PRODUCTS),
#                                  .state/products their names, .state/profiles compose's profiles,
#                                  .state/build-profiles those whose images are built or pulled
#   .state/compose.all.yml         the same with every product, for make down and make clean
#   .state/env/caddy.env           the edge's variables for a deployment's own sites
#
# With STACK_DEPLOYMENT (README: Deployments), the configuration is that directory's: its
# stack.env and stack.local.env, its certs/ (or STACK_CERTS_DIR), and what it adds to the products
# (caddy/*.caddy, pacod-id.toml, env/<name>.env, overlays/<name>.yml). The state stays in this
# checkout's .state, which then belongs to that deployment alone (.state/deployment).
#
# Run by `make up` and `make bootstrap`; safe to run any time. Prints no secret.
set -eu
cd "$(dirname "$0")/.."
home=$(pwd)
state=$home/.state
mkdir -p "$state/env" "$state/cms/storage" "$state/cms/backup"
umask 077

[ -f "$state/secrets.env" ] || { echo "render-env: .state/secrets.env is missing; run make init" >&2; exit 1; }
touch "$state/bootstrap.env"

# The deployment directory: where the configuration comes from (empty: this checkout, the stack's
# own demo). An absolute path, for the compose files and the containers that mount it.
deployment=${STACK_DEPLOYMENT:-}
if [ -n "$deployment" ]; then
	case $deployment in
		/*) ;;
		*) echo "render-env: STACK_DEPLOYMENT=$deployment is not an absolute path" >&2; exit 1 ;;
	esac
	case $deployment in
		*[!A-Za-z0-9._/-]*) echo "render-env: STACK_DEPLOYMENT=$deployment: keep its path to letters, digits and . _ / -" \
			"(compose and the Makefile take it as one word)" >&2; exit 1 ;;
	esac
	[ -d "$deployment" ] || { echo "render-env: STACK_DEPLOYMENT=$deployment is not a directory" >&2; exit 1; }
	deployment=$(cd "$deployment" && pwd -P)
	[ -f "$deployment/stack.env" ] || { echo "render-env: $deployment has no stack.env (README: Deployments)" >&2; exit 1; }
	config=$deployment
else
	config=$home
fi
# .state holds one deployment's secrets and credentials, and the volumes its data: another
# configuration on them would mean another deployment's secrets on this one's data. A stack made
# before deployments existed has no .state/deployment: it is the checkout's own.
owner=$(cat "$state/deployment" 2>/dev/null || echo .)
if [ "$owner" != "${deployment:-.}" ]; then
	if [ "$owner" = . ]; then owner="this checkout (no STACK_DEPLOYMENT)"; fi
	echo "render-env: this stack's state and data belong to $owner, not to ${deployment:-this checkout}:" \
		"run make with that STACK_DEPLOYMENT, or make clean first (README: Deployments)" >&2
	exit 1
fi

set -a
. "$config/stack.env"
# The machine's own values (the admin's password, provider keys), never committed: they win.
if [ -f "$config/stack.local.env" ]; then . "$config/stack.local.env"; fi
. "$state/secrets.env"
. "$state/bootstrap.env"
set +a

# demo (the default): the stack as a showcase, with its nightly reset, demo websites, dev users
# and a mail sink. production: the stack holds real data -- no reset or baseline, no demo content,
# no dev users or dev tokens, mail through STACK_SMTP_HOST (README: Production).
mode=${STACK_MODE:-demo}
case $mode in
	demo | production) ;;
	*) echo "render-env: STACK_MODE=$mode is neither demo nor production" >&2; exit 1 ;;
esac

# The log files (stack.env's STACK_LOG_DIR), one directory per service. Absolute: a relative bind
# source in an included compose file is read against that file's directory, not pacod-stack. Made
# here, by the user who runs make, so that Docker does not create them as root (and `make clean`
# can delete them).
log_dir=${STACK_LOG_DIR:-$state/logs}
case $log_dir in /*) ;; *) log_dir=$home/$log_dir ;; esac
ap_logs=$log_dir/ap
if ! (umask 022 && mkdir -p "$log_dir/cms" "$ap_logs/api" "$ap_logs/admin-api" "$ap_logs/ingestion" \
	"$ap_logs/ingestion-cpu" "$ap_logs/improvement-loop" "$ap_logs/improvement-loop-worker" \
	"$ap_logs/newsletter-worker" 2>/dev/null); then
	echo "render-env: cannot create the log directories under $log_dir (STACK_LOG_DIR)" >&2
	exit 1
fi
# The level and format of every product (stack.env's STACK_LOG_LEVEL and STACK_LOG_FORMAT,
# docs/LOGGING.md), written below in each product's own variables and spelling.
log_level=$(printf %s "${STACK_LOG_LEVEL:-info}" | tr '[:upper:]' '[:lower:]')
case $log_level in
	warning) log_level=warn ;;
	debug | info | warn | error) ;;
	*) echo "render-env: STACK_LOG_LEVEL=$STACK_LOG_LEVEL is not a level: debug, info, warn or error" >&2; exit 1 ;;
esac
log_format=$(printf %s "${STACK_LOG_FORMAT:-text}" | tr '[:upper:]' '[:lower:]')
case $log_format in
	json) caddy_log_format=json ;;
	# Caddy's name for its readable format.
	text) caddy_log_format=console ;;
	*) echo "render-env: STACK_LOG_FORMAT=$STACK_LOG_FORMAT is not a format: text or json" >&2; exit 1 ;;
esac
# Python's spelling (pacod-ap's APP_LOG_LEVEL).
log_level_upper=$(printf %s "$log_level" | tr '[:lower:]' '[:upper:]')

# Where the products' images come from (scripts/images-from.sh, which alone writes it): built here
# from the checkouts, or the published ones of a version, which overlays/hub/ then names.
images_from=$(cat "$state/images-from" 2>/dev/null || echo build)
case $images_from in
	build) hub_version= ;;
	"hub "?*) hub_version=${images_from#hub } ;;
	*) echo "render-env: .state/images-from says \"$images_from\", not build or hub <version>: run make up-hub or make up-build" >&2; exit 1 ;;
esac

# The products that run (stack.env's STACK_PRODUCTS), by the names of their overlays: empty or `all`,
# every one. pacod-id and the shared layer always run. A product brings what it cannot run without:
# compose refuses a depends_on on a service the project lacks, even one with required: false, and
# kb-pipeline depends on pacod-gw and on pacod-embeddings, which comes with pacod-ap, bench-api on
# the gateway's load agent; pacod-ap makes every model call through the gateway.
all_products="gw ap cms kb bench broker agg"
products=
# (Not $p: that is the HTTP port.)
for name in $(printf %s "${STACK_PRODUCTS:-all}" | tr '[:upper:],' '[:lower:] '); do
	name=${name#pacod-}
	case $name in
		all) products=$all_products ;;
		id) ;;
		benchmark) products="$products bench" ;;
		aggregator) products="$products agg" ;;
		gw | ap | cms | kb | bench | broker | agg) products="$products $name" ;;
		*) echo "render-env: STACK_PRODUCTS (stack.env or stack.local.env) names $name, which is not a product: gw, ap, cms, kb, bench, broker," \
			"agg (or pacod-gw, ..., pacod-benchmark, pacod-aggregator), all, or id, which always runs" >&2
			exit 1 ;;
	esac
done
runs() { case " $products " in *" $1 "*) ;; *) return 1 ;; esac; }
also=
needs() { # needs PRODUCT OTHER...: PRODUCT runs with the others only
	product=$1
	shift
	runs "$product" || return 0
	for other in "$@"; do
		if ! runs "$other"; then
			products="$products $other"
			also="$also $other (for $product)"
		fi
	done
}
needs kb gw ap
needs ap gw
needs bench gw
if [ -n "$also" ]; then echo "render-env: STACK_PRODUCTS runs$also too"; fi
# In the order of compose.yml, pacod-id first.
selected=id
for name in $all_products; do
	if runs "$name"; then selected="$selected $name"; fi
done

d=$STACK_DOMAIN
# The CMS's subdomains (stack.env): the studio's under STACK_DOMAIN, the three demo websites' under
# STACK_SITE_DOMAIN. One DNS label each.
studio=${STACK_STUDIO_SUBDOMAIN:-studio}
cms=${STACK_CMS_SUBDOMAIN:-cms}
minimal=${STACK_CMS_MINIMAL_SUBDOMAIN:-minimal}
space=${STACK_CMS_SPACE_SUBDOMAIN:-space}
for pair in "STACK_STUDIO_SUBDOMAIN=$studio" "STACK_CMS_SUBDOMAIN=$cms" "STACK_CMS_MINIMAL_SUBDOMAIN=$minimal" \
	"STACK_CMS_SPACE_SUBDOMAIN=$space"; do
	case ${pair#*=} in
		*[!a-z0-9-]* | -* | *-) echo "render-env: $pair is not a subdomain: lowercase letters, digits and inner hyphens" >&2; exit 1 ;;
	esac
done
[ "$cms" != "$minimal" ] && [ "$cms" != "$space" ] && [ "$minimal" != "$space" ] || {
	echo "render-env: STACK_CMS_SUBDOMAIN ($cms), STACK_CMS_MINIMAL_SUBDOMAIN ($minimal) and" \
		"STACK_CMS_SPACE_SUBDOMAIN ($space) must differ" >&2
	exit 1
}
# The studio sits beside the other products under STACK_DOMAIN: never on one of their subdomains.
for taken in id app chat console gw kb bench broker broker-api agg agg-api agents grafana mail prometheus; do
	[ "$studio" != "$taken" ] || {
		echo "render-env: STACK_STUDIO_SUBDOMAIN=$studio is already the edge's ($taken.$STACK_DOMAIN): choose another" >&2
		exit 1
	}
done
# The CMS's websites (stack.env's STACK_SITE_DOMAIN): <id>.<sd>, the stack's <cms>.<sd>,
# <minimal>.<sd> and <space>.<sd>. A website runs its owner's script, so the studio refuses to start when <sd> shares
# a registrable domain with <studio>.<d> and id.<d> -- unless it is a public suffix, as localhost
# is, or STACK_SITE_DOMAIN_SHARED=true accepts the risk. What can be told here, a domain the same as
# the other or under it, stops the render instead; the studio checks the rest (another name under
# the same registrable domain) when it starts.
sd=${STACK_SITE_DOMAIN:-$d}
site_domain_shared=${STACK_SITE_DOMAIN_SHARED:-false}
case $site_domain_shared in
	true | false) ;;
	*) echo "render-env: STACK_SITE_DOMAIN_SHARED=$site_domain_shared is not true or false" >&2; exit 1 ;;
esac
# Only with the CMS (STACK_PRODUCTS): without it there is neither a studio nor a website.
if runs cms; then
	shared=false
	if [ "$sd" != localhost ] && [ "$d" != localhost ]; then
		case $sd in "$d" | *."$d") shared=true ;; esac
		case $d in *."$sd") shared=true ;; esac
	fi
	if [ "$shared" = true ] && [ "$site_domain_shared" != true ]; then
		echo "render-env: the CMS's websites (*.$sd) would share the domain of $studio.$d and id.$d, and the" \
			"studio refuses to start then: set STACK_SITE_DOMAIN (stack.env, or stack.local.env for this machine)" \
			"to another registrable domain, or STACK_SITE_DOMAIN_SHARED=true over HTTPS to accept that" \
			"(stack.env.example)" >&2
		exit 1
	fi
	if [ "$site_domain_shared" = true ] && [ "$d" != localhost ]; then
		# Shared on purpose: only over HTTPS, where the studio's and pacod-id's cookies are __Host-
		# cookies a website's script cannot set.
		if [ -z "${STACK_TLS_CERT:-}${STACK_TLS_KEY:-}" ]; then
			echo "render-env: STACK_SITE_DOMAIN_SHARED=true needs HTTPS (STACK_TLS_CERT, STACK_TLS_KEY): over plain HTTP" \
				"the websites could set the cookies the studio and the sign-in receive" >&2
			exit 1
		fi
	fi
	# On the very domain (localhost's default, or shared on purpose), a website's subdomain must not be
	# one the edge already routes: Caddy's own site would hide the website, and the demo websites are
	# created at these hosts unchecked.
	if [ "$sd" = "$d" ]; then
		for h in "$cms" "$minimal" "$space"; do
			for taken in "$studio" id app chat console gw kb bench broker broker-api agg agg-api agents grafana mail prometheus; do
				[ "$h" != "$taken" ] || {
					echo "render-env: the CMS website subdomain $h.$d is already the edge's ($taken):" \
						"choose another STACK_CMS_SUBDOMAIN, STACK_CMS_MINIMAL_SUBDOMAIN or STACK_CMS_SPACE_SUBDOMAIN" >&2
					exit 1
				}
			done
		done
	fi
fi
p=$STACK_HTTP_PORT
hp=${STACK_HTTPS_PORT:-443}
# HTTPS when stack.env names a certificate (certs/): every address is https://, on STACK_HTTPS_PORT,
# and plain HTTP on STACK_HTTP_PORT only redirects. Without one, plain HTTP on STACK_HTTP_PORT.
cert=${STACK_TLS_CERT:-}
key=${STACK_TLS_KEY:-}
# The certificates (the deployment's own sites' too, caddy/*.caddy): the directory stack.env's
# STACK_CERTS_DIR names, absolute or relative to the configuration's directory; without one, the
# deployment's certs/, else the checkout's. The edge mounts it whole (platform.yml). A directory
# named is never made: a mistyped one would only hide the certificates.
if [ -z "${STACK_CERTS_DIR:-}" ]; then
	certs_dir=$config/certs
	if [ -n "$deployment" ] && [ ! -d "$certs_dir" ]; then mkdir -p "$certs_dir"; fi
else
	certs_dir=$STACK_CERTS_DIR
	case $certs_dir in /*) ;; *) certs_dir=$config/$certs_dir ;; esac
	[ -d "$certs_dir" ] || { echo "render-env: STACK_CERTS_DIR=$STACK_CERTS_DIR: $certs_dir is not a directory" >&2; exit 1; }
	certs_dir=$(cd "$certs_dir" && pwd -P)
	case $certs_dir in
		*[!A-Za-z0-9._/-]*) echo "render-env: STACK_CERTS_DIR=$STACK_CERTS_DIR: keep its path ($certs_dir) to letters," \
			"digits and . _ / - (compose mounts it as one word)" >&2; exit 1 ;;
	esac
fi
# A deployment's own edge sites (caddy/*.caddy: its other domains, its redirects), imported by the
# stack's Caddyfile; without one, the stack's empty set (config/no-sites/).
sites_dir=$home/config/no-sites
if [ -n "$deployment" ] && [ -d "$deployment/caddy" ]; then sites_dir=$deployment/caddy; fi
if [ -n "$cert$key" ]; then
	for f in "$cert" "$key"; do
		[ -n "$f" ] && [ -f "$certs_dir/$f" ] || {
			echo "render-env: STACK_TLS_CERT and STACK_TLS_KEY must both name a file in $certs_dir (see certs/README.md)" >&2
			exit 1
		}
	done
	scheme=https port=$hp default=443
	auto_https=disable_certs
	tls="tls /etc/caddy/tls/$cert /etc/caddy/tls/$key"
else
	scheme=http port=$p default=80
	auto_https=off
	tls=
fi
# pacod-cms over HTTPS: its prod profile, as its own stage and prod presets run it (template cache
# on), and the studio's __Host- cookies (overlays/cms.yml). Over plain HTTP: the dev profile, which
# assumes no HTTPS, as pacod-cms's dev preset on a laptop.
if [ "$scheme" = https ]; then
	cms_host_cookies=true cms_session_cookie=__Host-studio-session cms_profile=prod
else
	cms_host_cookies=false cms_session_cookie=JSESSIONID cms_profile=dev
fi
# The port in addresses: none when it is the scheme's default.
if [ "$port" = "$default" ]; then url_port=; else url_port=$port; fi
url() { printf '%s://%s.%s%s' "$scheme" "$1" "$d" "${url_port:+:$url_port}"; }
site_url() { printf '%s://%s.%s%s' "$scheme" "$1" "$sd" "${url_port:+:$url_port}"; }
origin=$scheme://$d${url_port:+:$url_port}
# Published beyond this machine (STACK_BIND not a loopback address): what is safe on a laptop is
# closed. The mail viewer (it shows every reset and invitation link), Prometheus and Grafana (a
# viewer can query Prometheus through it) ask for the admin's sign-in, the gateway console's
# /grafana answers 403, and the app's dev tokens (dev-token-<user>, no password) are off.
case $STACK_BIND in
	127.* | ::1 | localhost) public=false ;;
	*) public=true ;;
esac
# pacod-ap runs as in development only on a demo stack kept on this machine, the one stack with dev
# tokens (dev-token-<user>: admin, no password; `make verify` signs in with one for its chat turn).
# pacod-ap accepts a dev token only when APP_ENV=development and AUTH_ALLOW_DEV_TOKENS=true, its two
# locks: both follow this one value, so that a published or production stack has both shut.
if [ "$public" = false ] && [ "$mode" != production ]; then ap_dev=true; else ap_dev=false; fi

# The forwarders for applications on other machines (README: Applications on other machines):
# a listener the stack keeps on pacod-admin-net, published on one address of this machine to the
# addresses its ALLOW_CIDRS name alone (config/internal-edge.caddy). Plain HTTP, so the address
# is a private one (a LAN's, a VPN's such as Tailscale's 100.64.0.0/10, an IPv6 unique-local one, or
# loopback), never every interface; and the CIDRs are narrow, none that admits every address or the
# stack's own containers. edge NAME BIND PORT CIDRS DEFAULT_PORT sets edge_publish (the address,
# bracketed for IPv6; loopback while it is off, since compose reads the service's settings even
# then), edge_port, edge_cidrs (spaces) and edge_url (empty: off).
edge() {
	e_name=$1 e_bind=$2 edge_port=${3:-$5} e_cidrs=$(printf %s "$4" | tr ',' ' ')
	edge_publish=127.0.0.1 edge_cidrs= edge_url=
	case $edge_port in
		'' | *[!0-9]*) echo "render-env: ${e_name}_PORT=$edge_port is not a port" >&2; exit 1 ;;
	esac
	[ "$edge_port" -ge 1 ] && [ "$edge_port" -le 65535 ] || { echo "render-env: ${e_name}_PORT=$edge_port is not a port" >&2; exit 1; }
	[ -n "$e_bind" ] || return 0
	case $e_bind in
		0.0.0.0 | :: | '[::]' | '*') echo "render-env: ${e_name}_BIND=$e_bind is every interface of this machine:" \
			"name one private address of it (the forwarder speaks plain HTTP)" >&2; exit 1 ;;
	esac
	e_addr=${e_bind#\[}
	e_addr=${e_addr%\]}
	if printf %s "$e_addr" | grep -Eqx '([0-9]{1,3}\.){3}[0-9]{1,3}'; then
		case $e_addr in
			10.* | 192.168.* | 127.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | 100.6[4-9].* | 100.[7-9][0-9].* | 100.1[01][0-9].* | 100.12[0-7].*) ;;
			*) echo "render-env: ${e_name}_BIND=$e_bind is not a private address: the forwarder speaks plain HTTP," \
				"so it stays on a private network or a VPN" >&2; exit 1 ;;
		esac
		edge_publish=$e_addr
	elif printf %s "$e_addr" | grep -Eqix '[0-9a-f:]*:[0-9a-f:]*'; then
		case $(printf %s "$e_addr" | tr 'A-F' 'a-f') in
			f[cd]*:* | ::1) ;;
			*) echo "render-env: ${e_name}_BIND=$e_bind is not a private address (IPv6: fc00::/7, unique-local):" \
				"the forwarder speaks plain HTTP, so it stays on a private network or a VPN" >&2; exit 1 ;;
		esac
		edge_publish="[$e_addr]"
	else
		echo "render-env: ${e_name}_BIND=$e_bind is not an IP address of this machine" >&2
		exit 1
	fi
	[ -n "$e_cidrs" ] || { echo "render-env: ${e_name}_BIND is set, ${e_name}_ALLOW_CIDRS is not: name the addresses" \
		"of the machines that may call it" >&2; exit 1; }
	# Split on spaces below: no character the shell would expand.
	case $e_cidrs in
		*[!0-9A-Fa-f.:/\ ]*) [ "$e_cidrs" = private_ranges ] || { echo "render-env: ${e_name}_ALLOW_CIDRS=$4 holds what is" \
			"not an address or a CIDR range (separate them by spaces or commas)" >&2; exit 1; } ;;
	esac
	for e_c in $e_cidrs; do
		case $e_c in
			0.0.0.0/0 | ::/0 | private_ranges) echo "render-env: ${e_name}_ALLOW_CIDRS names $e_c, which admits every address" \
				"(private_ranges the stack's own containers too): name the other machines' addresses" >&2; exit 1 ;;
		esac
		if printf %s "$e_c" | grep -Eqx '([0-9]{1,3}\.){3}[0-9]{1,3}(/([0-9]|[12][0-9]|3[0-2]))?'; then
			e_len=${e_c#*/}
			[ "$e_len" != "$e_c" ] || e_len=32
			[ "$e_len" -ge 8 ] || { echo "render-env: ${e_name}_ALLOW_CIDRS names $e_c, wider than a /8" >&2; exit 1; }
			case $e_c in
				172.1[6-9].* | 172.2[0-9].* | 172.3[01].*) echo "render-env: warning: ${e_name}_ALLOW_CIDRS names $e_c, in" \
					"Docker's own ranges (172.16.0.0/12): it may admit this machine's containers" >&2 ;;
			esac
		elif printf %s "$e_c" | grep -Eqix '[0-9a-f:]*:[0-9a-f:]*(/[0-9]{1,3})?'; then
			e_len=${e_c#*/}
			[ "$e_len" != "$e_c" ] || e_len=128
			[ "$e_len" -ge 16 ] && [ "$e_len" -le 128 ] || { echo "render-env: ${e_name}_ALLOW_CIDRS names $e_c, wider than a /16" >&2; exit 1; }
		else
			echo "render-env: ${e_name}_ALLOW_CIDRS names $e_c, which is not an address or a CIDR range" >&2
			exit 1
		fi
	done
	edge_cidrs=$(echo $e_cidrs)
	edge_url=http://$edge_publish:$edge_port
	echo "render-env: ${e_name} at $edge_url for $edge_cidrs alone: plain HTTP, tokens and client secrets cross" \
		"the network as they are (a private network or a VPN only)"
	case $STACK_BIND:$STACK_DOMAIN in
		127.*:* | ::1:* | localhost:* | *:localhost) echo "render-env: warning: ${e_name}_BIND is set, but the stack's sites" \
			"are this machine's alone (STACK_BIND=$STACK_BIND, STACK_DOMAIN=$STACK_DOMAIN): other machines reach the" \
			"forwarder, not the issuer, so their sign-in cannot work" >&2 ;;
	esac
}
# pacod-id's internal listener (id-internal-edge, overlays/id.yml): the catalogue, the role feed
# and the token checks of the applications on other machines (id-apps/).
edge STACK_ID_INTERNAL "${STACK_ID_INTERNAL_BIND:-}" "${STACK_ID_INTERNAL_PORT:-}" "${STACK_ID_INTERNAL_ALLOW_CIDRS:-}" 8071
id_internal_publish=$edge_publish id_internal_port=$edge_port id_internal_cidrs=$edge_cidrs id_internal_url=$edge_url
# The gateway's management API (gw-admin-edge, overlays/gw.yml): an application on another machine
# registers its tool servers there, with an admin token. Only while the gateway runs.
gw_admin_bind=${STACK_GW_ADMIN_BIND:-}
if [ -n "$gw_admin_bind" ] && ! runs gw; then
	echo "render-env: warning: STACK_GW_ADMIN_BIND is set, but the gateway does not run (STACK_PRODUCTS): no forwarder" >&2
	gw_admin_bind=
fi
edge STACK_GW_ADMIN "$gw_admin_bind" "${STACK_GW_ADMIN_PORT:-}" "${STACK_GW_ADMIN_ALLOW_CIDRS:-}" 8081
gw_admin_publish=$edge_publish gw_admin_port=$edge_port gw_admin_cidrs=$edge_cidrs gw_admin_url=$edge_url

# The add-ons that run (stack.env's STACK_ADDONS): what no product needs to work, by their names.
# Empty or `all`: every one; `none`: none. What the products that run cannot do without runs
# anyway, as STACK_PRODUCTS brings a product's needs:
#   monitoring  Prometheus, Alertmanager, Grafana, the trace collector and the exporters (the
#               profile monitoring; ap for pacod-ap's own two, while it runs)
#   testing     the gateway's tester (its console's Testing page), the load tests' agent and mock
#               (the profile gw-testing), and its mock provider (gw-mock). pacod-benchmark drives
#               the agent and the mock, so they run with it. A demo stack's gateway answers through
#               the mock provider without a provider key (scripts/bootstrap.py), so a demo stack
#               keeps that one.
#   mail-sink   pacod-mailpit (the profile mail-sink): every mail goes there without STACK_SMTP_HOST.
# The settings that name them are empty while they do not run (overlays/gw.yml, overlays/broker.yml).
all_addons="monitoring testing mail-sink"
addons=
for name in $(printf %s "${STACK_ADDONS:-all}" | tr '[:upper:],' '[:lower:] '); do
	case $name in
		all) addons=$all_addons ;;
		none) ;;
		monitoring | testing | mail-sink) addons="$addons $name" ;;
		*) echo "render-env: STACK_ADDONS (stack.env or stack.local.env) names $name, which is not an add-on:" \
			"monitoring, testing, mail-sink, all or none" >&2
			exit 1 ;;
	esac
done
addon() { case " $addons " in *" $1 "*) ;; *) return 1 ;; esac; }
addons_also=
addon_for() { # addon_for ADDON WHY: ADDON runs, for WHY
	addon "$1" && return 0
	addons="$addons $1"
	addons_also="$addons_also $1 ($2)"
}
if runs bench; then addon_for testing "for bench"; fi
if [ -z "${STACK_SMTP_HOST:-}" ]; then addon_for mail-sink "every mail goes to it: STACK_SMTP_HOST is empty"; fi
if [ -n "$addons_also" ]; then echo "render-env: STACK_ADDONS runs$addons_also too"; fi
gw_mock=false
if addon testing || [ "$mode" != production ]; then gw_mock=true; fi
if runs gw && [ "$gw_mock" = true ] && ! addon testing; then
	echo "render-env: STACK_ADDONS runs the gateway's mock provider too (a demo stack's gateway answers through it)"
fi
# Azure OpenAI, opt-in (AZURE_OPENAI_*, stack.env.example): the bootstrap makes the gateway's
# provider azure from these. Written with defaults: a stack.env from before has none of them.
azure_endpoint=${AZURE_OPENAI_ENDPOINT:-}
case $azure_endpoint in
	"") ;;
	mock)
		if [ "$gw_mock" != true ]; then
			echo "render-env: AZURE_OPENAI_ENDPOINT=mock needs the gateway's mock provider, which this stack" \
				"does not run (STACK_ADDONS testing)" >&2
			exit 1
		fi ;;
	https://*\?* | https://*#*)
		echo "render-env: AZURE_OPENAI_ENDPOINT takes no query (no api-version): https://<resource>.openai.azure.com" >&2
		exit 1 ;;
	https://?*)
		if [ -z "${AZURE_OPENAI_DEPLOYMENTS:-}" ] || [ -z "${AZURE_OPENAI_API_KEY:-}" ]; then
			echo "render-env: AZURE_OPENAI_ENDPOINT needs AZURE_OPENAI_DEPLOYMENTS (stack.env) and" \
				"AZURE_OPENAI_API_KEY (stack.local.env)" >&2
			exit 1
		fi ;;
	*)
		echo "render-env: AZURE_OPENAI_ENDPOINT is neither mock nor an https address" \
			"(https://<resource>.openai.azure.com)" >&2
		exit 1 ;;
esac
# The aggregator's endpoint in standalone mode (AGG_LLM_*, stack.env.example). AGG_LLM_URL=azure
# reads with a deployment of the Azure OpenAI resource above: its v1 address and its key, so that the
# key is kept in one place. AGG_LLM_MODEL names the deployment.
agg_llm_url=${AGG_LLM_URL:-} agg_llm_key=${AGG_LLM_KEY:-} agg_llm_limit=${AGG_LLM_MAX_TOKENS_FIELD:-}
if [ "$agg_llm_url" = azure ]; then
	case $azure_endpoint in
		https://?*) ;;
		*)
			echo "render-env: AGG_LLM_URL=azure reads with the stack's Azure OpenAI resource: set" \
				"AZURE_OPENAI_ENDPOINT to its address (mock is the gateway's alone)" >&2
			exit 1 ;;
	esac
	if [ -z "${AGG_LLM_MODEL:-}" ]; then
		echo "render-env: AGG_LLM_URL=azure needs AGG_LLM_MODEL, the name of one of the resource's deployments" >&2
		exit 1
	fi
	if [ -n "$agg_llm_key" ]; then
		echo "render-env: AGG_LLM_URL=azure takes the resource's key, AZURE_OPENAI_API_KEY: leave AGG_LLM_KEY" \
			"empty" >&2
		exit 1
	fi
	agg_llm_url=${azure_endpoint%/}
	agg_llm_url=${agg_llm_url%/openai/v1}
	agg_llm_url=${agg_llm_url%/openai}/openai/v1
	agg_llm_key=$AZURE_OPENAI_API_KEY
	agg_llm_limit=${agg_llm_limit:-max_completion_tokens}
fi
addons_on=
for name in $all_addons; do
	if addon "$name"; then addons_on=${addons_on:+$addons_on,}$name; fi
done
if addon monitoring; then
	otlp_endpoint=http://pacod-otel:4318 prometheus_url=http://pacod-prometheus:9090 grafana_url=$(url grafana)
else
	otlp_endpoint= prometheus_url= grafana_url=
fi
if addon testing; then gw_tester_url=http://gw-tester:8095; else gw_tester_url=; fi
# The private hosts the gateway's providers may be at (pacod-gw's PGW_EGRESS_ALLOW_PRIVATE): the
# mocks that run.
gw_egress=
if [ "$gw_mock" = true ]; then gw_egress=gw-mock; fi
if addon testing; then gw_egress=${gw_egress:+$gw_egress,}gw-load-mock; fi

# The private hosts the gateway's tool servers may be at (pacod-gw's PGW_TOOL_EGRESS_ALLOW_PRIVATE):
# the stack's own (ap-api, and the mocks that run), then those of applications on other machines
# (stack.env's STACK_GW_TOOL_EGRESS_ALLOW_PRIVATE): names, addresses or ranges, separated by commas.
tool_egress=ap-api${gw_egress:+,$gw_egress}
# pacod-kb's levels (kb-api), which run with kb (STACK_PROFILES's kb-levels, which once added them,
# is accepted and ignored): what they publish for AI agents is a tool server too.
kb_levels=false
if runs kb; then kb_levels=true; fi
if [ "$kb_levels" = true ]; then tool_egress=$tool_egress,kb-api; fi
for e_host in $(printf %s "${STACK_GW_TOOL_EGRESS_ALLOW_PRIVATE:-}" | tr ',' ' '); do
	case $e_host in
		*[!A-Za-z0-9.:/_-]*) echo "render-env: STACK_GW_TOOL_EGRESS_ALLOW_PRIVATE names $e_host, which is not a host," \
			"an address or a range (separate them by commas)" >&2; exit 1 ;;
		0.0.0.0/0 | ::/0 | 169.254.* | fe80:* | FE80:*) echo "render-env: STACK_GW_TOOL_EGRESS_ALLOW_PRIVATE names $e_host:" \
			"every address, or the link-local range of cloud metadata services; name the tool servers' hosts" >&2; exit 1 ;;
	esac
	tool_egress=$tool_egress,$e_host
done

admin_password=${STACK_ADMIN_PASSWORD:-$STACK_ADMIN_PASSWORD_GENERATED}
# The admin password's bcrypt hash, for the edge's basic auth. Made with the edge's own image and
# kept in .state with the password's SHA-256, so it is made again only when the password changes
# (a new hash on every run would recreate the edge on every `make up`).
password_hash=
private=
admin_cidrs=0.0.0.0/0
if [ "$public" = true ]; then
	admin_cidrs=127.0.0.1/32
	password_hash=$(PW=$admin_password docker run --rm -e PW --user "$(id -u):$(id -g)" \
		-v "$state:/state" caddy:2.11.6-alpine@sha256:d44355d3c2149dc580ce2cac735955d1c08d3d00882c30489c241aa51a5c10d9 sh -c '
			umask 077
			sum=$(printf %s "$PW" | sha256sum | cut -d" " -f1)
			if [ "$(sed -n 1p /state/admin-password.bcrypt 2>/dev/null)" != "$sum" ]; then
				printf "%s\n%s\n" "$sum" "$(caddy hash-password --plaintext "$PW")" > /state/admin-password.bcrypt
			fi
			sed -n 2p /state/admin-password.bcrypt')
	[ -n "$password_hash" ] || { echo "render-env: could not hash the admin password" >&2; exit 1; }
	private="import stack_private"
fi
# The embedding backend is fixed when the stack is first made: the vectors already stored in
# Qdrant and the app's caches come from it, and the other backend's vectors live in a different
# space (search would quietly return nonsense). auto picks the real model when Docker has the
# memory for the whole stack with it, else the stand-in.
if [ -f "$state/embeddings-backend" ]; then
	frozen=$(cat "$state/embeddings-backend")
	if [ "$EMBEDDINGS_BACKEND" != auto ] && [ "$EMBEDDINGS_BACKEND" != "$frozen" ]; then
		echo "render-env: the stack's vectors were made with EMBEDDINGS_BACKEND=$frozen; switching to" \
			"$EMBEDDINGS_BACKEND needs a fresh stack: make clean, then make up" >&2
		exit 1
	fi
	EMBEDDINGS_BACKEND=$frozen
else
	if [ "$EMBEDDINGS_BACKEND" = auto ]; then
		mem=$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)
		# Measured: the whole stack with bge uses about 5 GiB; Docker Desktop's 8 GB setting fits it.
		if [ "$mem" -ge 7500000000 ]; then EMBEDDINGS_BACKEND=bge; else EMBEDDINGS_BACKEND=hash; fi
	fi
	printf '%s\n' "$EMBEDDINGS_BACKEND" > "$state/embeddings-backend"
fi

# The nightly reset (stack.env's STACK_RESET_TIME and STACK_RESET_TIMEZONE; the Makefile's scheduler).
# ${...-...}, not ${...:-...}: an empty time is "off", and only a stack.env older than the reset, which
# lacks the line, gets the default.
reset_time=${STACK_RESET_TIME-05:00}
reset_tz=${STACK_RESET_TIMEZONE:-UTC}
# A production stack keeps its data: a reset would put the baseline back over it every night.
if [ "$mode" = production ]; then
	if [ -n "${STACK_RESET_TIME:-}" ]; then
		echo "render-env: STACK_MODE=production keeps its data, and STACK_RESET_TIME=$STACK_RESET_TIME would put a" \
			"baseline back over it every night: set STACK_RESET_TIME= (empty)" >&2
		exit 1
	fi
	reset_time=
fi
case $reset_time in
	'' | [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9]) ;;
	[0-9]:[0-5][0-9]) reset_time=0$reset_time ;;
	*) echo "render-env: STACK_RESET_TIME=$reset_time is not a time of day: HH:MM (24 hours), or empty for none" >&2; exit 1 ;;
esac
if [ -d /usr/share/zoneinfo ] && [ ! -f "/usr/share/zoneinfo/$reset_tz" ]; then
	echo "render-env: STACK_RESET_TIMEZONE=$reset_tz is not a time zone (e.g. UTC, Europe/Berlin)" >&2
	exit 1
fi
# On only with a baseline to go back to (scripts/baseline.sh writes .state/baseline once a save has
# finished): the home page announces no reset that would not happen.
reset=false
if [ -n "$reset_time" ] && [ -f "$state/baseline" ]; then reset=true; fi

# Google Search and Analytics (stack.env): the home page's (its template, config/Caddyfile) and
# Starward's (scripts/google.sh). Checked against the shape Google issues: the home page's template
# writes them into its markup unescaped, and the CMS renders nothing for a value of another shape.
home_google_tag=${STACK_HOME_GOOGLE_TAG:-}
home_google_verification=${STACK_HOME_GOOGLE_SITE_VERIFICATION:-}
starward_gtm_id=${STACK_STARWARD_GTM_ID:-}
starward_google_verification=${STACK_STARWARD_GOOGLE_SITE_VERIFICATION:-}
if [ -n "$home_google_tag" ] && ! printf %s "$home_google_tag" | grep -Eqx 'G-[A-Z0-9]{4,16}|GTM-[A-Z0-9]{4,12}'; then
	echo "render-env: STACK_HOME_GOOGLE_TAG=$home_google_tag is neither a GA4 measurement id (G-XXXXXXXXXX)" \
		"nor a Google Tag Manager container (GTM-XXXXXXX)" >&2
	exit 1
fi
case $starward_gtm_id in
	G-*) echo "render-env: STACK_STARWARD_GTM_ID=$starward_gtm_id is a GA4 measurement id: the CMS loads only a Google" \
		"Tag Manager container (GTM-XXXXXXX), with a Google tag for that id inside it (stack.env.example)" >&2
		exit 1 ;;
esac
if [ -n "$starward_gtm_id" ] && ! printf %s "$starward_gtm_id" | grep -Eqx 'GTM-[A-Z0-9]{4,12}'; then
	echo "render-env: STACK_STARWARD_GTM_ID=$starward_gtm_id is not a Google Tag Manager container (GTM-XXXXXXX)" >&2
	exit 1
fi
for pair in "STACK_HOME_GOOGLE_SITE_VERIFICATION=$home_google_verification" \
	"STACK_STARWARD_GOOGLE_SITE_VERIFICATION=$starward_google_verification"; do
	if [ -n "${pair#*=}" ] && ! printf %s "${pair#*=}" | grep -Eqx '[A-Za-z0-9_-]{8,128}'; then
		echo "render-env: ${pair%%=*} is not a Search Console verification: the content=\"...\" value of its" \
			"meta tag only (letters, digits, - and _)" >&2
		exit 1
	fi
done

# pacod-ap's starter agent on pacod-broker (scripts/broker-offer.sh): platform when stack.env does not
# say (a stack.env made before the setting), empty when it says empty. A production stack offers
# nothing it was not told to.
if [ "$mode" = production ]; then ap_broker_offer=${AP_BROKER_OFFER:-}; else ap_broker_offer=${AP_BROKER_OFFER-platform}; fi
case $ap_broker_offer in
	platform | public | "") ;;
	*) echo "render-env: AP_BROKER_OFFER=$ap_broker_offer is none of platform, public or empty" >&2
		exit 1 ;;
esac

# The broker pacod-ap, the CMS studio and pacod-kb connect to: the stack's own by default, or the
# one STACK_BROKER_URL names (with STACK_BROKER_TOKEN for all three instead of the accounts the
# bootstrap makes). The gateway's bridge and core stay on the stack's own broker.
broker_url=${STACK_BROKER_URL:-http://pacod-broker:8060}
broker_token=${STACK_BROKER_TOKEN:-}
case $broker_url in
	http://* | https://*) ;;
	*) echo "render-env: STACK_BROKER_URL=$broker_url is not an http(s) address" >&2
		exit 1 ;;
esac
broker_url=${broker_url%/}

# The bare domain (stack.env's STACK_HOME_REDIRECT): the home page, or a permanent redirect to
# another address (a production website), the path and query kept.
home_redirect=${STACK_HOME_REDIRECT:-}
home_redirect_directive=
if [ -n "$home_redirect" ]; then
	printf %s "$home_redirect" | grep -Eqx 'https?://[A-Za-z0-9.-]+(:[0-9]+)?' || {
		echo "render-env: STACK_HOME_REDIRECT=$home_redirect is not an origin (https://host, no path)" >&2
		exit 1
	}
	home_redirect_directive="redir $home_redirect{uri} permanent"
fi

# Mail. demo: every product's mail goes to the sink (pacod-mailpit, mail.<domain>). production: to
# the server STACK_SMTP_HOST names (make preflight wants one), STACK_SMTP_TLS starttls (the
# default), tls or none; the password in stack.local.env.
smtp_host=pacod-mailpit smtp_port=1025 smtp_tls=none smtp_user= smtp_password=
if [ -n "${STACK_SMTP_HOST:-}" ]; then
	smtp_host=$STACK_SMTP_HOST smtp_port=${STACK_SMTP_PORT:-587} smtp_tls=${STACK_SMTP_TLS:-starttls}
	smtp_user=${STACK_SMTP_USERNAME:-} smtp_password=${STACK_SMTP_PASSWORD:-}
	case $smtp_tls in
		starttls | tls | none) ;;
		*) echo "render-env: STACK_SMTP_TLS=$smtp_tls is none of starttls, tls or none" >&2; exit 1 ;;
	esac
	if [ -n "$smtp_user" ] && [ -z "$smtp_password" ]; then
		echo "render-env: STACK_SMTP_USERNAME is set, STACK_SMTP_PASSWORD is not (stack.local.env)" >&2
		exit 1
	fi
elif [ "$mode" = production ]; then
	echo "render-env: warning: STACK_MODE=production without STACK_SMTP_HOST: mail still goes to the sink" >&2
fi
# pacod-ap's spelling: SMTP_USE_TLS is STARTTLS, SMTP_USE_SSL a TLS connection from the start.
case $smtp_tls in
	starttls) ap_smtp_tls=true ap_smtp_ssl=false ;;
	tls) ap_smtp_tls=false ap_smtp_ssl=true ;;
	*) ap_smtp_tls=false ap_smtp_ssl=false ;;
esac
mail_from_name=${STACK_MAIL_FROM_NAME:-}
if [ -z "$mail_from_name" ]; then
	if [ "$mode" = production ]; then mail_from_name=$d; else mail_from_name="pacod (demo)"; fi
fi
# In production, the CMS creates no demo websites and the app neither its dev users nor dev tokens.
if [ "$mode" = production ]; then demo_websites=false; else demo_websites=true; fi

# The admin's roles at pacod-id. PID_BOOTSTRAP_ADMIN_ROLES names every product's, given when the
# account is made, and stays so: pacod-id is not recreated when the products change. Those of the
# products that run are STACK_ADMIN_ROLES, which the bootstrap gives an account that lacks one and
# make verify checks; a product that does not run pushes no roles to pacod-id to give.
all_roles=id.admin,pacod.superuser,pacod.admin,gw.platform_admin,cms.platform_admin,kb.admin,bench.admin,broker.admin,agg.admin
admin_roles=
for role in $(printf %s "$all_roles" | tr , ' '); do
	owner=${role%%.*}
	if [ "$owner" = pacod ]; then owner=ap; fi
	if [ "$owner" = id ] || runs "$owner"; then admin_roles=${admin_roles:+$admin_roles,}$role; fi
done

# ---- every include ----------------------------------------------------------------------------
{
	cat <<EOF
# Generated by scripts/render-env.sh from stack.env, .state/secrets.env and .state/bootstrap.env.
# Do not edit; edit stack.env and run make up.
STACK_HOME=$home
STACK_STATE=$state
# Where the configuration comes from (README: Deployments): the deployment directory, or this
# checkout; its certificates; its own edge sites (the stack's empty set without one).
STACK_DEPLOYMENT=$deployment
STACK_CONFIG=$config
STACK_CERTS_DIR=$certs_dir
STACK_DEPLOYMENT_SITES=$sites_dir
STACK_MODE=$mode
STACK_DOMAIN=$d
STACK_SITE_DOMAIN=$sd
STACK_HTTP_PORT=$p
STACK_HTTPS_PORT=$hp
STACK_BIND=$STACK_BIND
STACK_PUBLIC=$public
STACK_BROKER_URL=$broker_url
STACK_BROKER_TOKEN=$broker_token
# How addresses are spelled: the scheme, and the port when it is not the scheme's default.
STACK_URL_SCHEME=$scheme
STACK_URL_PORT=$url_port
STACK_ORIGIN=$origin
STACK_ADMIN_EMAIL=$STACK_ADMIN_EMAIL
STACK_ADMIN_PASSWORD=$admin_password
# The products that run (STACK_PRODUCTS, with what they need), pacod-id always, and the admin's
# roles of those (scripts/bootstrap.py, make verify, the home page).
STACK_PRODUCTS=$(printf %s "$selected" | tr ' ' ,)
# The version of the published images (overlays/hub/); empty: built here.
STACK_HUB_VERSION=$hub_version
STACK_ADMIN_ROLES=$admin_roles
STACK_PROFILES=$STACK_PROFILES
# The add-ons that run (STACK_ADDONS, with what the products need; none: none), for make verify,
# make urls and the home page, and where the products find them: empty while they do not run
# (overlays/gw.yml, overlays/broker.yml).
STACK_ADDONS=${addons_on:-none}
STACK_OTLP_ENDPOINT=$otlp_endpoint
STACK_PROMETHEUS_URL=$prometheus_url
STACK_GRAFANA_URL=$grafana_url
STACK_GW_TESTER_URL=$gw_tester_url
STACK_GW_EGRESS=$gw_egress
EMBEDDINGS_BACKEND=$EMBEDDINGS_BACKEND
TORCH_NUM_THREADS=$TORCH_NUM_THREADS
CMS_AI_MODEL=$CMS_AI_MODEL
CMS_AI_MODEL_TRANSLATE=${CMS_AI_MODEL_TRANSLATE:-}
CMS_AI_MODEL_PDF=${CMS_AI_MODEL_PDF:-}
CMS_AI_MODEL_ASSIST=${CMS_AI_MODEL_ASSIST:-}
CMS_AI_MODEL_VISION=${CMS_AI_MODEL_VISION:-}
CMS_AI_MODEL_DESIGN=${CMS_AI_MODEL_DESIGN:-}
# The nightly reset: when (in that time zone), and whether it runs (a time and a baseline).
STACK_RESET=$reset
STACK_RESET_TIME=$reset_time
STACK_RESET_TIMEZONE=$reset_tz
# Google Search and Analytics: the home page's (the edge, platform.yml) and Starward's
# (scripts/google.sh); empty: none.
STACK_HOME_GOOGLE_TAG=$home_google_tag
STACK_HOME_GOOGLE_SITE_VERIFICATION=$home_google_verification
STACK_STARWARD_GTM_ID=$starward_gtm_id
STACK_STARWARD_GOOGLE_SITE_VERIFICATION=$starward_google_verification
# pacod-ap's starter agent on pacod-broker (scripts/broker-offer.sh); empty: not offered.
AP_BROKER_OFFER=$ap_broker_offer
# The log files' directory on this machine (overlays/ap.yml, cms's LOG_DIR_HOST).
STACK_LOG_DIR=$log_dir
# Every product's log level and format (docs/LOGGING.md); the product files below spell them out.
STACK_LOG_LEVEL=$log_level
STACK_LOG_FORMAT=$log_format
# The edge's request logs: the stack's sites (config/Caddyfile), pacod-ap's sites (AP_SITE_OPTIONS, AP_AGENT_API_SITE_OPTIONS,
# the stack's access log), and the products' fragments, each with its own variable.
STACK_CADDY_LOG_FORMAT=$caddy_log_format
ID_CADDY_LOG_FORMAT=$caddy_log_format
PGW_CADDY_LOG_FORMAT=$caddy_log_format
CMS_CADDY_LOG_FORMAT=$caddy_log_format
KB_CADDY_LOG_FORMAT=$caddy_log_format
BENCH_CADDY_LOG_FORMAT=$caddy_log_format
BROKER_CADDY_LOG_FORMAT=$caddy_log_format
AGG_CADDY_LOG_FORMAT=$caddy_log_format
AP_SITE_OPTIONS='import stack_access_log'
AP_AGENT_API_SITE_OPTIONS='import stack_access_log'

# The public addresses, all through pacod-caddy.
PACOD_ID_ISSUER=$(url id)
AP_ORIGIN=$(url app)
GW_CONSOLE_ORIGIN=$(url console)
GW_API_ORIGIN=$(url gw)
CMS_STUDIO_ORIGIN=$(url "$studio")
CMS_DEMO_ORIGIN=$(site_url "$cms")
CMS_MINIMAL_ORIGIN=$(site_url "$minimal")
CMS_SPACE_ORIGIN=$(site_url "$space")
KB_ORIGIN=$(url kb)
BENCH_ORIGIN=$(url bench)
BROKER_ORIGIN=$(url broker)
BROKER_API_ORIGIN=$(url broker-api)
AGG_CONSOLE_URL=$(url agg)
AGG_API_ORIGIN=$(url agg-api)
# pacod-ap's agents as an API for pacod-broker's consumers: /v1 and /mcp (pacod-ap's ap-agents.caddy).
AP_AGENTS_ORIGIN=$(url agents)
GRAFANA_ORIGIN=$(url grafana)
MAIL_ORIGIN=$(url mail)
PROMETHEUS_ORIGIN=$(url prometheus)

# The products' Caddy fragments (platform/caddy/*.caddy) read their addresses from these.
ID_SITE=$(url id)
AP_SITE=$(url app)
GW_CONSOLE_SITE=$(url console)
GW_API_SITE=$(url gw)
CMS_STUDIO_SITE=$(url "$studio")
CMS_PUBLIC_SITE=$scheme://:$port
# The CMS's hosts, for the edge's network aliases (platform.yml) and make hosts.
CMS_STUDIO_HOST=$studio.$d
CMS_DEMO_HOST=$cms.$sd
CMS_MINIMAL_HOST=$minimal.$sd
CMS_SPACE_HOST=$space.$sd
# The studio's cookies: __Host- ones over HTTPS, which no other host can set (the dev profile the
# stack runs leaves them plain; overlays/cms.yml).
CMS_HOST_COOKIES=$cms_host_cookies
CMS_SESSION_COOKIE=$cms_session_cookie
# Who the CMS's containers run as (overlays/cms.yml): the user who runs make, who owns the
# directories they write under .state and STACK_LOG_DIR.
STACK_UID=$(id -u)
STACK_GID=$(id -g)
KB_SITE=$(url kb)
BENCH_SITE=$(url bench)
BROKER_SITE=$(url broker)
BROKER_API_SITE=$(url broker-api)
AGG_SITE=$(url agg)
AGG_API_SITE=$(url agg-api)
AP_AGENT_API_SITE=$(url agents)

# The stack's own sites (config/Caddyfile). Quoted where a value has spaces or \$: compose reads
# single-quoted values literally, and the Makefile sources this file.
STACK_HOME_SITE=$origin
# The bare domain's redirect (STACK_HOME_REDIRECT), a Caddy directive in the home page's block.
STACK_HOME_REDIRECT='$home_redirect_directive'
GRAFANA_SITE=$(url grafana)
MAIL_SITE=$(url mail)
PROMETHEUS_SITE=$(url prometheus)
STACK_AUTO_HTTPS=$auto_https
STACK_TLS='$tls'
STACK_PRIVATE='$private'
STACK_ADMIN_PASSWORD_HASH='$password_hash'
# Who may open the gateway console's /grafana (pacod-gw's gw.caddy).
STACK_ADMIN_ALLOW_CIDRS=$admin_cidrs
# pacod-id's internal listener for applications on other machines (id-internal-edge): its address
# here and its port (loopback and the default while it is off), who may call it, and the address
# those applications call (empty: off).
STACK_ID_INTERNAL_PUBLISH=$id_internal_publish
STACK_ID_INTERNAL_PORT=$id_internal_port
STACK_ID_INTERNAL_ALLOW_CIDRS='$id_internal_cidrs'
STACK_ID_INTERNAL_URL=$id_internal_url
# The gateway's management API for applications on other machines (gw-admin-edge), the same way.
STACK_GW_ADMIN_PUBLISH=$gw_admin_publish
STACK_GW_ADMIN_PORT=$gw_admin_port
STACK_GW_ADMIN_ALLOW_CIDRS='$gw_admin_cidrs'
STACK_GW_ADMIN_URL=$gw_admin_url
# The private hosts the gateway's tool servers may be at (pacod-gw's PGW_TOOL_EGRESS_ALLOW_PRIVATE).
STACK_GW_TOOL_EGRESS=$tool_egress
# pacod-id's mail (overlays/id.yml): the sink, or STACK_SMTP_HOST's server.
ID_SMTP_HOST=$smtp_host
ID_SMTP_PORT=$smtp_port
ID_SMTP_TLS=$smtp_tls
EOF
	echo
	echo "# Secrets (.state/secrets.env)."
	grep -E '^[A-Z0-9_]+=' "$state/secrets.env"
	echo
	echo "# Credentials made by the bootstrap (.state/bootstrap.env)."
	grep -E '^[A-Z0-9_]+=' "$state/bootstrap.env" || true
} > "$state/env/stack.env"

# ---- pacod-id ---------------------------------------------------------------------------------
cat > "$state/env/id.env" <<EOF
PID_BOOTSTRAP_ADMIN_EMAIL=$STACK_ADMIN_EMAIL
PID_BOOTSTRAP_ADMIN_REALM=pacod
PID_BOOTSTRAP_ADMIN_ROLES=$all_roles
PID_EMAIL_FROM_ADDRESS=id@$d
PID_EMAIL_FROM_NAME=$mail_from_name
PID_LOG=$log_level,sqlx=warn
PID_LOG_FORMAT=$log_format
EOF

cat > "$state/env/id.container.env" <<EOF
PID_SMTP_USERNAME=$smtp_user
PID_SMTP_PASSWORD=$smtp_password
PID_KEK=$PID_KEK
PID_KEK_ID=${PID_KEK_ID:-default}
PID_TOKEN_PEPPER=$PID_TOKEN_PEPPER
${PID_KEK_OLD:+PID_KEK_OLD=$PID_KEK_OLD}
${PID_LEGACY_PEPPERS:+PID_LEGACY_PEPPERS=$PID_LEGACY_PEPPERS}
PID_BOOTSTRAP_ADMIN_PASSWORD=$admin_password
PACOD_ID_ISSUER=$(url id)
AP_ORIGIN=$(url app)
GW_CONSOLE_ORIGIN=$(url console)
CMS_STUDIO_ORIGIN=$(url "$studio")
KB_ORIGIN=$(url kb)
BENCH_ORIGIN=$(url bench)
BROKER_ORIGIN=$(url broker)
AGG_CONSOLE_URL=$(url agg)
PACOD_WEB_CLIENT_SECRET=$PACOD_WEB_CLIENT_SECRET
PACOD_API_CLIENT_SECRET=$PACOD_API_CLIENT_SECRET
PGW_UI_CLIENT_SECRET=$PGW_UI_CLIENT_SECRET
PGW_ID_CLIENT_SECRET=$PGW_ID_CLIENT_SECRET
TESTER_ID_CLIENT_SECRET=$TESTER_ID_CLIENT_SECRET
CMS_ID_STUDIO_SECRET=$CMS_ID_STUDIO_SECRET
CMS_ID_SERVICE_SECRET=$CMS_ID_SERVICE_SECRET
KB_ID_UI_SECRET=$KB_ID_UI_SECRET
KB_ID_SERVICE_SECRET=$KB_ID_SERVICE_SECRET
BENCH_ID_UI_SECRET=$BENCH_ID_UI_SECRET
BENCH_ID_SERVICE_SECRET=$BENCH_ID_SERVICE_SECRET
BROKER_ID_SERVICE_SECRET=$BROKER_ID_SERVICE_SECRET
BROKER_UI_CLIENT_SECRET=$BROKER_UI_CLIENT_SECRET
AGG_ID_CLIENT_SECRET=$AGG_ID_CLIENT_SECRET
AGG_UI_CLIENT_SECRET=$AGG_UI_CLIENT_SECRET
EOF

# pacod-id's configuration: the stack's (config/pacod-id.toml) with the clients of other
# applications appended, the bundles of id-apps/ (id-apps/README.md), and their secrets in
# id-apps.env. scripts/id-apps.py checks the bundles, in the tools image for Python's TOML reader;
# without one the configuration is a copy, which needs no image. A refused bundle stops the render
# before anything is replaced, so a running pacod-id keeps its file. A file whose contents have not
# changed is left as it is (the same inode for the running container's mount), and the checksum
# is pacod-id's label (overlays/id.yml): compose recreates it when the configuration changes,
# which it does not notice of a mounted file's contents.
#
# A deployment's own pacod-id.toml (README: Deployments) is merged first, by the same script: its
# [[realm]] named pacod changes the stack's realm (its brand, sign-up, Google, legal links), its
# other realms and its clients are added. The deployment is trusted as the stack's own file is.
id_deployment_args=
if [ -n "$deployment" ] && [ -f "$deployment/pacod-id.toml" ]; then
	id_deployment_args="-v $deployment/pacod-id.toml:/deployment/pacod-id.toml:ro"
fi
if ls -d id-apps/*/ >/dev/null 2>&1 || [ -n "$id_deployment_args" ]; then
	docker image inspect pacod-stack-tools:dev >/dev/null 2>&1 || docker build -q -t pacod-stack-tools:dev tools/ >/dev/null
	# shellcheck disable=SC2086 # the mount is one word, or none
	docker run --rm --network none --user "$(id -u):$(id -g)" -v "$home:/work" $id_deployment_args \
		pacod-stack-tools:dev python3 -I /work/scripts/id-apps.py /work || exit 1
else
	# 0644: pacod-id runs as another user than the one who runs make.
	(umask 022 && cp config/pacod-id.toml "$state/pacod-id.toml.new")
	echo "# No bundle in id-apps/ (scripts/id-apps.py)." > "$state/env/id-apps.env.new"
fi
for f in pacod-id.toml env/id-apps.env; do
	if cmp -s "$state/$f.new" "$state/$f"; then rm -f "$state/$f.new"; else mv "$state/$f.new" "$state/$f"; fi
done
printf 'STACK_ID_CONFIG_SUM=%s\n' "$(cksum < "$state/pacod-id.toml" | cut -d' ' -f1)" >> "$state/env/id.env"

# ---- pacod-gw ---------------------------------------------------------------------------------
cat > "$state/env/gw.env" <<EOF
PGW_AUTH=oidc
RUST_LOG=$log_level
PGW_LOG_FORMAT=$log_format
TESTER_LOG_LEVEL=$log_level
EOF

# ---- pacod-cms --------------------------------------------------------------------------------
cat > "$state/env/cms.env" <<EOF
HTTP_PORT=$p
SPRING_PROFILE=$cms_profile
ID_ISSUER=$(url id)
STUDIO_ORIGIN=$(url "$studio")
PACOD_SITE_DOMAIN=$sd
PACOD_SITE_DOMAIN_SHARED=$site_domain_shared
DEMO_WEBSITES=$demo_websites
DEMO_HOSTS=$cms.$sd
DEMO_MINIMAL_HOSTS=$minimal.$sd
DEMO_SPACE_HOSTS=$space.$sd
MONGO_DATA_DIR=cms-mongo-data
MONGO_BACKUP_DIR=$state/cms/backup
STORAGE_HOST=$state/cms/storage
LOG_DIR_HOST=$log_dir/cms
APP_LOG_LEVEL=$log_level
APP_LOG_FORMAT=$log_format
PACOD_GW_API_KEY=${CMS_GW_KEY:-}
# The gateway agent its key is bound to (scripts/bootstrap.py); the two must agree, or the
# gateway refuses the call.
PACOD_GW_AGENT_ID=pacod-cms
PACOD_AI_MODEL=$CMS_AI_MODEL
PACOD_ID_PROVISIONER_TOKEN=${PACOD_ID_PROVISIONER_TOKEN:-}
# pacod-broker: reputation and the broker's models on the installation screen (CMS_BROKER_TOKEN,
# broker.consumer), and the websites offered as datasets, each organisation as its own provider
# (the provisioner above holds broker.provisioner for that; scripts/bootstrap.py).
PACOD_BROKER_URL=$broker_url
PACOD_BROKER_TOKEN=${broker_token:-${CMS_BROKER_TOKEN:-}}
EOF

# ---- pacod-kb ---------------------------------------------------------------------------------
# Without its levels (kb_levels, above) the pipeline gets no key for them either. kb-api announces
# what is published there on the broker, as the account the bootstrap makes (broker.provider), with
# the gateway's address, where agents read it: only while there is a broker. The gateway is also who
# kb-api believes when an agent works for a person (their private space), while it runs.
kb_announces=false
if [ "$kb_levels" = true ] && { runs broker || [ -n "${STACK_BROKER_URL:-}" ]; }; then kb_announces=true; fi
cat > "$state/env/kb.env" <<EOF
QDRANT_MODE=server
KB_STORAGE_BACKEND=database
KB_ID_ISSUER=$(url id)
KB_UI_ORIGIN=$(url kb)
KB_DATA=kb-data
KB_MODEL_CACHE=pacod-hf-cache
EMBEDDINGS_URL=http://pacod-embeddings:8080
PACOD_GW_API_KEY=${KB_GW_KEY:-}
PACOD_GW_AGENT_ID=pacod-kb
LLM_CONVERTER_ENABLED=false
LLM_CONVERTER_MODEL=$KB_LLM_MODEL
CONTENT_SECURITY_LLM_MODEL=$KB_LLM_MODEL
LLM_EXTRACT_MODEL=${KB_EXTRACT_MODEL:-}
KB_EXTRACT_ROUNDS=${KB_EXTRACT_ROUNDS:-3}
KB_API_URL=$([ "$kb_levels" = true ] && echo http://kb-api:8000)
KB_API_DB_HOST=pacod-postgres
$([ "$kb_levels" = true ] || echo PIPELINE_LEVELS_SECRET=)
KB_ANNOUNCE_URL=$([ "$kb_announces" = true ] && echo "$broker_url")
KB_ANNOUNCE_TOKEN=$([ "$kb_announces" = true ] && echo "${broker_token:-${KB_ANNOUNCE_TOKEN:-}}")
KB_MCP_URL=$([ "$kb_announces" = true ] && echo "$(url gw)/mcp")
KB_GATEWAY_URL=$([ "$kb_levels" = true ] && runs gw && echo http://pacod-gw:8080)
LOG_LEVEL=$log_level
LOG_FORMAT=$log_format
EOF

# ---- pacod-benchmark --------------------------------------------------------------------------
# The gateway it manages is named once the bootstrap has made its token (BENCH_GW_ADMIN_TOKEN,
# scripts/bootstrap.py): bench-api refuses a gateway without one. make up recreates it then.
cat > "$state/env/bench.env" <<EOF
BENCH_GW_ADMIN_URL=${BENCH_GW_ADMIN_TOKEN:+http://pacod-gw-admin:8081}
EOF

# ---- pacod-broker -----------------------------------------------------------------------------
# The broker's own settings are in overlays/broker.yml; its log format is the stack's.
cat > "$state/env/broker.env" <<EOF
BROKER_LOG_FORMAT=$log_format
EOF

# ---- pacod-aggregator -------------------------------------------------------------------------
# The aggregator's own settings are in overlays/agg.yml; its log format is the stack's. Its console
# switches its model between two endpoints, so both are written here: gateway mode's always,
# standalone mode's as stack.env names them. Each key stays beside its own address, so that the
# gateway's key never goes to another address. Without an endpoint of its own, AGG_LLM_MODEL names
# the gateway's model, as it did when there was one endpoint.
agg_gw_model=${AGG_GW_MODEL:-}
if [ -z "${AGG_LLM_URL:-}" ] && [ -z "$agg_gw_model" ]; then
	agg_gw_model=${AGG_LLM_MODEL:-}
fi
cat > "$state/env/agg.env" <<EOF
AGG_LOG_FORMAT=$log_format
AGG_LLM_URL=$agg_llm_url
AGG_LLM_KEY=$agg_llm_key
AGG_LLM_MODEL=${AGG_LLM_MODEL:-}
AGG_LLM_MAX_TOKENS_FIELD=$agg_llm_limit
AGG_GW_URL=http://pacod-gw:8080/v1
AGG_GW_KEY=${AGG_GW_KEY:-}
AGG_GW_MODEL=$agg_gw_model
AGG_GW_AGENT=pacod-aggregator
EOF

# ---- pacod-ap ---------------------------------------------------------------------------------
# Compose's side: the names pacod-ap's compose files interpolate.
cat > "$state/env/ap.env" <<EOF
POSTGRES_USER=pacod
POSTGRES_DB=pacod
POSTGRES_PASSWORD=$AP_DB_PASSWORD
GATEWAY_CONSOLE_URL=$(url console)
PACOD_SITE_URL=$(url app)
LOCAL_PACOD_SITE_URL=$(url app)
LOCAL_PACOD_SITE_INDEXING_ENABLED=false
LOCAL_CRAWLER_VERIFY_ENABLED=false
LOCAL_EMBEDDINGS_BACKEND=$EMBEDDINGS_BACKEND
# The frontend's (its compose environment is a fixed list) and the services' without an env_file.
FRONTEND_LOG_LEVEL=$log_level
FRONTEND_LOG_FORMAT=$log_format
APP_LOG_LEVEL=$log_level_upper
APP_LOG_FORMAT=$log_format
# pacod-broker, on compose's side because pacod-ap's compose file names these for ap-api and
# ap-admin-api: the agents' search tool and the console's Broker page read it, ap-admin-api
# announces the offered agents and the MCP server at the agents' site. The token comes from the
# bootstrap (broker.consumer and broker.provider); until then nothing is announced or searched.
BROKER_URL=$broker_url
BROKER_TOKEN=${broker_token:-${BROKER_AP_TOKEN:-}}
BROKER_AGENT_URL=$(url agents)
BROKER_MCP_URL=$(url agents)/mcp
EOF

# The containers' side: the app's own .env.example as the base (every setting it documents, with
# its default), then what the stack changes. In an env file the last occurrence of a name wins.
{
	echo "# Generated by scripts/render-env.sh: ../pacod-ap/pacod-api/.env.example, then the stack's values."
	grep -E '^[A-Z0-9_]+=' ../pacod-ap/pacod-api/.env.example
	cat <<EOF

# ---- pacod-stack ----
POSTGRES_USER=pacod
POSTGRES_DB=pacod
POSTGRES_PASSWORD=$AP_DB_PASSWORD
# The app's mode and its dev tokens: development, with dev tokens, only on a demo stack kept on this
# machine. Anywhere else production: dev tokens refused, and ap-api's CORS kept to the app's origin.
APP_ENV=$([ "$ap_dev" = true ] && echo development || echo production)
AUTH_ALLOW_DEV_TOKENS=$ap_dev
APP_LOG_LEVEL=$log_level_upper
APP_LOG_FORMAT=$log_format
APP_SECRETS_KEY=$APP_SECRETS_KEY
AGENT_PRIMARY_MODEL=$AP_PRIMARY_MODEL
AGENT_CLASSIFIER_MODEL=$AP_CLASSIFIER_MODEL
TAVILY_API_KEY=
LOOP_SCHEDULE_ENABLED=false
LOOP_VERIFICATION_ENABLED=false
SMTP_HOST=$smtp_host
SMTP_PORT=$smtp_port
SMTP_USERNAME=$smtp_user
SMTP_PASSWORD=$smtp_password
SMTP_USE_TLS=$ap_smtp_tls
SMTP_USE_SSL=$ap_smtp_ssl
EMAIL_FROM_ADDRESS=app@$d
APP_PUBLIC_BASE_URL=$(url app)
SESSION_SECRET=$SESSION_SECRET
PACOD_SITE_URL=$(url app)
PACOD_SITE_INDEXING_ENABLED=false
CRAWLER_VERIFY_ENABLED=false
CRAWLER_INGEST_TOKEN=$CRAWLER_INGEST_TOKEN
MCP_SHARED_SECRET=$MCP_SHARED_SECRET
EOF
} > "$state/env/ap.container.env"

# Compose profiles: the app's frontend always; its CPU ingestion on request; kb-levels while kb runs,
# for pacod-kb checkouts from before kb-api ran without it.
profiles=ui
case ",$STACK_PROFILES," in *,ingestion,*) profiles="$profiles,cpu" ;; esac
if [ "$kb_levels" = true ]; then profiles="$profiles,kb-levels"; fi
# pacod-ap's exporters of its pgbouncer and Redis (overlays/exporters.yml), while it runs with the
# monitoring add-on.
if runs ap && addon monitoring; then profiles="$profiles,ap"; fi
# The add-ons that run (STACK_ADDONS, above), and Qdrant while a product that keeps vectors runs.
if addon monitoring; then profiles="$profiles,monitoring"; fi
if addon testing; then profiles="$profiles,gw-testing"; fi
if [ "$gw_mock" = true ]; then profiles="$profiles,gw-mock"; fi
if addon mail-sink; then profiles="$profiles,mail-sink"; fi
if runs ap || runs kb; then profiles="$profiles,qdrant"; fi
# pacod-gw's bridge to pacod-broker, once the bootstrap has made its tokens and its file, and while
# both run (overlays/gw.yml has it depend on pacod-broker).
if runs gw && runs broker && [ -n "${GWB_GW_TOKEN:-}" ] && [ -f "$state/broker/gw-broker.yaml" ]; then
	profiles="$profiles,broker"
fi
# The forwarders for other machines (id-internal-edge, gw-admin-edge), while stack.env names their address.
if [ -n "$id_internal_url" ]; then profiles="$profiles,id-internal"; fi
if [ -n "$gw_admin_url" ]; then profiles="$profiles,gw-admin"; fi
printf '%s\n' "$profiles" > "$state/profiles"
# The profiles whose images are built or pulled (scripts/build.sh, scripts/stale-images.sh): gw-broker's too
# before the bootstrap turns it on, or the first make up would build it beside the running stack.
if runs gw && runs broker; then
	case ",$profiles," in *,broker,*) ;; *) profiles="$profiles,broker" ;; esac
fi
printf '%s\n' "$profiles" > "$state/build-profiles"

# ---- the compose project: compose.yml without the products that do not run ---------------------
# Its include blocks are apart by blank lines, and a block whose path list has overlays/<product>.yml
# of a product that does not run is left out (compose.yml says so); the rest is copied as it is
# (a comment may name another product's overlay). Its paths stay right: the Makefile runs compose
# with pacod-stack as the project directory, which a relative path in a top-level file is read against.
#
# With the published images (make up-hub), overlays/hub/<product>.yml comes right after the stack's
# own overlay: it names them and takes the builds out.
#
# A deployment's overlays (README: Deployments) join the blocks: overlays/<product>.yml of the
# deployment right after the stack's own two in that product's path list (it changes the product's
# services as the stack's overlay does), overlays/platform.yml after the shared layer, and
# overlays/deployment.yml as an include of its own (services of the deployment's own). Their
# paths are absolute; a relative path inside them is read against the first file of their block,
# so they name their own files through ${STACK_CONFIG}.
#
# .state/compose.all.yml has every product, without the deployment's overlays: what make down and make
# clean take down, with the images of the choice (clean IMAGES=1).
printf '%s\n' "$selected" > "$state/products"
overlays=
if [ -n "$deployment" ] && [ -d "$deployment/overlays" ]; then
	for f in "$deployment"/overlays/*.yml; do
		[ -f "$f" ] || continue
		name=$(basename "$f" .yml)
		case " id gw ap exporters cms kb bench broker agg platform deployment " in
			*" $name "*) overlays="$overlays $name" ;;
			*) echo "render-env: $f is no product's overlay (id, gw, ap, exporters, cms, kb, bench, broker, agg)," \
				"platform.yml (the shared layer) or deployment.yml (services of the deployment's own)" >&2; exit 1 ;;
		esac
	done
fi
compose_for() { # compose_for PRODUCTS DEPLOYMENT-OVERLAYS
	awk -v run=" $1 " -v extra=" $2 " -v dir="$deployment/overlays" -v hub="$hub_version" '
	BEGIN { RS = ""; ORS = "\n\n" }
	NR == 1 { print "# Generated by scripts/render-env.sh: compose.yml with the products stack.env runs (STACK_PRODUCTS).\n# Do not edit; edit compose.yml." }
	{
		product = ""
		n = split($0, lines, "\n")
		for (i = 1; i <= n && product == ""; i++) {
			if (lines[i] ~ /^[ \t]*-[ \t]+overlays\/[a-z]+\.yml[ \t]*$/) {
				product = lines[i]
				sub(/^[ \t]*-[ \t]+overlays\//, "", product)
				sub(/\.yml[ \t]*$/, "", product)
			}
		}
		if (product != "" && product != "exporters" && index(run, " " product " ") == 0) next
		out = ""
		for (i = 1; i <= n; i++) {
			line = lines[i]
			if (product != "" && line ~ /^[ \t]*-[ \t]+overlays\/[a-z]+\.yml[ \t]*$/) {
				indent = line
				sub(/-.*/, "", indent)
				if (hub != "" && product != "exporters") line = line "\n" indent "- overlays/hub/" product ".yml"
				if (index(extra, " " product " ")) line = line "\n" indent "- " dir "/" product ".yml"
			} else if (line ~ /^[ \t]*-[ \t]+path:[ \t]+platform\.yml[ \t]*$/ && index(extra, " platform ")) {
				indent = line
				sub(/-.*/, "", indent)
				line = indent "- path:\n" indent "    - platform.yml\n" indent "    - " dir "/platform.yml"
			}
			out = out (i > 1 ? "\n" : "") line
		}
		print out
	}
	END {
		if (index(extra, " deployment ")) {
			print "  # The deployment'"'"'s own services (README: Deployments).\n  - path: " dir "/deployment.yml\n    env_file: [.state/env/stack.env]"
		}
	}
' compose.yml
}
compose_for "$selected" "$overlays" > "$state/compose.yml"
compose_for "id $all_products" "" > "$state/compose.all.yml"

# ---- the bootstrap (pacod-ap's scripts, run by scripts/bootstrap.py) ----------------------------
cat > "$state/env/bootstrap-id.env" <<EOF
PID_BOOTSTRAP_ADMIN_EMAIL=$STACK_ADMIN_EMAIL
PID_BOOTSTRAP_ADMIN_PASSWORD=$admin_password
PACOD_WEB_CLIENT_SECRET=$PACOD_WEB_CLIENT_SECRET
PACOD_API_CLIENT_SECRET=$PACOD_API_CLIENT_SECRET
EOF

cat > "$state/env/providers.env" <<EOF
ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY
OPENAI_API_KEY=$OPENAI_API_KEY
GEMINI_API_KEY=$GEMINI_API_KEY
DEEPSEEK_API_KEY=$DEEPSEEK_API_KEY
GLM_API_KEY=$GLM_API_KEY
AZURE_OPENAI_ENDPOINT=$azure_endpoint
AZURE_OPENAI_DEPLOYMENTS=${AZURE_OPENAI_DEPLOYMENTS:-}
AZURE_OPENAI_API_KEY=${AZURE_OPENAI_API_KEY:-}
EOF

# ---- the deployment's additions (README: Deployments) -------------------------------------------
# The edge's variables for the deployment's own sites (its env/caddy.env; pacod-caddy's env_file).
: > "$state/env/caddy.env"
# env/<name>.env of the deployment, appended to .state/env/<name>.env: the last value of a name
# wins, so the deployment changes any value above. ${NAME} in a value is filled in from the
# rendered stack.env (the secrets, the credentials and every address above), read as compose reads
# it: the rest of the line, one pair of surrounding quotes removed (no shell); a name it lacks is
# taken from stack.env and stack.local.env as the render read them. A name neither holds stops the
# render. Lines starting with # are kept as they are.
if [ -n "$deployment" ] && [ -d "$deployment/env" ]; then
	for src in "$deployment"/env/*.env; do
		[ -f "$src" ] || continue
		name=$(basename "$src" .env)
		case " stack id id.container gw cms kb bench broker agg ap ap.container caddy " in
			*" $name "*) ;;
			*) echo "render-env: $src is not one of the rendered files (stack, id, id.container, gw, cms, kb," \
				"bench, broker, agg, ap, ap.container, caddy)" >&2; exit 1 ;;
		esac
		{
			printf '\n# ---- %s (the deployment'"'"'s, scripts/render-env.sh) ----\n' "$src"
			awk '
				FNR == NR {
					if (match($0, /^[A-Za-z_][A-Za-z0-9_]*=/)) {
						v = substr($0, RLENGTH + 1)
						# The program is in single quotes: a quote in it is written '"'"'.
						if (v ~ /^'"'"'.*'"'"'$/ || v ~ /^".*"$/) v = substr(v, 2, length(v) - 2)
						value[substr($0, 1, RLENGTH - 1)] = v
					}
					next
				}
				/^[ \t]*#/ || !/\$\{/ { print; next }
				{
					line = $0; out = ""
					while (match(line, /\$\{[A-Za-z_][A-Za-z0-9_]*\}/)) {
						name = substr(line, RSTART + 2, RLENGTH - 3)
						if (!(name in value) && (name in ENVIRON)) value[name] = ENVIRON[name]
						if (!(name in value)) { printf "render-env: %s:%d: ${%s} is not set\n", FILENAME, FNR, name > "/dev/stderr"; exit 1 }
						out = out substr(line, 1, RSTART - 1) value[name]
						line = substr(line, RSTART + RLENGTH)
					}
					print out line
				}' "$state/env/stack.env" "$src"
		} >> "$state/env/$name.env" || exit 1
	done
fi

summary="issuer $(url id)"
if [ "$selected" != "id $all_products" ]; then summary="$summary; products: $selected"; fi
if [ "$addons_on" != "$(printf %s "$all_addons" | tr ' ' ,)" ]; then summary="$summary; add-ons: ${addons_on:-none}"; fi
if [ -n "$hub_version" ]; then summary="$summary; images: Docker Hub, $hub_version"; fi
echo "render-env: wrote .state/env/ ($summary)"
