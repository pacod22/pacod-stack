#!/bin/sh
# The stack's data, copied while it runs, and put back into a new stack (README: Backups):
#
#   sh scripts/backup.sh save DIR [KEEP]   a backup in DIR/<UTC time>/; with KEEP, only the newest
#                                          KEEP backups in DIR stay
#   sh scripts/backup.sh test BACKUP       each part restored into throwaway containers and counted
#   sh scripts/backup.sh restore BACKUP    into this stack before its first start (FORCE=1: over the
#                                          data it holds)
#
# A backup holds:
#   postgres/<db>.dump, .counts   pg_dump -Fc of each database with tables; its rows per table
#   clickhouse/<db>.zip, .counts  the gateway's analytics (usage, costs, tool calls): ClickHouse's BACKUP
#   qdrant/<collection>.snapshot  every Qdrant collection (the products' vectors)
#   mongo.archive.gz, mongo.counts  pacod-cms's MongoDB, when the CMS runs
#   volumes/<volume>.tar.zst      every other data volume of the stack, a deployment's own volumes
#                                 (the volumes its overlays declare external), the CMS's files
#   state/                        the bootstrap's credentials (.state/bootstrap.env, .state/broker/)
#   manifest.txt, SHA256SUMS
#
# Not in it, on purpose: .state/secrets.env, which holds the keys that seal what the databases keep
# (pacod-id's and the gateway's KEKs), the peppers and the passwords, and the deployment's
# stack.local.env and certs/. Together with a backup they open every stored credential; apart,
# neither does. Keep a copy of them elsewhere: the manifest names each secret's fingerprint, and a
# restore refuses a stack whose secrets differ (make init SECRETS_FROM=<that copy> first).
# Not in it either: caches and sessions (Redis, Valkey; kb-ui-data, the Python kb-ui's sessions,
# until it is removed), the models, metrics, logs, the edge's own data and the gateway's spool.
#
# Each part is consistent in itself. They are taken one after another while the stack runs, so
# what is written meanwhile may be in one part and not in another: pacod-kb's vectors can then lack
# a document its database has (pacod-kb's runbook: rebuild the index). A PostgreSQL dump's counts
# are its own; ClickHouse's and Qdrant's are taken just after their copy.
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)
state=$root/.state
umask 077

PROJECT=pacod-stack
TOOLS=pacod-stack-tools:dev
# tar, zstd and coreutils (make reset-image)
ARCHIVER=pacod-stack-reset:dev
OWNER="$(id -u):$(id -g)"
# The services that hold a database the backup dumps, and the stores it does not copy.
DATA_SERVICES="pacod-postgres gw-clickhouse pacod-qdrant cms-mongo"
TEST=pacod-backup-test

say() { echo "backup: $*"; }
warn() { echo "backup: $*" >&2; }
die() { echo "backup: $*" >&2; exit 1; }

compose() {
	COMPOSE_PROFILES=$(cat "$state/profiles" 2>/dev/null || echo ui) \
		docker compose --project-directory . -f "$state/compose.yml" "$@"
}

running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
runs() { [ ! -f "$state/products" ] || grep -qw "$1" "$state/products"; }
image_of() { docker inspect -f '{{.Config.Image}}' "$1"; }
field() { sed -n "s/^$1: //p" "$2/manifest.txt"; }

# Whether a volume holds what the stack keeps, rather than a cache, sessions, metrics or a database
# that is dumped instead (the volumes of $DATA_SERVICES).
kept() {
	case $1 in
		pacod-stack-baseline | *-hf-cache | *-model-cache | *-logs | "${PROJECT}_pacod-caddy-"* | \
			"${PROJECT}_pacod-prometheus-data" | "${PROJECT}_pacod-grafana-data" | \
			"${PROJECT}_pacod-alertmanager-data" | "${PROJECT}_ap-redis-data" | "${PROJECT}_gw-valkey"* | \
			"${PROJECT}_kb-ui-data" | "${PROJECT}_gw-spool") return 1 ;;
	esac
	! echo " $dumped " | grep -q " $1 "
}

# ---- PostgreSQL ---------------------------------------------------------------------------------

pg_q() { # CONTAINER DB SQL
	docker exec "$1" sh -c 'psql -U "${POSTGRES_USER:-postgres}" -d "$1" -v ON_ERROR_STOP=1 -Atqc "$2"' sh "$2" "$3"
}

# A dump's rows per table, from the dump itself: in COPY's text format one line is one row.
pg_dump_counts() { # CONTAINER < DUMP
	docker exec -i "$1" sh -c 'pg_restore -f - --data-only | awk '\''
		/^COPY / { t = $2; n = 0; on = 1; next }
		on && /^\\\.$/ { print t, n; on = 0; next }
		on { n++ }'\'''
}

pg_live_counts() { # CONTAINER DB: the rows per table, named as pg_dump names them
	pg_q "$1" "$2" "SELECT format('%s.%s %s', quote_ident(schemaname), quote_ident(relname),
		(xpath('/row/n/text()', query_to_xml(format('SELECT count(*) AS n FROM %I.%I', schemaname, relname),
		false, true, '')))[1]::text) FROM pg_stat_user_tables ORDER BY 1"
}

# The objects are made as the database's owner, as pacod-gw's own restore does: in the stack each
# database belongs to its product's role, every object in it too, and nothing is granted to others.
# pacod-db-init makes some products' tables before they first start (kb's): --clean takes those
# out first, and the backup's take their place.
pg_restore_db() { # CONTAINER DB OWNER DUMP
	docker exec -i "$1" sh -c 'pg_restore -U "${POSTGRES_USER:-postgres}" -d "$1" --no-owner --no-acl --role="$2" \
		--clean --if-exists --exit-on-error' sh "$2" "$3" < "$4"
}

# The restored rows against the dump's: prints each table that differs.
pg_compare() { # CONTAINER DB COUNTS
	pg_live_counts "$1" "$2" | awk 'NR == FNR { have[$1] = $2; next }
		!($1 in have) { print "  " $1 ": missing"; next }
		have[$1] != $2 { print "  " $1 ": " have[$1] " rows, the backup has " $2 }' - "$3"
}

save_pg() {
	mkdir -p "$dir/postgres"
	say "PostgreSQL $(pg_q pacod-postgres postgres 'SHOW server_version')"
	echo "image-postgres: $(image_of pacod-postgres)" >> "$manifest"
	for db in $(pg_q pacod-postgres postgres "SELECT datname FROM pg_database WHERE NOT datistemplate AND
			datname <> 'postgres' ORDER BY 1"); do
		[ "$(pg_q pacod-postgres "$db" 'SELECT count(*) FROM pg_stat_user_tables')" -gt 0 ] || continue
		owner=$(pg_q pacod-postgres postgres "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '$db'")
		docker exec pacod-postgres sh -c 'pg_dump -U "${POSTGRES_USER:-postgres}" -Fc -d "$1"' sh "$db" > "$dir/postgres/$db.dump"
		pg_dump_counts pacod-postgres < "$dir/postgres/$db.dump" > "$dir/postgres/$db.counts" ||
			die "pg_restore cannot read the dump of $db"
		echo "postgres-db: $db $owner" >> "$manifest"
		say "  $db: $(wc -l < "$dir/postgres/$db.counts" | tr -d ' ') tables, $(awk '{ n += $2 } END { print n + 0 }' \
			"$dir/postgres/$db.counts") rows"
	done
}

# ---- ClickHouse ---------------------------------------------------------------------------------

ch_q() { # CONTAINER SQL
	docker exec "$1" sh -c 'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" -q "$1"' sh "$2"
}

# Rows per table as a query sees them. Most of pacod-gw's tables are ReplacingMergeTree: a background
# merge drops the rows a later one replaced whenever it runs, in a restored copy too, so the stored
# rows of the same data differ from one hour to the next. Those tables are counted with FINAL, which
# a plain MergeTree refuses: it replaces nothing.
ch_counts() { # CONTAINER DB
	ch_q "$1" "SELECT name, engine FROM system.tables WHERE database = '$2' AND total_rows IS NOT NULL ORDER BY name" |
		while IFS=$(printf '\t') read -r table engine; do
			case $engine in *Replacing* | *Collapsing* | *Summing* | *Aggregating*) final=FINAL ;; *) final= ;; esac
			echo "$table $(ch_q "$1" "SELECT count() FROM \`$2\`.\`$table\` $final")"
		done
}

# BACKUP and RESTORE write to and read from /var/lib/clickhouse/backups (pacod-gw's clickhouse
# configuration allows it; the test's container gets the same setting).
ch_restore_db() { # CONTAINER DB ZIP
	zip=restore-$$.zip
	docker exec -i --user clickhouse "$1" sh -c 'mkdir -p /var/lib/clickhouse/backups && cat > "/var/lib/clickhouse/backups/$1"' \
		sh "$zip" < "$3"
	ch_q "$1" "DROP DATABASE IF EXISTS \`$2\` SYNC"
	ch_q "$1" "RESTORE DATABASE \`$2\` FROM File('$zip')" > /dev/null
	docker exec --user clickhouse "$1" rm -f "/var/lib/clickhouse/backups/$zip"
}

ch_compare() { # CONTAINER DB COUNTS
	ch_counts "$1" "$2" | awk 'NR == FNR { have[$1] = $2; next }
		!($1 in have) { print "  " $1 ": missing"; next }
		have[$1] != $2 { print "  " $1 ": " have[$1] " rows, the backup has " $2 }' - "$3"
}

save_ch() {
	db=$(docker exec gw-clickhouse sh -c 'echo "$CLICKHOUSE_DB"')
	[ "$(ch_q gw-clickhouse "SELECT count() FROM system.databases WHERE name = '$db'")" = 1 ] || {
		warn "ClickHouse has no database $db yet: nothing to copy there"
		return 0
	}
	mkdir -p "$dir/clickhouse"
	zip=stack-backup-$stamp.zip
	ch_q gw-clickhouse "BACKUP DATABASE \`$db\` TO File('$zip')" > /dev/null
	docker exec --user clickhouse gw-clickhouse cat "/var/lib/clickhouse/backups/$zip" > "$dir/clickhouse/$db.zip"
	docker exec --user clickhouse gw-clickhouse rm -f "/var/lib/clickhouse/backups/$zip"
	[ -s "$dir/clickhouse/$db.zip" ] || die "ClickHouse's backup of $db is empty"
	ch_counts gw-clickhouse "$db" > "$dir/clickhouse/$db.counts"
	{
		echo "image-clickhouse: $(image_of gw-clickhouse)"
		echo "clickhouse-db: $db"
	} >> "$manifest"
	say "ClickHouse $(ch_q gw-clickhouse 'SELECT version()'): $db, $(awk '{ n += $2 } END { print n + 0 }' \
		"$dir/clickhouse/$db.counts") rows"
}

# ---- Qdrant -------------------------------------------------------------------------------------

# curl and jq in the tools image, on NETWORK, with the backup at /b and Qdrant's address in $Q.
qdrant() { # NETWORK HOST SCRIPT
	docker run --rm --network "$1" --user "$OWNER" -v "$dir:/b" -e Q="http://$2:6333" "$TOOLS" sh -euc "$3"
}

save_qdrant() {
	mkdir -p "$dir/qdrant"
	echo "image-qdrant: $(image_of pacod-qdrant)" >> "$manifest"
	# A snapshot is made in Qdrant, fetched, and removed there again.
	qdrant pacod-net pacod-qdrant '
		for c in $(curl -fsS "$Q/collections" | jq -r ".result.collections[].name" | sort); do
			name=$(curl -fsS -X POST "$Q/collections/$c/snapshots?wait=true" | jq -r .result.name)
			curl -fsS -o "/b/qdrant/$c.snapshot" "$Q/collections/$c/snapshots/$name"
			curl -fsS -X DELETE "$Q/collections/$c/snapshots/$name?wait=true" > /dev/null
			echo "qdrant-collection: $c $(curl -fsS "$Q/collections/$c" | jq -r .result.points_count)"
		done' >> "$manifest"
	say "Qdrant: $(grep -c '^qdrant-collection: ' "$manifest" || true) collections"
}

qdrant_restore() { # NETWORK HOST: every snapshot of the backup, over what is there
	qdrant "$1" "$2" '
		for f in /b/qdrant/*.snapshot; do
			c=$(basename "$f" .snapshot)
			curl -fsS -X POST "$Q/collections/$c/snapshots/upload?priority=snapshot&wait=true" \
				-F "snapshot=@$f" > /dev/null
		done'
}

qdrant_compare() { # NETWORK HOST
	qdrant "$1" "$2" '
		for c in $(curl -fsS "$Q/collections" | jq -r ".result.collections[].name"); do
			echo "$c $(curl -fsS "$Q/collections/$c" | jq -r .result.points_count)"
		done' | awk 'NR == FNR { have[$1] = $2; next }
		!($1 in have) { print "  " $1 ": missing"; next }
		have[$1] != $2 { print "  " $1 ": " have[$1] " points, the backup has " $2 }' - "$3"
}

# ---- MongoDB (pacod-cms) ------------------------------------------------------------------------

mongo_sh() { # CONTAINER COMMAND...: a shell in the container with the root user's options in $AUTH
	c=$1
	shift
	docker exec -i "$c" sh -c 'AUTH="-u $MONGO_INITDB_ROOT_USERNAME -p $MONGO_INITDB_ROOT_PASSWORD --authenticationDatabase admin"; '"$*"
}

mongo_counts() { # CONTAINER: the documents per database.collection
	mongo_sh "$1" 'mongosh --quiet $AUTH --eval "db.adminCommand({listDatabases: 1}).databases
		.map(d => d.name).filter(n => ![\"admin\", \"config\", \"local\"].includes(n)).sort()
		.forEach(n => db.getSiblingDB(n).getCollectionNames().sort().forEach(c =>
			print(n + \".\" + c + \" \" + db.getSiblingDB(n).getCollection(c).countDocuments({}))))"'
}

save_mongo() {
	mongo_sh cms-mongo 'mongodump --quiet $AUTH --archive --gzip' > "$dir/mongo.archive.gz"
	mongo_counts cms-mongo > "$dir/mongo.counts"
	echo "image-mongo: $(image_of cms-mongo)" >> "$manifest"
	say "MongoDB: $(wc -l < "$dir/mongo.counts" | tr -d ' ') collections"
}

mongo_restore() { # CONTAINER ARCHIVE
	mongo_sh "$1" 'mongorestore --quiet $AUTH --archive --gzip --drop' < "$2"
}

mongo_compare() { # CONTAINER COUNTS
	mongo_counts "$1" | awk 'NR == FNR { have[$1] = $2; next }
		!($1 in have) { print "  " $1 ": missing"; next }
		have[$1] != $2 { print "  " $1 ": " have[$1] " documents, the backup has " $2 }' - "$2"
}

# ---- volumes and the state ----------------------------------------------------------------------

# In the archiver as root, so that every file keeps its owner; what it writes is then the caller's.
archiver() { # DOCKER-RUN-ARGS... -- SCRIPT
	docker run --rm --network none -e OWNER="$OWNER" "$@"
}

# The volumes the compose configuration declares external: a deployment's own, which its Makefile
# makes outside the project (README: Deployments), so that make clean leaves them. jq runs in the
# tools image.
external_volumes() {
	compose config --format json | docker run --rm -i --network none --pull never "$TOOLS" jq -r \
		'.volumes // {} | to_entries[] | select(.value.external == true) | .value.name // .key' | sort -u
}

save_volumes() {
	dumped=
	for s in $DATA_SERVICES; do
		running "$s" && dumped="$dumped $(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}' "$s")"
	done
	set --
	for v in $(docker volume ls -q --filter "label=com.docker.compose.project=$PROJECT" | sort); do
		kept "$v" && set -- "$@" -v "$v:/volumes/$v:ro"
	done
	# A restore makes these without the project's labels again (volume-external in the manifest).
	for v in $(external_volumes); do
		case " $* " in *" $v:/volumes/"*) continue ;; esac
		docker volume inspect "$v" > /dev/null 2>&1 || continue
		kept "$v" || continue
		set -- "$@" -v "$v:/volumes/$v:ro"
		echo "volume-external: $v" >> "$manifest"
	done
	if runs cms && [ -d "$state/cms/storage" ]; then set -- "$@" -v "$state/cms/storage:/volumes/cms-storage:ro"; fi
	[ $# -gt 0 ] || return 0
	mkdir -p "$dir/volumes"
	# A file written while it is read is copied as it was then (tar's exit status 1).
	archiver "$@" -v "$dir/volumes:/out" "$ARCHIVER" sh -euc '
		for d in /volumes/*; do
			v=${d##*/}
			tar --numeric-owner --warning=no-file-changed -I "zstd -T0 -q" -C "$d" -cf "/out/$v.tar.zst" . ||
				[ $? -eq 1 ]
			echo "volume: $v $(tar -I zstd -tf "/out/$v.tar.zst" | wc -l)"
		done
		chown -R "$OWNER" /out' >> "$manifest"
	say "volumes: $(grep -c '^volume: ' "$manifest") ($(grep '^volume: ' "$manifest" | cut -d' ' -f2 |
		sed "s/^${PROJECT}_//" | tr '\n' ' ' | sed 's/ $//'))"
}

save_state() {
	mkdir -p "$dir/state"
	[ ! -f "$state/bootstrap.env" ] || cp "$state/bootstrap.env" "$dir/state/bootstrap.env"
	[ ! -d "$state/broker" ] || cp -R "$state/broker" "$dir/state/broker"
}

# Sixteen hex characters that name a secret without revealing it (pacod-gw's backup.sh does the same).
fingerprints() { # SECRETS-FILE
	sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=\(.*\)$/\1 \2/p' "$1" | while read -r name value; do
		echo "secret: $name $(printf '%s' "$value" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)"
	done
}

sums() { # DIR make|check
	archiver -v "$1:/b" "$ARCHIVER" sh -euc '
		cd /b
		if [ "$0" = make ]; then
			find . -type f ! -name SHA256SUMS | sort | xargs sha256sum > SHA256SUMS
			chown "$OWNER" SHA256SUMS
		else
			sha256sum -c --quiet SHA256SUMS
		fi' "$2"
}

# ---- save ---------------------------------------------------------------------------------------

save() {
	to=${1:-}
	[ -n "$to" ] || die "usage: make backup BACKUP_DIR=<a directory outside this checkout> [KEEP=<n>]"
	case ${2:-1} in '' | *[!0-9]* | 0) die "KEEP is how many backups stay, 1 or more: not ${2:-}" ;; esac
	running pacod-postgres || die "the stack is not running (pacod-postgres): make start first"
	docker image inspect "$ARCHIVER" > /dev/null 2>&1 || die "no $ARCHIVER image (make reset-image)"
	mkdir -p "$to"
	to=$(cd "$to" && pwd -P)
	for inside in "$root" "${STACK_DEPLOYMENT:-}"; do
		[ -n "$inside" ] || continue
		inside=$(cd "$inside" && pwd -P)
		case $to/ in "$inside"/*) die "$to is inside $inside: keep backups outside the stack's checkout and the deployment" ;; esac
	done
	for s in $DATA_SERVICES; do
		case $s in
			gw-clickhouse) need=gw ;;
			pacod-qdrant) need="kb ap" ;;
			cms-mongo) need=cms ;;
			*) continue ;;
		esac
		for p in $need; do
			if runs "$p" && ! running "$s"; then die "$s is not running, though $p runs: its data would be missing"; fi
		done
	done
	mkdir "$state/backup.lock" 2> /dev/null || die "another backup is running (if none is, remove .state/backup.lock)"

	stamp=$(date -u +%Y%m%dT%H%M%SZ)
	dir=$to/$stamp.partial
	manifest=$dir/manifest.txt
	# shellcheck disable=SC2154  # rc is the trap's own
	trap 'rc=$?; rm -rf "$dir"; rmdir "$state/backup.lock" 2> /dev/null; [ $rc -eq 0 ] || warn "no backup made"; exit $rc' EXIT
	trap 'exit 130' INT TERM
	mkdir -p "$dir"
	env=$state/env/stack.env
	{
		echo "pacod-stack backup"
		echo "taken: $stamp"
		echo "domain: $(sed -n 's/^STACK_DOMAIN=//p' "$env")"
		echo "mode: $(sed -n 's/^STACK_MODE=//p' "$env")"
		echo "products: $(tr '\n' ' ' < "$state/products" 2>/dev/null | sed 's/ $//')"
		for r in "$root" id gw ap cms kb benchmark broker aggregator; do
			[ "$r" = "$root" ] || r=$root/../pacod-$r
			[ -e "$r/.git" ] || continue
			echo "checkout: $(basename "$r") $(git -C "$r" rev-parse --short HEAD) $(git -C "$r" rev-parse --abbrev-ref HEAD)"
		done
	} > "$manifest"
	say "into $to/$stamp"
	save_pg
	if running gw-clickhouse; then save_ch; fi
	if running pacod-qdrant; then save_qdrant; fi
	if running cms-mongo; then save_mongo; fi
	save_volumes
	save_state
	fingerprints "$state/secrets.env" >> "$manifest"
	sums "$dir" make
	chmod -R go-rwx "$dir"
	mv "$dir" "$to/$stamp"
	dir=
	say "done: $(du -sh "$to/$stamp" | cut -f1). Not in it: .state/secrets.env and the deployment's" \
		"stack.local.env and certs/; keep a copy of them elsewhere (README: Backups)"

	if [ -n "${2:-}" ]; then
		ls -1d "$to"/[0-9]*T[0-9]*Z 2> /dev/null | sort -r | tail -n "+$(($2 + 1))" | while read -r old; do
			[ -f "$old/manifest.txt" ] || continue
			rm -rf "$old"
			say "removed the older $(basename "$old")"
		done
	fi
}

# ---- test ---------------------------------------------------------------------------------------

opened() { # the backup's folder, its checksums checked
	[ -n "${1:-}" ] && [ -f "$1/manifest.txt" ] || die "${1:-(none)} is not a backup: it has no manifest.txt"
	dir=$(cd "$1" && pwd -P)
	docker image inspect "$ARCHIVER" > /dev/null 2>&1 || die "no $ARCHIVER image (make reset-image)"
	sums "$dir" check || die "$dir: its files do not match SHA256SUMS"
	say "$dir: the checksums match"
}

differs=0
report() { # WHAT DIFFERENCES
	if [ -z "$2" ]; then say "  $1: as in the backup"; else
		warn "  $1 differs:"
		echo "$2" >&2
		differs=1
	fi
}

wait_for() { # SECONDS COMMAND...
	n=$1
	shift
	while ! "$@" > /dev/null 2>&1; do
		n=$((n - 1))
		[ "$n" -gt 0 ] || return 1
		sleep 1
	done
}

# A test container with the data restored into it. The database images keep theirs in a volume of
# their own, unnamed: without -v docker would leave it behind, a readable copy of the backup.
discard() { # CONTAINER...
	docker rm -fv "$@" > /dev/null
}

# Each part into a container of the image the stack ran, on a network of its own that reaches
# nothing, one after another; then the counts against the backup's.
test_backup() {
	opened "$1"
	net=$TEST-$$
	tmp=$(mktemp -d)
	trap 'discard "$TEST-pg" "$TEST-ch" "$TEST-qdrant" "$TEST-mongo" 2> /dev/null; docker network rm "$net" > /dev/null 2>&1; rm -rf "$tmp"' EXIT
	trap 'exit 130' INT TERM
	docker network create --internal "$net" > /dev/null

	if [ -n "$(field postgres-db "$dir")" ]; then
		say "PostgreSQL ($(field image-postgres "$dir"))"
		docker run -d --name "$TEST-pg" --network "$net" -e POSTGRES_PASSWORD="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')" \
			"$(field image-postgres "$dir")" > /dev/null
		wait_for 60 docker exec "$TEST-pg" pg_isready -q -U postgres -h 127.0.0.1 || die "the test's PostgreSQL did not start"
		# Not in a pipe: report's verdict must reach this shell.
		for line in $(field postgres-db "$dir" | tr ' ' ':'); do
			db=${line%%:*} owner=${line#*:}
			pg_q "$TEST-pg" postgres "CREATE ROLE \"$owner\"" > /dev/null
			pg_q "$TEST-pg" postgres "CREATE DATABASE \"$db\" OWNER \"$owner\"" > /dev/null
			pg_restore_db "$TEST-pg" "$db" "$owner" "$dir/postgres/$db.dump"
			report "$db" "$(pg_compare "$TEST-pg" "$db" "$dir/postgres/$db.counts")"
		done
		discard "$TEST-pg"
	fi

	if [ -n "$(field clickhouse-db "$dir")" ]; then
		db=$(field clickhouse-db "$dir")
		say "ClickHouse ($(field image-clickhouse "$dir"))"
		conf=$tmp/clickhouse
		mkdir -m 755 "$conf"
		printf '<clickhouse><backups><allowed_path>backups</allowed_path></backups></clickhouse>\n' > "$conf/backups.xml"
		chmod 755 "$tmp" && chmod 644 "$conf/backups.xml"
		# Without CLICKHOUSE_DB: the image would make it with a server of its own first, and the readiness
		# check could reach that one. The restore makes the database.
		docker run -d --name "$TEST-ch" --network "$net" --ulimit nofile=262144:262144 \
			-e CLICKHOUSE_USER=test -e CLICKHOUSE_PASSWORD=test -v "$conf/backups.xml:/etc/clickhouse-server/config.d/backups.xml:ro" \
			"$(field image-clickhouse "$dir")" > /dev/null
		wait_for 90 ch_q "$TEST-ch" 'SELECT 1' || die "the test's ClickHouse did not start"
		ch_restore_db "$TEST-ch" "$db" "$dir/clickhouse/$db.zip"
		report "$db" "$(ch_compare "$TEST-ch" "$db" "$dir/clickhouse/$db.counts")"
		discard "$TEST-ch"
	fi

	if [ -n "$(field qdrant-collection "$dir")" ]; then
		say "Qdrant ($(field image-qdrant "$dir"))"
		docker run -d --name "$TEST-qdrant" --network "$net" "$(field image-qdrant "$dir")" > /dev/null
		wait_for 60 qdrant "$net" "$TEST-qdrant" 'curl -fsS "$Q/readyz"' || die "the test's Qdrant did not start"
		qdrant_restore "$net" "$TEST-qdrant"
		field qdrant-collection "$dir" > "$tmp/qdrant"
		report "$(wc -l < "$tmp/qdrant" | tr -d ' ') collections" "$(qdrant_compare "$net" "$TEST-qdrant" "$tmp/qdrant")"
		discard "$TEST-qdrant"
	fi

	if [ -f "$dir/mongo.archive.gz" ]; then
		say "MongoDB ($(field image-mongo "$dir"))"
		docker run -d --name "$TEST-mongo" --network "$net" -e MONGO_INITDB_ROOT_USERNAME=test \
			-e MONGO_INITDB_ROOT_PASSWORD=test "$(field image-mongo "$dir")" > /dev/null
		wait_for 90 mongo_sh "$TEST-mongo" 'mongosh --quiet $AUTH --eval "db.runCommand({ping: 1})"' ||
			die "the test's MongoDB did not start"
		mongo_restore "$TEST-mongo" "$dir/mongo.archive.gz"
		report "$(wc -l < "$dir/mongo.counts" | tr -d ' ') collections" "$(mongo_compare "$TEST-mongo" "$dir/mongo.counts")"
		discard "$TEST-mongo"
	fi

	if [ -d "$dir/volumes" ]; then
		say "volumes"
		got=$(archiver -v "$dir/volumes:/b:ro" "$ARCHIVER" sh -euc '
			for a in /b/*.tar.zst; do
				v=$(basename "$a" .tar.zst)
				mkdir "/tmp/$v"
				tar --numeric-owner -I zstd -C "/tmp/$v" -xpf "$a"
				echo "$v $(cd "/tmp/$v" && find . | wc -l)"
				rm -rf "/tmp/$v"
			done')
		field volume "$dir" > "$tmp/volumes"
		report "$(wc -l < "$tmp/volumes" | tr -d ' ') volumes" "$(echo "$got" | awk 'NR == FNR { have[$1] = $2; next }
			!($1 in have) { print "  " $1 ": missing"; next }
			have[$1] != $2 { print "  " $1 ": " have[$1] " files, the backup has " $2 }' - "$tmp/volumes")"
	fi

	[ "$differs" = 0 ] || die "the restored parts differ from the backup's counts (above). A count taken" \
		"while the stack wrote (ClickHouse, Qdrant) can differ by what came in meanwhile; a dump's cannot"
	say "every part restores, with the backup's counts"
}

# ---- restore ------------------------------------------------------------------------------------

restore() {
	opened "$1"
	[ -f "$state/secrets.env" ] || die "this stack has no secrets yet: make init SECRETS_FROM=<the kept copy of" \
		"the old stack's .state/secrets.env>, then make restore"
	[ -f "$state/env/stack.env" ] || die "no rendered configuration (make render)"
	have=$(sed -n 's/^STACK_DOMAIN=//p' "$state/env/stack.env")
	[ "$(field domain "$dir")" = "$have" ] || die "the backup is of $(field domain "$dir"), this stack is $have (STACK_DOMAIN)"

	# The secrets the backup was made with, against this stack's: a name only one of them has is new
	# or gone in a later release.
	bad=$(fingerprints "$state/secrets.env" | awk -v backup="$dir/manifest.txt" '{ have[$2] = $3 }
		END { while ((getline line < backup) > 0) { split(line, f, " ")
			if (f[1] == "secret:" && (f[2] in have) && have[f[2]] != f[3]) printf "%s ", f[2] } }')
	[ -z "$bad" ] || die "this stack's secrets are not the backup's: $bad. Restore into a stack made with" \
		"make init SECRETS_FROM=<the kept copy of the old .state/secrets.env> (after make clean, if it made its own)"

	# shellcheck disable=SC2046  # one -e per service
	others=$(compose ps --status running --services 2> /dev/null | grep -vx -e pacod-caddy $(for s in $DATA_SERVICES; do
		printf -- '-e %s ' "$s"; done) || true)
	[ -z "$others" ] || die "a restore goes into a stack before it starts, and these run: $(echo "$others" | tr '\n' ' ')." \
		"make down first"

	say "starting the databases only"
	compose up -d --wait pacod-postgres > /dev/null
	compose run --rm --no-deps pacod-db-init > /dev/null
	[ -z "$(field clickhouse-db "$dir")" ] || compose up -d --wait gw-clickhouse > /dev/null
	[ -z "$(field qdrant-collection "$dir")" ] || compose up -d --wait pacod-qdrant > /dev/null
	[ ! -f "$dir/mongo.archive.gz" ] || compose up -d --wait cms-mongo > /dev/null

	# What this stack holds already: nothing, before its first start. pacod-db-init has made some
	# products' tables by now (kb's), so a database holds data only with rows in a table.
	full=
	for db in $(field postgres-db "$dir" | cut -d' ' -f1); do
		[ "$(pg_q pacod-postgres postgres "SELECT count(*) FROM pg_database WHERE datname = '$db'")" = 1 ] ||
			die "this stack has no database $db: does it run the product the backup's has it for?"
		[ -z "$(pg_live_counts pacod-postgres "$db" | awk '$2 > 0')" ] || full="$full $db"
	done
	db=$(field clickhouse-db "$dir")
	if [ -n "$db" ] && [ "$(ch_q gw-clickhouse "SELECT count() FROM system.tables WHERE database = '$db'")" != 0 ]; then
		full="$full clickhouse:$db"
	fi
	if [ -n "$(field qdrant-collection "$dir")" ] && [ "$(qdrant pacod-net pacod-qdrant \
			'curl -fsS "$Q/collections" | jq ".result.collections | length"')" != 0 ]; then
		full="$full qdrant"
	fi
	for v in $(field volume "$dir" | cut -d' ' -f1); do
		[ "$v" != cms-storage ] || continue
		if docker volume inspect "$v" > /dev/null 2>&1 && [ -n "$(archiver -v "$v:/v:ro" "$ARCHIVER" ls -A /v)" ]; then
			full="$full $v"
		fi
	done
	# render-env.sh makes it empty; the bootstrap fills it.
	[ ! -s "$state/bootstrap.env" ] || full="$full .state/bootstrap.env"
	if [ -n "$full" ] && [ "${FORCE:-}" != 1 ]; then
		die "this stack holds data already:$full. Nothing was changed. FORCE=1 replaces it with the backup's"
	fi
	[ -z "$full" ] || warn "replacing what this stack holds:$full"

	for line in $(field postgres-db "$dir" | tr ' ' ':'); do
		db=${line%%:*} owner=${line#*:}
		if [ -n "$full" ]; then
			pg_q pacod-postgres postgres "DROP DATABASE IF EXISTS \"$db\" WITH (FORCE)" > /dev/null
			compose run --rm --no-deps pacod-db-init > /dev/null
		fi
		say "PostgreSQL: $db"
		pg_restore_db pacod-postgres "$db" "$owner" "$dir/postgres/$db.dump"
		report "$db" "$(pg_compare pacod-postgres "$db" "$dir/postgres/$db.counts")"
	done
	if [ -n "$(field clickhouse-db "$dir")" ]; then
		db=$(field clickhouse-db "$dir")
		say "ClickHouse: $db"
		ch_restore_db gw-clickhouse "$db" "$dir/clickhouse/$db.zip"
		report "$db" "$(ch_compare gw-clickhouse "$db" "$dir/clickhouse/$db.counts")"
	fi
	if [ -n "$(field qdrant-collection "$dir")" ]; then
		say "Qdrant"
		qdrant_restore pacod-net pacod-qdrant
		expected=$(mktemp)
		field qdrant-collection "$dir" > "$expected"
		report "$(wc -l < "$expected" | tr -d ' ') collections" "$(qdrant_compare pacod-net pacod-qdrant "$expected")"
		rm -f "$expected"
	fi
	if [ -f "$dir/mongo.archive.gz" ]; then
		say "MongoDB"
		mongo_restore cms-mongo "$dir/mongo.archive.gz"
		report "$(wc -l < "$dir/mongo.counts" | tr -d ' ') collections" "$(mongo_compare cms-mongo "$dir/mongo.counts")"
	fi
	for v in $(field volume "$dir" | cut -d' ' -f1); do
		if [ "$v" = cms-storage ]; then
			mkdir -p "$state/cms/storage"
			set -- -v "$state/cms/storage:/v"
		elif field volume-external "$dir" | grep -qx "$v"; then
			# A deployment's own volume, made as its Makefile makes it: no labels, outside the project.
			docker volume inspect "$v" > /dev/null 2>&1 || docker volume create "$v" > /dev/null
			set -- -v "$v:/v"
		else
			# Labelled as compose labels the volumes it makes, so that it takes this one as its own.
			docker volume inspect "$v" > /dev/null 2>&1 || docker volume create --label "com.docker.compose.project=$PROJECT" \
				--label "com.docker.compose.volume=${v#"${PROJECT}_"}" "$v" > /dev/null
			set -- -v "$v:/v"
		fi
		say "volume: $v"
		# Every file keeps its owner, but for the CMS's: the stack runs the CMS as the user who runs
		# make (overlays/cms.yml), whose id can differ on this machine. Kept as they were, the
		# website would show its pictures and the studio store no new one.
		archiver "$@" -v "$dir/volumes:/b:ro" "$ARCHIVER" sh -euc '
			find /v -mindepth 1 -delete
			tar --numeric-owner -I zstd -C /v -xpf "/b/$0.tar.zst"
			[ "$0" != cms-storage ] || chown -R "$OWNER" /v' "$v"
	done
	if [ -f "$dir/state/bootstrap.env" ]; then cp "$dir/state/bootstrap.env" "$state/bootstrap.env"; fi
	if [ -d "$dir/state/broker" ]; then
		rm -rf "$state/broker"
		cp -R "$dir/state/broker" "$state/broker"
	fi
	[ "$differs" = 0 ] || die "everything is restored, but a part differs from the backup's counts (above). A count" \
		"taken while the stack wrote (ClickHouse, Qdrant) can differ by what came in meanwhile; a dump's cannot"
	say "restored the backup of $(field taken "$dir"). Now: make up, then make verify"
}

case ${1:-} in
	save) save "${2:-}" "${3:-}" ;;
	test) test_backup "${2:-}" ;;
	restore) restore "${2:-}" ;;
	*) echo "usage: sh scripts/backup.sh save DIR [KEEP] | test BACKUP | restore BACKUP" >&2; exit 2 ;;
esac
