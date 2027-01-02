#!/bin/sh
# Gets the products' images: builds them, or pulls the published ones (make up-hub,
# scripts/images-from.sh), which .state/compose.yml then names without a build.
#
# It builds one service at a time. Compose builds all it is given at once, and
# COMPOSE_PARALLEL_LIMIT does not change that (measured with Compose 5.6: three builds at limit 1
# took as long as one). On a machine that also runs the stack, every image at once runs it out of
# memory, and the kernel kills compose: make then stops with Error 255.
#
#   sh scripts/build.sh                  every service: make build
#   sh scripts/build.sh <service>...     those services: make redeploy
#   sh scripts/build.sh --missing        only images that are not here: make up, which never
#                                        rebuilds an image it finds
#   sh scripts/build.sh --published      builds and pulls nothing: prints the published images that
#                                        the stack runs (none when it builds its own)
#
# With published images the last three pull instead, only what is not here (a version's image never
# changes), and build what is left: a deployment's own services.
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
hub=
case $(cat .state/images-from 2>/dev/null || true) in "hub "*) hub=1 ;; esac
if [ "${1:-}" = --published ]; then
	[ -n "$hub" ] || exit 0
	compose config --images | grep '^pacod22/' | sort -u
	exit
fi

# The published images, and with --missing every other one that is only pulled, before anything
# starts or stops: a start that had to wait for them would leave the products down meanwhile.
if [ -n "$hub" ]; then compose pull --policy missing --ignore-buildable "$@"; fi

# --missing: each service that builds an image, and the image it builds, tab-separated (as
# scripts/stale-images.sh reads them: jq runs in the tools image, which make up makes first). Only
# a builder's own image counts: an image that is only pulled (postgres) is not one to build for the
# services that depend on it, and gw-load-mock runs the image gw-mock builds, so gw-mock builds it
# whichever of the two comes first (the order of services that do not depend on each other changes
# from one call to the next).
TOOLS=pacod-stack-tools:dev
if [ -n "$missing$hub" ]; then
	docker image inspect "$TOOLS" >/dev/null 2>&1 || { echo "build.sh: no $TOOLS (make tools)" >&2; exit 1; }
	own=$(compose config --format json | docker run --rm -i --network none --pull never "$TOOLS" jq -r \
		'.name as $p | .services | to_entries[] | select(.value.build) |
		[.key, (.value.image // ($p + "-" + .key))] | @tsv')
fi
built=
for service in ${*:-$(compose config --services)}; do
	if [ -n "$missing$hub" ]; then
		image=$(printf '%s\n' "$own" | awk -F '\t' -v s="$service" '$1 == s { print $2 }')
		[ -n "$image" ] || continue
		if [ -n "$missing" ] && docker image inspect "$image" >/dev/null 2>&1; then continue; fi
	fi
	compose build "$service"
	built="$built $service"
done
[ -z "$built" ] || sh scripts/stale-images.sh record $built
