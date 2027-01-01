#!/bin/sh
# `make verify`: checks that the full stack runs as one platform. The Docker-level checks run
# here (one instance of every shared component, one published port, the listeners kept on
# pacod-admin-net); the rest runs on pacod-net and pacod-admin-net in the tools image
# (scripts/verify.py). Exits 1 when any check fails.
#
# Only the products that run are checked (stack.env's STACK_PRODUCTS, render-env.sh's .state/products).
set -u
cd "$(dirname "$0")/.."
fails=0
report() { printf '  %s  %s%s\n' "$1" "$2" "${3:+  $3}"; [ "$1" = FAIL ] && fails=$((fails + 1)); return 0; }
# Whether a product runs; every one without .state/products.
runs() { [ ! -f .state/products ] || grep -qw "$1" .state/products; }
# Its arguments when the product runs: `$(when gw pacod-gw)`.
when() { p=$1; shift; if runs "$p"; then echo "$@"; fi; }
# A value of the rendered stack.env.
setting() { sed -n "s/^$1=//p" .state/env/stack.env 2>/dev/null | tail -n 1 | tr -d "'"; }
# Whether a compose profile is on (render-env.sh's .state/profiles): the add-ons that run (stack.env's
# STACK_ADDONS) and Qdrant. A state rendered before the add-ons has every one on.
profile() {
	[ -n "$(setting STACK_ADDONS)" ] && [ -f .state/profiles ] || return 0
	case ",$(cat .state/profiles)," in *,"$1",*) ;; *) return 1 ;; esac
}
# Its arguments when the profile is on, or when it is off: `$(with monitoring pacod-grafana)`.
with() { p=$1; shift; if profile "$p"; then echo "$@"; fi; }
without() { p=$1; shift; if ! profile "$p"; then echo "$@"; fi; }
# The forwarders for applications on other machines that are on (render-env.sh's profiles).
edges=
if grep -q 'id-internal' .state/profiles 2>/dev/null; then edges="$edges id-internal-edge"; fi
if grep -q 'gw-admin' .state/profiles 2>/dev/null; then edges="$edges gw-admin-edge"; fi

echo "single instances (docker)"
for name in pacod-caddy pacod-postgres $(with qdrant pacod-qdrant) $(when ap pacod-embeddings) pacod-id \
	$(when gw pacod-gw $(with gw-mock gw-mock)) $(with mail-sink pacod-mailpit) \
	$(with monitoring pacod-prometheus pacod-alertmanager pacod-grafana pacod-otel) $edges; do
	n=$(docker ps --filter "name=^${name}$" --filter status=running -q | wc -l | tr -d ' ')
	if [ "$n" = 1 ]; then report PASS "$name" "1 running"; else report FAIL "$name" "$n running"; fi
done

# What STACK_ADDONS leaves out (and Qdrant without a product that keeps vectors) does not run.
off=$(echo $(without qdrant pacod-qdrant) $(without gw-mock gw-mock) $(without gw-testing gw-tester gw-load-agent gw-load-mock) \
	$(without mail-sink pacod-mailpit) $(without monitoring pacod-prometheus pacod-alertmanager pacod-grafana pacod-otel \
	pacod-postgres-exporter pacod-node-exporter pacod-cadvisor ap-pgbouncer-exporter ap-redis-exporter))
if [ -n "$off" ]; then
	running=
	for name in $off; do
		if [ -n "$(docker ps --filter "name=^${name}$" -q)" ]; then running="$running $name"; fi
	done
	if [ -z "$running" ]; then
		report PASS "what is left out does not run" "add-ons: $(setting STACK_ADDONS)"
	else
		report FAIL "what is left out does not run" "running:$running (make up removes them)"
	fi
fi

# No second edge, database server, vector store or monitoring stack in the stack (a forwarder for
# other machines is a Caddy too, and checked below); none of those left out (above).
for pair in caddy=1 postgres=1 prom/prometheus=$(with monitoring 1) grafana/grafana=$(with monitoring 1) \
	qdrant/qdrant=$(with qdrant 1); do
	image=${pair%=*}
	[ -n "${pair##*=}" ] || continue
	n=$(docker ps --filter label=com.docker.compose.project=pacod-stack --format '{{.Image}} {{.Names}}' |
		awk -v i="$image" 'index($1, i) == 1 && $2 !~ /exporter|db-init|-edge$/' | wc -l | tr -d ' ')
	if [ "$n" = 1 ]; then report PASS "one $image container"; else report FAIL "one $image container" "$n running"; fi
done

published=$(docker ps --filter label=com.docker.compose.project=pacod-stack --format '{{.Names}} {{.Ports}}' | grep -- '->' | awk '{print $1}' | sort | tr '\n' ' ')
want=$(printf '%s\n' pacod-caddy $edges | sort | tr '\n' ' ')
if [ "$published" = "$want" ]; then
	report PASS "only $(echo $want | sed 's/ /, /g') publish ports"
else
	report FAIL "only $(echo $want | sed 's/ /, /g') publish ports" "published by: $published"
fi

# pacod-id runs the configuration render-env.sh made (the stack's, with the clients of id-apps/):
# its label is that file's checksum, which compose recreates it for.
want=$(sed -n 's/^STACK_ID_CONFIG_SUM=//p' .state/env/id.env 2>/dev/null)
got=$(docker inspect -f '{{index .Config.Labels "io.pacod.stack.id-config"}}' pacod-id 2>/dev/null)
apps=$(ls -d id-apps/*/ 2>/dev/null | sed 's#^id-apps/##; s#/$##' | tr '\n' ' ')
if [ -n "$want" ] && [ "$want" = "$got" ]; then
	report PASS "pacod-id runs its rendered configuration" "${apps:+with the clients of id-apps/: $apps}"
else
	report FAIL "pacod-id runs its rendered configuration" "make up recreates it with the current one"
fi

stopped=$(docker ps -a --filter label=com.docker.compose.project=pacod-stack --filter status=exited \
	--format '{{.Names}}' | grep -v -E '^(gw-preflight|pacod-db-init|ap-volumes|kb-volumes)$' | tr '\n' ' ')
if [ -z "$stopped" ]; then report PASS "no service has stopped"; else report FAIL "no service has stopped" "$stopped"; fi

echo "pacod-admin-net (docker)"
# The listeners only servers reach: on pacod-admin-net, bound to aliases that exist there alone.
if [ "$(docker network inspect -f '{{.Internal}}' pacod-admin-net 2>/dev/null)" = true ]; then
	report PASS "pacod-admin-net is internal"
else
	report FAIL "pacod-admin-net is internal" "missing or with a route out"
fi
expected=" pacod-id pacod-gw gw-console gw-analytics gw-tester ap-frontend ap-api ap-admin-api cms-studio kb-ui kb-api bench-api bench-ui pacod-broker broker-console gw-broker pacod-aggregator agg-scraper agg-console "
for e in $edges; do expected="$expected$e "; done
# A deployment's own service that calls them declares it, with a label in its overlay.
expected="$expected$(docker ps --filter label=com.docker.compose.project=pacod-stack \
	--filter label=io.pacod.stack.admin-net --format '{{.Names}}' | tr '\n' ' ')"
others=
for c in $(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' pacod-admin-net 2>/dev/null); do
	case "$expected" in *" $c "*) ;; *) others="$others$c " ;; esac
done
if [ -z "$others" ]; then report PASS "only the listeners and their callers join it"; else report FAIL "only the listeners and their callers join it" "also: $others"; fi
# What a page runs in reaches nothing but the scraper's egress proxy.
if runs agg; then
	browser_nets=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}' agg-browser 2>/dev/null)
	case "$browser_nets" in
		*agg-browser-net\ ) if [ "$(echo "$browser_nets" | wc -w)" -eq 1 ]; then report PASS "agg-browser is on agg-browser-net alone"; else report FAIL "agg-browser is on agg-browser-net alone" "$browser_nets"; fi ;;
		*) report FAIL "agg-browser is on agg-browser-net alone" "${browser_nets:-not running}" ;;
	esac
fi
probe() { docker run --rm --network "$1" busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5 wget -q -T 3 -O /dev/null "$2" >/dev/null 2>&1; }
# A listener that does not run would pass the first loop for nothing: only those that run.
for target in $(when gw http://pacod-gw:8081/readyz) http://pacod-id:8071/oidc/jwks $(when bench http://bench-api:8190/api/v1/healthz) \
	$(when broker http://pacod-broker:8061/healthz) $(when agg http://pacod-aggregator:8151/healthz); do
	if probe pacod-net "$target"; then report FAIL "$target refused on pacod-net" "it answered"; else report PASS "$target refused on pacod-net"; fi
done
for target in $(when gw http://pacod-gw-admin:8081/readyz) http://pacod-id-internal:8071/oidc/jwks $(when bench http://bench-api-internal:8190/api/v1/healthz) \
	$(when broker http://pacod-broker-admin:8061/healthz) $(when agg http://pacod-aggregator-admin:8151/healthz); do
	if probe pacod-admin-net "$target"; then report PASS "$target answers on pacod-admin-net"; else report FAIL "$target answers on pacod-admin-net"; fi
done

# The forwarders for applications on other machines: published on their address alone, on
# pacod-admin-net and their own network alone, and closed to the stack's containers (their
# allow-list goes by the address a connection comes from).
for e in $edges; do
	case $e in
		id-internal-edge) pre=STACK_ID_INTERNAL path=/oidc/jwks ;;
		gw-admin-edge) pre=STACK_GW_ADMIN path=/readyz ;;
	esac
	echo "$e (docker)"
	at="$(setting "${pre}_PUBLISH"):$(setting "${pre}_PORT")"
	got=$(docker port "$e" 8080/tcp 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
	if [ "$got" = "$at" ]; then report PASS "published on $at alone"; else report FAIL "published on $at alone" "${got:-not published}"; fi
	nets=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}' "$e" 2>/dev/null)
	if [ "$nets" = "pacod-admin-net pacod-stack_internal-edge-net " ]; then
		report PASS "on pacod-admin-net and internal-edge-net alone"
	else
		report FAIL "on pacod-admin-net and internal-edge-net alone" "${nets:-not running}"
	fi
	status=$(docker run --rm --network pacod-net busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5 wget -S -q -T 3 -O /dev/null "http://$at$path" 2>&1 |
		sed -n 's/^ *HTTP\/[0-9.]* \([0-9]*\).*/\1/p' | head -n 1)
	if [ "$status" != 200 ]; then
		report PASS "refuses the stack's containers" "${status:-no answer}"
	elif docker info --format '{{.OperatingSystem}}' 2>/dev/null | grep -q 'Docker Desktop'; then
		report WARN "refuses the stack's containers" "they got 200: Docker Desktop gives every client one address, so ${pre}_ALLOW_CIDRS admits them; the address and the firewall keep the rest out"
	else
		report FAIL "refuses the stack's containers" "they got 200: ${pre}_ALLOW_CIDRS admits them"
	fi
done

unhealthy=$(docker ps --filter label=com.docker.compose.project=pacod-stack --filter health=unhealthy --format '{{.Names}}' | tr '\n' ' ')
if [ -z "$unhealthy" ]; then report PASS "no container is unhealthy"; else report FAIL "no container is unhealthy" "$unhealthy"; fi

docker run --rm --network pacod-net --network pacod-admin-net \
	-v "$PWD/scripts:/work/scripts:ro" -v "$PWD/.state:/state:ro" \
	-v "$PWD/../pacod-ap:/src/pacod-ap:ro" \
	--env-file .state/env/stack.env \
	pacod-stack-tools:dev python3 -I /work/scripts/verify.py "$@" || fails=$((fails + 1))

[ "$fails" -eq 0 ] || { echo "verify: FAILED"; exit 1; }
echo "verify: OK"
