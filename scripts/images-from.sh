#!/bin/sh
# Where the products' images come from: built here from the checkouts, or the published ones of
# Docker Hub. The choice is .state/images-from, "build" or "hub <version>" (without the file: build).
# scripts/render-env.sh reads it, so every make target runs the images chosen here, the nightly reset
# too. Only this script writes it:
#
#   sh scripts/images-from.sh hub <version>   make up-hub: pulls what is not here
#   sh scripts/images-from.sh build           make up-build: builds every image
#       When that fails, the stack keeps the choice it had. Neither starts anything.
#   sh scripts/images-from.sh note <target> [<the checkout's release>]
#       With published images, names the checkouts whose code is newer than theirs: it does not run.
set -eu
cd "$(dirname "$0")/.."
choice=.state/images-from
now=$(cat "$choice" 2>/dev/null || echo build)

switch() { # switch CHOICE: written, and the compose file made for it
	if [ "$1" = build ]; then rm -f "$choice"; else printf '%s\n' "$1" > "$choice"; fi
	sh scripts/render-env.sh
}
# However it ends before the images are there (a failed pull or build, Ctrl-C): back to what it was.
keep_old() {
	code=$?
	trap - EXIT INT TERM
	switch "$now" > /dev/null || true
	echo "images-from: the images are not all there (above), so nothing was started and the stack keeps its choice: $now" >&2
	[ "$code" != 0 ] || code=1
	exit "$code"
}

# How many commits a checkout has since the one its published images were built from, without those
# that only change documents and workflows; fails when the checkout does not know that commit.
commits_since() { # commits_since REPOSITORY COMMIT
	git -C "../$1" rev-list --count "$2..HEAD" -- . ':(exclude).github' ':(exclude)docs' ':(exclude)*.md' 2>/dev/null
}

case ${1:-} in
hub)
	version=${2:-}
	case $version in
		'' | [!A-Za-z0-9]* | *[!A-Za-z0-9._-]*) echo "images-from: \"$version\" is not a version (HUB_VERSION, e.g. 0.6.0)" >&2; exit 2 ;;
	esac
	trap keep_old EXIT INT TERM
	switch "hub $version"
	echo "images-from: the published images of $version (pacod22 on Docker Hub); pulling those that are not here"
	if ! sh scripts/build.sh --missing; then
		echo "images-from: \"not found\" means that Docker Hub has no $version of an image (https://hub.docker.com/u/pacod22);" \
			"\"toomanyrequests\" that this address has pulled too much in the last hour: docker login, or go on later (what came stays)" >&2
		exit 1
	fi
	trap - EXIT INT TERM
	;;
build)
	trap keep_old EXIT INT TERM
	switch build
	echo "images-from: building every image from the checkouts (an unchanged one comes from the build cache)"
	sh scripts/build.sh
	trap - EXIT INT TERM
	;;
note)
	target=${2:-up}
	case $now in "hub "*) version=${now#hub } ;; *) exit 0 ;; esac
	if [ -n "${3:-}" ] && [ "$3" != "$version" ]; then
		echo "$target: the stack runs the published images of $version; this checkout goes with $3: make up-hub moves it there"
	fi
	images=$(sh scripts/build.sh --published) || exit 0
	[ -n "$images" ] || exit 0
	# shellcheck disable=SC2086 # one word per image
	labels=$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.source"}} {{index .Config.Labels "org.opencontainers.image.revision"}}' \
		$images 2>/dev/null | sort -u) || true
	newer=
	while read -r source commit; do
		repository=${source##*/}
		[ -n "$commit" ] && [ -d "../$repository" ] || continue
		n=$(commits_since "$repository" "$commit") || continue
		[ "${n:-0}" -gt 0 ] || continue
		newer="$newer  ../$repository: $n since $(printf %s "$commit" | cut -c1-7)
"
	done <<END
$labels
END
	[ -n "$newer" ] || exit 0
	echo "$target: the stack runs the published images of $version. These checkouts have newer commits, which do not run:"
	printf '%s' "$newer"
	echo "$target: make up-build runs the checkouts' code"
	;;
*)
	echo "usage: sh scripts/images-from.sh hub <version> | build | note <target> [<release>]" >&2
	exit 2
	;;
esac
