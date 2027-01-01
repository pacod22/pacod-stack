#!/bin/sh
# make migrate: a checkout that ran as pacod-demo (demo.env, the compose project pacod-demo) carried
# over to pacod-stack, once. Safe to run again: whatever is already carried over is left as it is.
#
#   1. The configuration: demo.env and demo.local.env become stack.env and stack.local.env, and
#      their DEMO_* names STACK_* (pacod-cms's own DEMO_WEBSITES and DEMO_*_HOSTS stay); the same
#      names in .state's own files (secrets.env, bootstrap.env). The rest of .state is rendered again.
#   2. The old project's containers are stopped and removed, with the old scheduler: the services
#      keep their container names, so the new project cannot start beside them. Their data stays.
#   3. Every volume of the old project (pacod-demo_<name>, and the baseline pacod-demo-baseline) is
#      copied to the new project's (pacod-stack_<name>, pacod-stack-baseline), with the labels
#      compose gives its own. Not the old models' volume, pacod-demo_pacod-hf-cache: the external
#      pacod-hf-cache replaced it (make network copies from it once). A volume that exists already
#      is not copied over.
#   4. The images named after the old project (pacod-demo-*) are tagged with the new name too, so
#      that make up does not build them again.
#
# The old volumes and images are kept: once make up and make verify pass, the last lines say how
# to remove them.
set -eu
cd "$(dirname "$0")/.."

OLD=pacod-demo
NEW=pacod-stack

say() { echo "migrate: $*"; }

# ---- 1. the configuration --------------------------------------------------------------------
rename_names() {
	perl -pi -e 's/\bDEMO_(?!(?:WEBSITES|HOSTS|MINIMAL_HOSTS|SPACE_HOSTS)\b)/STACK_/g' "$1"
}
for pair in demo.env:stack.env demo.local.env:stack.local.env; do
	from=${pair%%:*} to=${pair#*:}
	[ -f "$from" ] || continue
	if [ -f "$to" ]; then
		say "$from and $to both exist: kept $to, left $from as it is (remove it once $to is right)"
		continue
	fi
	mv "$from" "$to"
	rename_names "$to"
	say "$from is now $to (DEMO_* is STACK_*)"
done
for f in .state/secrets.env .state/bootstrap.env; do
	if [ -f "$f" ] && grep -q DEMO_ "$f"; then rename_names "$f"; say "$f: DEMO_* is STACK_*"; fi
done
# The rest of .state (env/, compose.yml) is rendered from stack.env again by every make.

# ---- 2.-4. Docker ----------------------------------------------------------------------------
if ! docker info >/dev/null 2>&1; then
	say "Docker is not running: the configuration is carried over, the containers and volumes are not."
	say "Start Docker and run make migrate again before make up."
	exit 0
fi

if docker inspect "$OLD-reset" >/dev/null 2>&1; then
	docker rm -f "$OLD-reset" >/dev/null
	say "removed the old scheduler $OLD-reset"
fi
ids=$(docker ps -aq --filter "label=com.docker.compose.project=$OLD")
if [ -n "$ids" ]; then
	say "stopping and removing the $OLD project's containers (the data stays)"
	docker stop $ids >/dev/null && docker rm $ids >/dev/null
fi
nets=$(docker network ls -q --filter "label=com.docker.compose.project=$OLD")
[ -z "$nets" ] || docker network rm $nets >/dev/null 2>&1 || true

copied=
for vol in $(docker volume ls -q --filter "label=com.docker.compose.project=$OLD"); do
	case $vol in
		"${OLD}_pacod-hf-cache")
			# Copied into pacod-hf-cache once (make network); only that one is used now.
			docker volume inspect pacod-hf-cache >/dev/null 2>&1 && copied="$copied $vol"
			continue ;;
		"$OLD"_* | "$OLD"-*) ;;
		*) continue ;;
	esac
	new=$NEW${vol#"$OLD"}
	if docker volume inspect "$new" >/dev/null 2>&1; then
		say "$new exists already: not copied from $vol"
		copied="$copied $vol"
		continue
	fi
	set -- --label "com.docker.compose.project=$NEW"
	short=$(docker volume inspect -f '{{index .Labels "com.docker.compose.volume"}}' "$vol")
	[ -z "$short" ] || set -- "$@" --label "com.docker.compose.volume=$short"
	version=$(docker volume inspect -f '{{index .Labels "com.docker.compose.version"}}' "$vol")
	[ -z "$version" ] || set -- "$@" --label "com.docker.compose.version=$version"
	say "copying $vol to $new"
	docker volume create "$@" "$new" >/dev/null
	docker run --rm --network none -v "$vol:/from:ro" -v "$new:/to" alpine:3.20@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc cp -a /from/. /to/ ||
		{ docker volume rm "$new" >/dev/null; say "the copy of $vol failed; run make migrate again" >&2; exit 1; }
	copied="$copied $vol"
done
# The baseline names each volume it holds (scripts/baseline.sh): its copies of the old ones become
# the new ones', or a reset would restore into the old volumes and leave the stack as it is.
if docker volume inspect "$NEW-baseline" >/dev/null 2>&1; then
	docker run --rm --network none -v "$NEW-baseline:/baseline" -e OLD="$OLD" -e NEW="$NEW" alpine:3.20@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc sh -euc '
		c=/baseline/current
		[ -d "$c" ] || exit 0
		for f in "$c/${OLD}"_*.tar.zst; do
			[ -e "$f" ] || continue
			mv "$f" "$c/${NEW}_${f##*/"${OLD}"_}"
		done
		[ ! -f "$c/volumes" ] || sed -i "s/^${OLD}_/${NEW}_/" "$c/volumes"'
	say "the baseline in $NEW-baseline names the $NEW volumes"
fi

tagged=
for image in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep "^$OLD-" || true); do
	docker tag "$image" "$NEW${image#"$OLD"}"
	tagged="$tagged $image"
done
[ -z "$tagged" ] || say "tagged as $NEW-*:$tagged"

say "done: make up, then make verify."
if [ -n "$copied" ] || [ -n "$tagged" ]; then
	say "once they pass, the old copies can go:"
	[ -z "$copied" ] || echo "  docker volume rm$copied"
	[ -z "$tagged" ] || echo "  docker image rm$tagged"
fi
