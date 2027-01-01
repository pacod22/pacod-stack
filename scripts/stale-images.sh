#!/bin/sh
# The images whose code has changed since they were built. make up builds only the images that are
# missing (scripts/build.sh --missing) and make start none, so after a pull of a product the
# containers would go on running the code their images were built from, without a word: a new
# feature that is simply not there. An image is stale when the last commit to its build context
# (git, in the checkout the context lies in) is not the commit it was built at. scripts/build.sh
# records that commit in .state/images; for an image it did not build (an older stack, a build by
# other means), a commit to the context newer than the image counts. Uncommitted changes do not.
# A context is often a whole repository, so a commit there names its images even when they hold
# nothing it changed: their rebuild then comes from the build cache, quickly, and records it.
#
#   sh scripts/stale-images.sh check <target>     warn, with the make redeploy that rebuilds them
#   sh scripts/stale-images.sh record <service>   after scripts/build.sh built those services
#
# Changes nothing but .state/images, and never fails the make that runs it.
set -u
cd "$(dirname "$0")/.."
home=$(pwd)
records=.state/images
TOOLS=pacod-stack-tools:dev

# As scripts/build.sh: what it builds is recorded, also a service that starts later.
COMPOSE_PROFILES=$(cat .state/build-profiles 2>/dev/null || cat .state/profiles 2>/dev/null || echo ui)
export COMPOSE_PROFILES
file=.state/compose.yml
[ -f "$file" ] || file=compose.yml

tab=$(printf '\t')
# Every service: its name, its image (compose's own name for one it builds without naming it) and
# its build context ('' for an image that is only pulled or shared), tab-separated. jq runs in the
# tools image: the machine needs only Docker, make and git.
services() {
	docker compose --project-directory . -f "$file" config --format json 2>/dev/null |
		docker run --rm -i --network none --pull never "$TOOLS" jq -r \
			'.name as $p | .services | to_entries[] |
			[.key, (.value.image // ($p + "-" + .key)), (.value.build.context // "")] | @tsv' 2>/dev/null
}

# The last commit to a build context, and its time (UTC, digits only): "<hash> <YYYYmmddHHMMSS>";
# nothing outside a git checkout. Along the first parents: a merge brings a branch's commits in at
# its own time, later than theirs, and without the option git would name the branch's last commit.
last_commit() {
	TZ=UTC git -C "$1" log -1 --first-parent --format='%H %cd' --date=format-local:%Y%m%d%H%M%S -- . 2>/dev/null
}

mode=${1:-}
[ $# -eq 0 ] || shift
# Without the tools image (make up and make build make it) there is nothing to read the
# configuration with: say nothing rather than pull it from a registry.
docker image inspect "$TOOLS" >/dev/null 2>&1 || exit 0
list=$(services) || list=
[ -n "$list" ] || exit 0

case $mode in
record)
	[ $# -gt 0 ] || exit 0
	new=
	seen=
	while IFS=$tab read -r service image ctx; do
		[ -n "$ctx" ] || continue
		case " $* " in *" $service "*) ;; *) continue ;; esac
		# An image two services name is recorded once.
		case " $seen " in *" $image "*) continue ;; esac
		id=$(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null) || continue
		commit=$(last_commit "$ctx")
		[ -n "$commit" ] || continue
		seen="$seen $image"
		new="$new$image $id ${commit% *}
"
	done <<EOF
$list
EOF
	[ -n "$new" ] || exit 0
	{
		# Each image's line once: the new ones replace those recorded before.
		printf '%s' "$new" | awk 'NF { print $1 }' >.state/images.new-names
		if [ -f "$records" ]; then
			awk 'NR == FNR { skip[$1] = 1; next } !($1 in skip)' .state/images.new-names "$records"
		fi
		printf '%s' "$new"
	} >"$records.tmp" && mv "$records.tmp" "$records"
	rm -f .state/images.new-names
	;;
check)
	target=${1:-up}
	stale=
	details=
	seen=
	while IFS=$tab read -r service image ctx; do
		[ -n "$ctx" ] || continue
		case " $seen " in *" $image "*) continue ;; esac
		seen="$seen $image"
		info=$(docker image inspect -f '{{.Id}} {{.Created}}' "$image" 2>/dev/null) || continue
		id=${info%% *}
		created=${info#* }
		commit=$(last_commit "$ctx")
		[ -n "$commit" ] || continue
		hash=${commit% *}
		changed=${commit#* }
		built=$(printf %s "$created" | cut -c1-19 | tr -dc 0-9)
		# The image's last line: a record written before the fix above may hold it twice.
		recorded=$(awk -v i="$image" '$1 == i { r = $2 " " $3 } END { if (r != "") print r }' "$records" 2>/dev/null)
		if [ -n "$recorded" ] && [ "${recorded% *}" = "$id" ]; then
			[ "${recorded#* }" != "$hash" ] || continue
		else
			[ "${#built}" -eq 14 ] && [ "$changed" -gt "$built" ] || continue
		fi
		stale="$stale $image"
		where=$ctx
		case $ctx in "${home%/*}"/*) where=${ctx#"${home%/*}"/} ;; esac
		details="$details  $image: built $(printf %s "$created" | cut -c1-16 | tr T ' ') UTC, $where changed since (commit $(printf %s "$hash" | cut -c1-7))
"
	done <<EOF
$list
EOF
	[ -n "$stale" ] || exit 0
	# Every service that runs a stale image, its builder and the services sharing it.
	again=
	while IFS=$tab read -r service image ctx; do
		case " $stale " in *" $image "*) again="${again:+$again }$service" ;; esac
	done <<EOF
$list
EOF
	echo "$target: these images were built before the last commit to their code, so their containers run it as it was then:"
	printf '%s' "$details"
	echo "$target: rebuild them and recreate their containers: make redeploy S=\"$again\" (or make build, then make up)"
	;;
*)
	echo "usage: sh scripts/stale-images.sh check <target> | record <service>..." >&2
	exit 2
	;;
esac
exit 0
