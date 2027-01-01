#!/bin/sh
# Builds the stack's images, one service at a time. Compose builds all it is given at once, and
# COMPOSE_PARALLEL_LIMIT does not change that (measured with Compose 5.6: three builds at limit 1
# took as long as one). On a machine that also runs the stack, every image at once runs it out of
# memory, and the kernel kills compose: make then stops with Error 255.
#
#   sh scripts/build.sh                  every service: make build
#   sh scripts/build.sh <service>...     those services: make redeploy
#   sh scripts/build.sh --missing        only images that are not here: make up, which never
#                                        rebuilds an image it finds
#
# Only the products that run (stack.env's STACK_PRODUCTS): the Makefile's COMPOSE, with the profiles
# of .state/build-profiles (render-env.sh), which has one that starts later. Each image built
# is recorded with the commit of its code (scripts/stale-images.sh, which make up and make start ask
# about the images they find).
set -eu
cd "$(dirname "$0")/.."

COMPOSE_PROFILES=$(cat .state/build-profiles 2>/dev/null || cat .state/profiles 2>/dev/null || echo ui)
export COMPOSE_PROFILES
file=.state/compose.yml
[ -f "$file" ] || file=compose.yml
compose() { docker compose --project-directory . -f "$file" "$@"; }

missing=
if [ "${1:-}" = --missing ]; then
	missing=1
	shift
fi

# --missing: each service that builds an image, and the image it builds, tab-separated (as
# scripts/stale-images.sh reads them: jq runs in the tools image, which make up makes first). Only
# a builder's own image counts: an image that is only pulled (postgres) is not one to build for the
# services that depend on it, and gw-load-mock runs the image gw-mock builds, so gw-mock builds it
# whichever of the two comes first (the order of services that do not depend on each other changes
# from one call to the next).
TOOLS=pacod-stack-tools:dev
if [ -n "$missing" ]; then
	docker image inspect "$TOOLS" >/dev/null 2>&1 || { echo "build.sh --missing: no $TOOLS (make tools)" >&2; exit 1; }
	own=$(compose config --format json | docker run --rm -i --network none --pull never "$TOOLS" jq -r \
		'.name as $p | .services | to_entries[] | select(.value.build) |
		[.key, (.value.image // ($p + "-" + .key))] | @tsv')
fi
built=
for service in ${*:-$(compose config --services)}; do
	if [ -n "$missing" ]; then
		image=$(printf '%s\n' "$own" | awk -F '\t' -v s="$service" '$1 == s { print $2 }')
		[ -n "$image" ] || continue
		if docker image inspect "$image" >/dev/null 2>&1; then continue; fi
	fi
	compose build "$service"
	built="$built $service"
done
[ -z "$built" ] || sh scripts/stale-images.sh record $built
