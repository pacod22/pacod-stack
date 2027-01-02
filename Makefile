# The pacod full stack on one machine. Edit stack.env (and stack.local.env for the password and
# provider keys, never committed), then:
#
#   make up-hub    start everything from the published images on Docker Hub: no product is built
#   make up-build  build every image from the checkouts, then start everything
#   make up        start everything with the images of the last of these two (a new stack: build
#                  what is missing), bootstrap, print the addresses
#   make verify    check that the stack works as one platform
#   make reset     undo every change: back to the baseline (also every night, STACK_RESET_TIME)
#   make down      stop; the data stays
#   make start     start it again quickly (no build, bootstrap or seed); redeploy S=… one service
#   make clean     stop and delete everything the stack made (data, state; IMAGES=1: images too;
#                  the downloaded models only with MODELS=1)
#
# Needs Docker (with Compose 2.26 or newer) and make; everything else runs in containers.
#
# A deployment (README: Deployments) keeps its configuration outside this checkout:
#   make up STACK_DEPLOYMENT=/srv/acme/stack   (then remembered in .state/deployment)

SHELL := /bin/sh
.DEFAULT_GOAL := help

# The deployment directory: its stack.env, stack.local.env, certs/ (or stack.env's STACK_CERTS_DIR)
# and additions to the products.
# Given once, the stack remembers it (.state/deployment, written when the secrets are made);
# empty: this checkout's own stack.env (the demo).
STACK_DEPLOYMENT ?= $(shell sed -n '/^\//p' .state/deployment 2>/dev/null)
override STACK_DEPLOYMENT := $(if $(STACK_DEPLOYMENT),$(abspath $(STACK_DEPLOYMENT)))
export STACK_DEPLOYMENT
# Where stack.env and stack.local.env are.
CONFIG := $(if $(STACK_DEPLOYMENT),$(STACK_DEPLOYMENT),$(CURDIR))
# Whether the rendered configuration is a production stack (STACK_MODE): `if $(production); then`.
production = [ "$$(sed -n 's/^STACK_MODE=//p' .state/env/stack.env 2>/dev/null)" = production ]
# The rendered stack.env into the shell, each value as compose reads it: the rest of the line, one
# pair of surrounding quotes removed. Sourcing the file instead would run a value as shell (an
# admin password with a space, a quote or a $ in it).
LOAD_STACK_ENV = eval "$$(sed -e '/^[A-Za-z_][A-Za-z0-9_]*=/!d' -e "s/^\([^=]*\)='\(.*\)'$$/\1=\2/" \
	-e 's/^\([^=]*\)="\(.*\)"$$/\1=\2/' -e "s/'/'\\\\''/g" \
	-e "s/^\([A-Za-z_][A-Za-z0-9_]*\)=\(.*\)$$/export \1='\2'/" .state/env/stack.env)"
# The targets a production stack refuses: they would put demo data over its own.
NOT_IN_PRODUCTION = if $(production); then echo "$@: not on a production stack (STACK_MODE=production): it keeps its own data" >&2; exit 1; fi

TOOLS := pacod-stack-tools:dev
# Playwright with its browsers, for the home page's screenshots (make shots).
SHOTS := pacod-stack-shots:dev
# Docker's CLI, make and tar: the nightly reset's scheduler and the baseline's archiver.
RESET := pacod-stack-reset:dev
# The compose project: the eight repositories' own compose files plus the shared layer, for the
# products stack.env's STACK_PRODUCTS runs: .state/compose.yml, which scripts/render-env.sh makes
# from compose.yml without the others. COMPOSE_ALL: every product's (make down, make clean).
COMPOSE_WITH = COMPOSE_PROFILES=$$(cat .state/profiles 2>/dev/null || echo ui) docker compose \
	--project-directory . -f
COMPOSE = $(COMPOSE_WITH) $$(test -f .state/compose.yml && echo .state/compose.yml || echo compose.yml)
COMPOSE_ALL = $(COMPOSE_WITH) $$(test -f .state/compose.all.yml && echo .state/compose.all.yml || echo compose.yml)
# The release whose published images make up-hub runs: the last one on Docker Hub that these
# checkouts go with (README: Releases). Another one: make up-hub HUB_VERSION=<version>.
HUB_VERSION ?= 0.6.0
# Whether a product runs, by its overlay's name (render-env.sh's .state/products; without it
# every product does): `if $(call runs,ap); then ...`.
runs = { [ ! -f .state/products ] || grep -qw $(1) .state/products; }
# The tools image on pacod-net, and on pacod-admin-net for the gateway's management API, with
# the stack's state and the repositories it reuses.
TOOLS_RUN = docker run --rm --network pacod-net --network pacod-admin-net --user $$(id -u):$$(id -g) \
	-v "$(CURDIR):/work" -v "$(CURDIR)/.state:/state" \
	-v "$(CURDIR)/../pacod-ap:/src/pacod-ap:ro" -v "$(CURDIR)/../pacod-cms:/src/pacod-cms:ro" \
	$(if $(STACK_DEPLOYMENT),-v "$(STACK_DEPLOYMENT):/deployment:ro") \
	--env-file .state/env/stack.env -e AP_GW_AGENTS $(TOOLS)
# The app's services that read the bootstrap's credentials (and the products' that read theirs).
RECREATE := ap-api ap-admin-api ap-improvement-loop-worker ap-newsletter-worker cms-studio kb-pipeline \
	kb-api bench-api pacod-gw pacod-aggregator
# A one-off CMS studio container running one of its commands (pacod-cms's STUDIO_CLI): no web
# server, bootstrap, pacod-id, jobs or announcing on pacod-broker. CMS_RUN takes compose's own
# options before the service (cms-articles mounts a folder); CMS_CLI is the whole of it.
CMS_RUN = $(COMPOSE) run --rm --no-deps -T
CMS_ARGS = --spring.main.web-application-type=none \
	--pacod.bootstrap.enabled=false --pacod.id.enabled=false --pacod.jobs.runner.enabled=false \
	--pacod.broker.announce=false \
	--logging.level.root=WARN --logging.level.io.pacod.cms.studio.site=INFO --app.log.dir=/tmp/logs
CMS_CLI = $(CMS_RUN) cms-studio $(CMS_ARGS)
WAIT := --wait --wait-timeout 2400
# pacod-id's own checks (check-config) of its configuration with the other applications' clients
# (id-apps/, appended by render-env.sh), in a one-off pacod-id container with the real one's
# environment and file: one bad entry would stop pacod-id, and every product's sign-in with it, so
# this runs before pacod-id is recreated. Only with a bundle; nothing otherwise changes the file.
ID_CHECK = if ls -d id-apps/*/ >/dev/null 2>&1 || [ -f "$(CONFIG)/pacod-id.toml" ]; then \
		$(COMPOSE) run --rm --no-deps -T pacod-id check-config >/dev/null || \
		{ echo "id-check: pacod-id refuses its configuration with the deployment's and id-apps/ (above); nothing was recreated" >&2; exit 1; }; \
		echo "id-check: pacod-id takes its configuration (the deployment's, id-apps/)"; fi
# The models of pacod-embeddings, an external volume shared with pacod-ap's own stacks.
HF_CACHE := pacod-hf-cache
HF_CACHE_OLD := pacod-demo_pacod-hf-cache

.PHONY: help up up-hub up-build bring-up run start redeploy restart verify down stop clean remove build \
	status ps logs urls bootstrap \
	preflight network tools init render seed hosts config shots cms-space cms-seed cms-articles \
	baseline first-baseline reset scheduler reset-image google prune migrate id-check test dc \
	backup backup-test restore pins pins-update lint

help:
	@echo "pacod full stack (configuration: stack.env)"
	@echo ""
	@echo "  make up-hub    start the whole stack from the published images on Docker Hub ($(HUB_VERSION)): nothing"
	@echo "                 of the products is built; HUB_VERSION=<version>: another release's"
	@echo "  make up-build  build every image from the eight checkouts (the first time 30+ minutes), then start"
	@echo "  make up        start with the images of the last of these two; a new stack builds what is missing"
	@echo "  make verify    check the running stack end to end"
	@echo "  make reset     undo every change: back to the baseline (also every night at STACK_RESET_TIME)"
	@echo "  make down      stop it; data is kept"
	@echo "  make clean     remove it: containers, volumes, generated state (IMAGES=1: images too;"
	@echo "                 the downloaded models are kept, MODELS=1: those too)"
	@echo ""
	@echo "  make start     start a stack that has run before: no build, bootstrap or seed"
	@echo "  make redeploy S=\"<service>...\"   rebuild and recreate only those services"
	@echo "  make restart S=\"<service>...\"    restart only those services"
	@echo ""
	@echo "  make urls      the addresses and the admin's sign-in"
	@echo "  make status    the containers and their health"
	@echo "  make logs S=<service>   follow one service's log (all without S)"
	@echo "  make build     rebuild the images from the eight checkouts, one at a time, and start nothing"
	@echo "  make bootstrap redo the cross-product credentials (after adding a provider key)"
	@echo "  make baseline  keep the data as it is now as the state every reset returns to"
	@echo "  make backup BACKUP_DIR=<dir> [KEEP=<n>]   copy the data while the stack runs (README: Backups)"
	@echo "  make backup-test FROM=<backup>   restore each part into throwaway containers and count it"
	@echo "  make restore FROM=<backup>       into a new stack, before its first start (after make init SECRETS_FROM=...)"
	@echo "  make cms-space create the CMS's Starward website (magazine design) on a stack without it"
	@echo "  make cms-seed SITE=<id> [DEMO=space]   the demo content into a CMS website without articles"
	@echo "  make cms-articles SITE=<id> SEED_DIR=<folder> ARTICLES=14,15 [APPLY=1]   a seed's new articles into a CMS website"
	@echo "  make google    write Starward's Google settings (stack.env) into the CMS again"
	@echo "  make hosts     /etc/hosts lines (Safari and *.localhost, or a domain before its DNS;"
	@echo "                 ADDR=<the server's address>: for the other machines on a local network)"
	@echo "  make shots     retake the home page's screenshots from the running stack"
	@echo "  make id-check  pacod-id's checks of its configuration with other applications' clients (id-apps/)"
	@echo "  make test      the scripts' own tests"
	@echo "  make lint      are the workflows valid (.github/workflows/)?"
	@echo "  make pins      are the third-party images of all ten checkouts pinned by digest?"
	@echo "  make pins-update [ONLY=\"<name>...\"]   give their tags the digests they have now (README: Third-party images)"
	@echo "  make migrate   once, on a checkout that ran as pacod-demo: its configuration, containers, volumes"
	@echo "  make dc ARGS=\"<compose arguments>\"   docker compose on the stack's project (e.g. ARGS=\"up -d pacod-postgres\")"
	@echo ""
	@echo "  STACK_DEPLOYMENT=<dir>   a deployment's configuration instead of this checkout's (README: Deployments)"

# ---- run ------------------------------------------------------------------------------------------

# Two sources of the products' images (scripts/images-from.sh, which remembers the last one chosen):
# up-hub pulls the published ones, up-build builds every one from the checkouts. Each has its images
# before anything is started or stopped; when it cannot get them, the stack keeps what it had. up
# starts the stack with the source it has. All three need the eight checkouts: the compose files and
# what the shared layer mounts come from there.
up-hub: export STACK_IMAGES_NEXT := hub
up-hub: preflight network tools init
	@sh scripts/images-from.sh hub "$(HUB_VERSION)"
	@$(MAKE) --no-print-directory bring-up

up-build: export STACK_IMAGES_NEXT := build
up-build: preflight network tools init
	@sh scripts/images-from.sh build
	@$(MAKE) --no-print-directory bring-up

up: preflight network tools init
	@$(MAKE) --no-print-directory bring-up

bring-up: render prune
	@echo "up: starting the stack (the first start gets the images and downloads models)"
	@sh scripts/build.sh --missing
	@$(ID_CHECK)
	$(COMPOSE) up -d --remove-orphans --no-build $(WAIT)
	@$(MAKE) --no-print-directory bootstrap
	@$(MAKE) --no-print-directory seed
	@$(MAKE) --no-print-directory first-baseline
	@$(MAKE) --no-print-directory google
	@$(MAKE) --no-print-directory scheduler
	@$(MAKE) --no-print-directory urls
	@# Last, to be read: the images found older than their code (a pull since; scripts/stale-images.sh),
	@# and with published images the checkouts that are newer (scripts/images-from.sh).
	@sh scripts/stale-images.sh check up
	@sh scripts/images-from.sh note up "$(HUB_VERSION)"

run: up

# ---- re-deploy ------------------------------------------------------------------------------------
# Faster than `make up` on a stack that has run before. start: every service from the images there
# are (nothing built, no bootstrap, seed or baseline). redeploy S="<services>": rebuild those images
# (published ones are pulled, if they are not here) and recreate only those containers (--no-deps:
# compose would otherwise rebuild and recreate what they depend on as well, pacod-embeddings among
# them, which then loads its models again).
# restart S="<services>": restart them as they are.
start: network render prune
	@test -f .state/secrets.env || { echo "start: no stack yet; run make up" >&2; exit 1; }
	@$(ID_CHECK)
	$(COMPOSE) up -d --remove-orphans --no-build $(WAIT)
	@$(MAKE) --no-print-directory urls
	@sh scripts/stale-images.sh check start
	@sh scripts/images-from.sh note start "$(HUB_VERSION)"

redeploy: network tools render
	@test -n "$(S)" || { echo 'usage: make redeploy S="<service> [<service>...]"' >&2; exit 1; }
	@sh scripts/build.sh $(S)
	@# The one dependency --no-deps must not leave out: a new image can run as another user than the
	@# one it replaces, and these give it the volumes (pacod-ap's and pacod-kb's own.sh).
	@case " $(S) " in *" ap-"* | *" pacod-embeddings "*) $(COMPOSE) run --rm --no-deps -T ap-volumes;; esac
	@case " $(S) " in *" kb-pipeline "*) $(COMPOSE) run --rm --no-deps -T kb-volumes;; esac
	@# pacod-gw's order (its runbook, section 6): the analytics service before the core, so that it
	@# knows a release's new event fields and tables (/ingest/tool-calls) before the core sends them.
	@case " $(S) " in *" gw-analytics "*) $(COMPOSE) up -d --no-deps --no-build $(WAIT) gw-analytics;; \
		*" pacod-gw "*) echo "redeploy: pacod-gw without gw-analytics; after a gateway release, redeploy both (S=\"gw-analytics pacod-gw\")";; esac
	$(COMPOSE) up -d --no-deps --no-build $(WAIT) $(S)

restart: render
	@test -n "$(S)" || { echo 'usage: make restart S="<service> [<service>...]"' >&2; exit 1; }
	$(COMPOSE) restart $(S)

# The project's containers of services that do not run now (STACK_PRODUCTS, compose's profiles).
# compose removes a left-out product's as orphans, but not one whose service is only in a profile
# that is off (gw-broker without pacod-broker, pacod-ap's exporters without pacod-ap): its container
# keeps running, through `up --remove-orphans` and `down --remove-orphans` alike. Before every start
# (and every reset and baseline, which copy volumes while nothing uses them); one-off containers
# (make cms-space) are left be. Their data stays in their volumes.
prune: render
	@services=$$($(COMPOSE) config --services) || exit 1; \
	keep=" $$(echo $$services) "; \
	docker ps -a --filter label=com.docker.compose.project=pacod-stack \
		--format '{{.Names}} {{.Label "com.docker.compose.service"}} {{.Label "com.docker.compose.oneoff"}}' | \
	while read -r name service oneoff; do \
		case "$$oneoff:$$keep" in True:* | *" $$service "*) continue ;; esac; \
		echo "prune: removing $$name: $$service does not run (STACK_PRODUCTS)"; \
		docker rm -f "$$name" >/dev/null; \
	done

# The machine's configuration: git ignores it; the first run copies the committed template. A
# deployment brings its own.
$(CONFIG)/stack.env:
	@if [ -n "$(STACK_DEPLOYMENT)" ]; then echo "stack.env: $(STACK_DEPLOYMENT) has no stack.env (README: Deployments)" >&2; exit 1; fi
	@if [ -f demo.env ]; then echo "stack.env: this checkout ran as pacod-demo (demo.env): run make migrate" >&2; exit 1; fi
	@cp stack.env.example $@
	@echo "stack.env: copied from stack.env.example; edit it, then run make again" >&2; exit 1

# A checkout that ran as pacod-demo (demo.env, the compose project pacod-demo) carried over to
# pacod-stack, once: scripts/migrate-from-demo.sh.
migrate:
	@sh scripts/migrate-from-demo.sh

preflight: $(CONFIG)/stack.env
	@set -a; . "$(CONFIG)/stack.env"; [ ! -f "$(CONFIG)/stack.local.env" ] || . "$(CONFIG)/stack.local.env"; set +a; \
		STACK_CONFIG="$(CONFIG)" sh scripts/preflight.sh

# pacod-admin-net carries the listeners only servers reach (the gateway's management API,
# pacod-id's internal one) and must be internal; compose never checks that, so this does.
network:
	@docker network inspect pacod-net >/dev/null 2>&1 || docker network create pacod-net >/dev/null
	@docker network inspect pacod-admin-net >/dev/null 2>&1 || docker network create --internal pacod-admin-net >/dev/null
	@test "$$(docker network inspect -f '{{.Internal}}' pacod-admin-net)" = true || \
		{ echo "pacod-admin-net is not internal: remove it (docker network rm pacod-admin-net) and run make network" >&2; exit 1; }
	@# The models (platform.yml): external, so no teardown of the project deletes them. The first
	@# time, the models of the project's own volume it replaces are copied over.
	@docker volume inspect $(HF_CACHE) >/dev/null 2>&1 || { \
		docker volume create $(HF_CACHE) >/dev/null; \
		if docker volume inspect $(HF_CACHE_OLD) >/dev/null 2>&1; then \
			echo "network: copying the models from $(HF_CACHE_OLD) (make migrate says how to remove it)"; \
			docker run --rm -v $(HF_CACHE_OLD):/from:ro -v $(HF_CACHE):/to alpine:3.20@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc cp -a /from/. /to/ || \
				{ docker volume rm $(HF_CACHE) >/dev/null; echo "network: the copy failed; run it again" >&2; exit 1; }; \
		fi; }

tools:
	@docker image inspect $(TOOLS) >/dev/null 2>&1 || docker build -q -t $(TOOLS) tools/ >/dev/null

# The secrets, once. Without .state/secrets.env but with the stack's volumes, the data depends
# on secrets that are gone: refuse rather than make new ones.
init: tools
	@if [ -f .state/secrets.env ] && \
		[ -n "$$(docker volume ls -q --filter label=com.docker.compose.project=pacod-demo)" ] && \
		[ -z "$$(docker volume ls -q --filter label=com.docker.compose.project=pacod-stack)" ]; then \
		echo "init: the data is still the old pacod-demo project's: run make migrate" >&2; exit 1; fi
	@if [ ! -f .state/secrets.env ] && [ -n "$$(docker volume ls -q --filter label=com.docker.compose.project=pacod-stack)" ]; then \
		echo "init: .state/secrets.env is missing but the stack's volumes exist; run make clean first" >&2; exit 1; fi
	@mkdir -p .state
	@# New secrets belong to one deployment, or to this checkout's own stack (render-env.sh checks it).
	@if [ ! -f .state/secrets.env ]; then \
		if [ -n "$(STACK_DEPLOYMENT)" ]; then \
			(cd "$(STACK_DEPLOYMENT)" && pwd -P) > .state/deployment || exit 1; \
		else echo . > .state/deployment; fi; fi
	@# A stack with no data yet: the first make up keeps what it makes as the baseline (first-baseline).
	@if [ -z "$$(docker volume ls -q --filter label=com.docker.compose.project=pacod-stack)" ]; then \
		touch .state/baseline-pending; fi
	@# SECRETS_FROM=<file>: another installation's secrets, for a stack that takes over its data
	@# (scripts/init-secrets.sh); only on a stack that has none yet.
	@if [ -n "$(SECRETS_FROM)" ]; then \
		if [ -s .state/secrets.env ]; then \
			echo "init: SECRETS_FROM: this stack has its secrets already (.state/secrets.env), and they would stay;" \
				"on a stack without data, remove .state/secrets.env first" >&2; exit 1; fi; \
		if [ -n "$$(docker volume ls -q --filter label=com.docker.compose.project=pacod-stack)" ]; then \
			echo "init: SECRETS_FROM is for a stack without data; this one has its own volumes" >&2; exit 1; fi; \
		[ -f "$(SECRETS_FROM)" ] || { echo "init: SECRETS_FROM=$(SECRETS_FROM) is not a file" >&2; exit 1; }; fi
	@docker run --rm --user $$(id -u):$$(id -g) -v "$(CURDIR):/work" \
		$(if $(SECRETS_FROM),-v "$(abspath $(SECRETS_FROM)):/secrets-from:ro" -e SECRETS_FROM=/secrets-from) \
		$(TOOLS) sh scripts/init-secrets.sh

render: $(CONFIG)/stack.env
	@sh scripts/render-env.sh

# The cross-product credentials (gateway keys and agents, service tokens), then the services that
# read them are recreated with the new values (compose recreates only those whose settings
# changed). Then pacod-ap's admin API registers its agents (profiles) in the gateway and binds
# pacod-ap's keys to them, and the tools phase registers ap-api's /mcp as the gateway's tool
# server pacod-ap: both need the recreated services. So does the prices phase, the gateway's sync of
# model data after one that failed (the first one of a new stack, which has no token for the
# aggregator yet). Last, pacod-ap's starter agent is offered on
# pacod-broker as stack.env's AP_BROKER_OFFER says. Each step only for the products that run
# (STACK_PRODUCTS): scripts/bootstrap.py and scripts/broker-offer.sh skip the others' steps.
bootstrap: network tools render
	@# pacod-ap's keys are bound to its agents only while its running images name each call's
	@# agent (scripts/ap-names-agents.sh); an older image keeps them unbound until make build.
	@AP_GW_AGENTS=$$(sh scripts/ap-names-agents.sh); export AP_GW_AGENTS; \
		$(TOOLS_RUN) python3 -I /work/scripts/bootstrap.py
	@sh scripts/render-env.sh
	@# Those of RECREATE that run: compose refuses a service the project lacks.
	@set --; for s in $$($(COMPOSE) config --services); do \
		case " $(RECREATE) " in *" $$s "*) set -- "$$@" "$$s" ;; esac; done; \
	if [ $$# -gt 0 ]; then $(COMPOSE) up -d --no-deps $(WAIT) "$$@"; fi
	@# pacod-gw's bridge to pacod-broker: its profile is on once the bootstrap made its tokens.
	@if grep -q broker .state/profiles; then $(COMPOSE) up -d --no-deps $(WAIT) gw-broker; fi
	@if ! $(call runs,ap); then :; \
	elif docker exec ap-admin-api python -c 'import admin_api.services.gateway_agent_sync' >/dev/null 2>&1; then \
		docker exec ap-admin-api python -m admin_api.services.gateway_agent_sync once; \
	else echo "bootstrap: the running pacod-ap registers no gateway agents (an older image); make build, then make bootstrap"; fi
	@$(TOOLS_RUN) python3 -I /work/scripts/bootstrap.py prices
	@$(TOOLS_RUN) python3 -I /work/scripts/bootstrap.py tools
	@sh scripts/broker-offer.sh

# The app's own seed (pacod-ap's bootstrap-local): tables, the starter agent's facts, dev users,
# and its corpus when its ingestion runs. Each step is idempotent. Nothing while pacod-ap does not run.
seed:
	@if ! $(call runs,ap); then echo "seed: pacod-ap does not run (STACK_PRODUCTS): nothing to seed"; exit 0; fi; \
	if $(production); then \
		echo "seed: the app's database (a production stack: no starter facts, dev users or corpus)"; \
		docker exec ap-api python -m scripts.init_db >/dev/null; exit $$?; fi; \
	set -e; \
	echo "seed: the app's database and starter agent"; \
	docker exec ap-api python -m scripts.init_db >/dev/null; \
	docker exec ap-api python -m scripts.seed_reference_facts --profile starter >/dev/null; \
	docker exec ap-api python -m scripts.seed_dev_users >/dev/null; \
	if docker ps --format '{{.Names}}' | grep -qx ap-ingestion-cpu; then \
		docker exec ap-ingestion-cpu python -m scripts.ingest_corpus --profile starter >/dev/null; fi

verify:
	@sh scripts/verify.sh

id-check: render
	@$(ID_CHECK)

# The scripts' own tests (scripts/test_*.py), in the tools image.
test: tools
	@docker run --rm --network none --user $$(id -u):$$(id -g) -v "$(CURDIR):/work" $(TOOLS) \
		python3 -I -m unittest discover -s /work/scripts -p 'test_*.py'

ACTIONLINT_IMAGE := rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667

# The workflows.
lint:
	docker run --rm -v "$(CURDIR):/repo:ro" -w /repo $(ACTIONLINT_IMAGE) -color

# ---- third-party images -----------------------------------------------------------------------------
# By digest everywhere, and the same one for a tag in all ten checkouts (scripts/pins.py): pins checks
# that, pins-update gives every tag the digest it has now (ONLY: of those) and leaves the commits
# to you. The checkouts' tracked files only; the tools image has no git, so they are listed here.
CHECKOUTS := pacod-id pacod-gw pacod-ap pacod-cms pacod-kb pacod-benchmark pacod-broker pacod-aggregator pacod-gate
PINS = { git ls-files | sed 's|^|$(notdir $(CURDIR))/|'; for r in $(CHECKOUTS); do \
		[ ! -d ../$$r ] || git -C ../$$r ls-files | sed "s|^|$$r/|"; done; } | \
	docker run --rm -i --user $$(id -u):$$(id -g) -v "$(CURDIR)/..:/src" $(TOOLS) \
	python3 -I "/src/$(notdir $(CURDIR))/scripts/pins.py"

pins: tools
	@$(PINS) check --root /src

pins-update: tools
	@$(PINS) update --root /src $(ONLY)

# ---- the nightly reset ------------------------------------------------------------------------------
#
# The baseline is the stack's data at one moment (scripts/baseline.sh): the first make up of a fresh
# stack keeps what it made, `make baseline` what there is now. `make reset` returns every product to
# it, then runs the bootstrap again, which applies what stack.local.env has gained since (a provider
# key). The scheduler does `make reset` every day at STACK_RESET_TIME in STACK_RESET_TIMEZONE
# (stack.env); the home page says when. Both start the stack again, so both make the secrets first,
# as make up does: a repository pulled since the last make up may need one the stack has not made
# yet (pacod-gw's PGW_VALKEY_PASSWORD), and its preflight would stop the start without it.

reset-image:
	@docker image inspect $(RESET) >/dev/null 2>&1 || docker build -q -t $(RESET) tools/reset/ >/dev/null

baseline: init render prune reset-image
	@$(NOT_IN_PRODUCTION)
	@sh scripts/baseline.sh save
	@$(MAKE) --no-print-directory scheduler

# Once, on a stack whose data this make up made, after the CMS has written its demo websites (when
# it runs). It holds the data of the products that run then: a product added later keeps its own
# through every reset until make baseline.
first-baseline:
	@if $(production); then rm -f .state/baseline-pending; exit 0; fi; \
	if [ -f .state/baseline-pending ] && { ! $(call runs,cms) || sh scripts/baseline.sh wait-cms; }; then \
		$(MAKE) --no-print-directory baseline && rm -f .state/baseline-pending; fi

# ---- backups (scripts/backup.sh, README: Backups) ------------------------------------------------
#
# A copy of the data while the stack runs: each database by its own tool, the other volumes as
# archives, the bootstrap's credentials. The secrets (.state/secrets.env) and the deployment's
# stack.local.env are not in it: they are kept elsewhere, and make restore takes them through
# make init SECRETS_FROM=. BACKUP_DIR and FROM: absolute, or relative to this checkout.

backup: tools reset-image
	@sh scripts/backup.sh save "$(if $(BACKUP_DIR),$(abspath $(BACKUP_DIR)))" "$(KEEP)"

backup-test: tools reset-image
	@sh scripts/backup.sh test "$(if $(FROM),$(abspath $(FROM)))"

restore: tools reset-image
	@test -f .state/secrets.env || { echo "restore: this stack has no secrets yet. First:" \
		"make init SECRETS_FROM=<the kept copy of the old stack's .state/secrets.env>" >&2; exit 1; }
	@$(MAKE) --no-print-directory network render
	@FORCE="$(FORCE)" sh scripts/backup.sh restore "$(if $(FROM),$(abspath $(FROM)))"

reset: init render prune reset-image
	@$(NOT_IN_PRODUCTION)
	@sh scripts/baseline.sh restore
	@$(MAKE) --no-print-directory bootstrap
	@$(MAKE) --no-print-directory google

# The scheduler's container, made again on every make up (the time may have changed): outside the
# compose project, since a reset stops the project; as the user who runs make, with the socket's
# group; and with the checkout (and the log and certificates' directories, which may lie elsewhere)
# at their own paths, so that the make, compose and docker run it starts hand Docker the host's
# paths. Off with no STACK_RESET_TIME, and until there is a baseline (render-env.sh's STACK_RESET).
scheduler: render reset-image
	@# Never in the middle of a reset: killed there, it would leave the stack stopped.
	@if [ -d .state/baseline.lock ]; then \
		echo "scheduler: a reset or baseline is running (docker logs pacod-stack-reset); try again when it is done" >&2; exit 1; fi
	@docker rm -f pacod-stack-reset >/dev/null 2>&1 || true
	@$(LOAD_STACK_ENV); \
	if [ "$$STACK_RESET" != true ]; then \
		if [ -n "$$STACK_RESET_TIME" ]; then echo "scheduler: no nightly reset until there is a baseline: make baseline"; fi; \
		exit 0; fi; \
	sock=$$(docker run --rm --network none -v /var/run/docker.sock:/docker.sock $(RESET) stat -c %g /docker.sock); \
	docker run -d --name pacod-stack-reset --restart unless-stopped --network none \
		--log-opt max-size=10m --log-opt max-file=5 \
		--user $$(id -u):$$(id -g) --group-add "$$sock" \
		-e HOME=/tmp -e TZ="$$STACK_RESET_TIMEZONE" -e RESET_AT="$$STACK_RESET_TIME" \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-v "$(abspath $(CURDIR)/..):$(abspath $(CURDIR)/..)" -v "$$STACK_LOG_DIR:$$STACK_LOG_DIR" \
		-v "$$STACK_CERTS_DIR:$$STACK_CERTS_DIR:ro" \
		-w "$(CURDIR)" $(RESET) sh scripts/reset-scheduler.sh >/dev/null; \
	echo "scheduler: the stack resets every day at $$STACK_RESET_TIME $$STACK_RESET_TIMEZONE (docker logs pacod-stack-reset)"

# Starward's Google Tag Manager container and Search Console verification (stack.env), into its
# settings in the CMS. After first-baseline in make up (a fresh stack's CMS writes Starward's
# settings until wait-cms is done) and after every reset (the baseline may hold others). The home
# page's are the edge's: make up.
google: render
	@if $(production); then exit 0; fi; sh scripts/google.sh

# The CMS's third demo website, "Starward" (the space travels), on the magazine template set, for a
# stack whose CMS data predates it or holds its earlier version: the studio creates its demo
# websites only on an empty platform. A one-off studio container runs pacod-cms's --create-site
# (its `make site-create ... DEMO=space`) at CMS_SPACE_HOST, in the demo website's organisation
# (ORG=org_... another; none found: an organisation of its own). Refused, and nothing changed,
# while a website `space` exists or was deleted less than three minutes ago (README.md: The CMS's
# demo websites). Needs a studio image built from pacod-cms with the magazine set (make build): an
# older one refuses the set before it creates anything. The baseline still holds the stack as it
# was, so the nightly reset would take Starward back: make baseline afterwards.
cms-space: render
	@$(NOT_IN_PRODUCTION)
	@$(call runs,cms) || { echo "cms-space: pacod-cms does not run: add cms to STACK_PRODUCTS (stack.env, or stack.local.env for this machine), then make up" >&2; exit 1; }
	@host=$$(sed -n 's/^CMS_SPACE_HOST=//p' .state/env/stack.env); \
	org="$(ORG)"; \
	if [ -z "$$org" ]; then \
		org=$$(docker exec cms-mongo sh -c 'mongosh --quiet -u "$$MONGO_INITDB_ROOT_USERNAME" \
			-p "$$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin --eval \
			"print(db.getSiblingDB(\"pacod_cms\").website.findOne({_id: \"demo\"})?.organisationId ?? \"\")"' \
			2>/dev/null) || org=; fi; \
	$(CMS_CLI) --create-site --site-id=space --site-name=Starward --hosts="$$host" --language=en \
		--template-set=magazine --demo=space $${org:+--org-id="$$org"} || exit 1; \
	sh scripts/google.sh; \
	if [ -f .state/baseline ]; then \
		echo "cms-space: the nightly reset still returns to the baseline of $$(cat .state/baseline)," \
			"without this Starward: make baseline to keep it"; fi

# The demo content into an existing CMS website (pacod-cms's `make seed`): the journal, or with
# DEMO=space the space travels. Refused, and nothing written, if the website has articles; a run
# that stopped halfway (a demo picture that could not be stored) is finished by running it again.
# It keeps the website's template set: Starward's layouts only on magazine (else cms-space).
cms-seed: render
	@$(NOT_IN_PRODUCTION)
	@test -n "$(SITE)" || { echo 'usage: make cms-seed SITE=<website id: demo, minimal, space> [DEMO=space]'; exit 2; }
	@$(call runs,cms) || { echo "cms-seed: pacod-cms does not run: add cms to STACK_PRODUCTS (stack.env, or stack.local.env for this machine), then make up" >&2; exit 1; }
	$(CMS_CLI) --seed-demo --site-id="$(SITE)" $(if $(DEMO),--demo="$(DEMO)")

# A seed's new articles into an existing CMS website, and nothing else (pacod-cms's `make
# seed-articles`): no page, menu, section, author or existing article is touched. An article there
# already under its title is skipped; a number taken by another article, or a section, author or
# linked article the website lacks, stops it before anything is written. A dry run unless APPLY=1,
# and allowed on a production stack, since it only adds. SEED_DIR holds a seed.json and the files it
# names (pacod-web's make seed writes one), mounted read-only: the studio's user must be able to read
# them. A studio image without the command would start and do nothing, so its jar is looked into
# first, in a one-off container of the same image. The studio runs as the user who runs make
# (overlays/cms.yml), so CMS files that belong to anyone else (an import or a restore that kept
# another machine's owners) stop it before it fails on its first new picture.
cms-articles: render
	@test -n "$(SITE)" && test -n "$(SEED_DIR)" && test -n "$(ARTICLES)" || { echo 'usage: make cms-articles SITE=<website id> SEED_DIR=<folder> ARTICLES=14,15,16 [APPLY=1]' >&2; exit 2; }
	@test -f "$(abspath $(SEED_DIR))/seed.json" || { echo "cms-articles: $(abspath $(SEED_DIR)) holds no seed.json" >&2; exit 2; }
	@$(call runs,cms) || { echo "cms-articles: pacod-cms does not run: add cms to STACK_PRODUCTS (stack.env, or stack.local.env for this machine), then make up" >&2; exit 1; }
	@other=$$(if [ -d .state/cms/storage ]; then find .state/cms/storage ! -user "$$(id -u)" 2>&1 | head -n 1; fi); \
	if [ -n "$$other" ]; then \
		echo "cms-articles: the CMS's files are not all yours, though the studio runs as you (overlays/cms.yml): $$other" >&2; \
		echo "  so it stores no new picture (\"Failed to store image file\"). Give them to you; the website keeps running:" >&2; \
		echo "  docker run --rm -v \"$(CURDIR)/.state/cms/storage:/s\" alpine:3.24.3@sha256:be2656061b536c1883c4034790e21d0a09c5aaaf51968b89368a3c0371ea2c9a chown -R \"$$(id -u):$$(id -g)\" /s" >&2; \
		if [ -n "$(APPLY)" ]; then exit 1; fi; \
		echo "  (a dry run writes nothing, so it goes on; APPLY=1 stops here)" >&2; \
	fi
	@jar=$$($(CMS_RUN) --entrypoint unzip cms-studio -l /app/app.jar 2>&1) || \
		{ echo "cms-articles: could not look into the studio's jar (/app/app.jar, with unzip):" >&2; printf '%s\n' "$$jar" | tail -n 5 >&2; exit 1; }; \
	printf '%s\n' "$$jar" | grep -q 'studio/site/SeedArticlesCommand' || \
		{ echo "cms-articles: the studio's image has no --seed-articles (pacod-cms 347ba12, 2026-11-15, on): git pull ../pacod-cms, then make redeploy S=cms-studio" >&2; exit 1; }
	$(CMS_RUN) -v "$(abspath $(SEED_DIR)):/seed:ro" cms-studio $(CMS_ARGS) \
		--seed-articles --site-id="$(SITE)" --seed-dir=/seed --articles="$(ARTICLES)" $(if $(APPLY),--apply)

# ---- stop, remove ---------------------------------------------------------------------------------

# Every target that runs compose renders first: the env files of an older checkout can lack
# variables the compose files now read (compose then fails on, e.g., an empty port).
#
# down stops what runs, whatever stack.env and stack.local.env say now. By compose, with every
# product's files (those STACK_PRODUCTS no longer names too, as clean); then by the project's label
# what compose leaves: a container of a profile that is off (make prune), and every container
# when the configuration does not render (one being edited: an error in it must not keep the
# stack running). The data is kept.
down:
	@docker rm -f pacod-stack-reset >/dev/null 2>&1 || true
	@if [ ! -f .state/secrets.env ]; then :; \
	elif sh scripts/render-env.sh >/dev/null; then $(COMPOSE_ALL) down --remove-orphans; \
	else echo "down: the configuration does not render (above): stopping the containers by their label"; fi; \
	ids=$$(docker ps -aq --filter label=com.docker.compose.project=pacod-stack); \
	if [ -n "$$ids" ]; then docker stop $$ids >/dev/null && docker rm $$ids >/dev/null; fi; \
	nets=$$(docker network ls -q --filter label=com.docker.compose.project=pacod-stack); \
	if [ -n "$$nets" ]; then docker network rm $$nets >/dev/null 2>&1 || true; fi

stop: down

clean:
	@if [ -f .state/env/stack.env ] && $(production); then \
		d=$$(sed -n 's/^STACK_DOMAIN=//p' .state/env/stack.env); \
		if [ "$(YES)" != "$$d" ]; then \
			echo "clean: this is the production stack of $$d: every container, volume and secret would go." >&2; \
			echo "clean: back it up first; to go on, make clean YES=$$d" >&2; exit 1; fi; \
	elif [ "$(YES)" != 1 ]; then \
		printf 'This deletes every container, volume and secret of the stack%s. Continue? [y/N] ' \
			"$$( [ '$(IMAGES)' = 1 ] && echo ', and its images' )"; \
		read ans; [ "$$ans" = y ] || [ "$$ans" = Y ] || { echo "clean: nothing removed"; exit 1; }; fi
	@# The scheduler is not one of the project's containers (scheduler).
	@docker rm -f pacod-stack-reset >/dev/null 2>&1 || true
	@# With its secrets the project is taken down by compose, from freshly rendered env files
	@# (compose also knows its images), with every product's files, those STACK_PRODUCTS leaves out
	@# too; without them (a run that failed half-way) by its label. What compose leaves (a container
	@# whose service is in a profile that is off, make prune) goes by its label as well.
	@if [ -f .state/secrets.env ] && sh scripts/render-env.sh; then \
		$(COMPOSE_ALL) down --volumes --remove-orphans $(if $(filter 1,$(IMAGES)),--rmi all); \
	fi; \
	ids=$$(docker ps -aq --filter label=com.docker.compose.project=pacod-stack); \
	if [ -n "$$ids" ]; then docker rm -f $$ids >/dev/null; fi
	@# Volumes of services the compose files no longer define (an optional profile that was on,
	@# a component removed since) are not removed by down: every volume of the project is.
	@vols=$$(docker volume ls -q --filter label=com.docker.compose.project=pacod-stack); \
		if [ -n "$$vols" ]; then docker volume rm $$vols >/dev/null; fi
	@if [ "$(IMAGES)" = 1 ]; then docker image rm $(TOOLS) $(SHOTS) $(RESET) >/dev/null 2>&1 || true; fi
	@# The choice of images goes with the rest, and make up on a new stack builds.
	@case "$$(cat .state/images-from 2>/dev/null)" in "hub "*) \
		echo "clean: this stack ran the published images: start a new one with make up-hub (make up would build every image)";; esac
	@rm -rf .state
	@for net in pacod-admin-net pacod-net; do \
		if [ -z "$$(docker ps -aq --filter network=$$net)" ]; then \
			docker network rm $$net >/dev/null 2>&1 || true; fi; done
	@# The models are not the project's (external): kept unless MODELS=1, and not while another
	@# stack (pacod-ap's own) still mounts them.
	@if [ "$(MODELS)" = 1 ]; then \
		if [ -n "$$(docker ps -aq --filter volume=$(HF_CACHE))" ]; then \
			echo "clean: $(HF_CACHE) is still mounted by another stack; kept" >&2; \
		else docker volume rm $(HF_CACHE) >/dev/null 2>&1 || true; echo "clean: the models removed"; fi; \
	else echo "clean: the models ($(HF_CACHE)) are kept; MODELS=1 deletes them"; fi
	@echo "clean: done"

remove: clean

# ---- look -----------------------------------------------------------------------------------------

build: network tools init render
	@case $$(cat .state/images-from 2>/dev/null) in "hub "*) \
		echo "build: this stack runs the published images (make up-hub), so there is nothing to build;" \
			"make up-build builds the checkouts' and starts the stack with them" >&2; exit 1;; esac
	@sh scripts/build.sh

# docker compose on the stack's project, for what the targets here do not do (a deployment's
# migration: make dc ARGS="up -d --wait pacod-postgres").
dc: render
	@test -n "$(ARGS)" || { echo 'usage: make dc ARGS="<compose arguments>"' >&2; exit 2; }
	$(COMPOSE) $(ARGS)

status ps: render
	@$(COMPOSE) ps --format 'table {{.Name}}\t{{.Status}}'

logs: render
	$(COMPOSE) logs -f --tail=200 $(S)

config: render
	@$(COMPOSE) config -q && echo "config: the stack's compose files are valid"

urls: render
	@$(LOAD_STACK_ENV); \
	on() { case ",$$STACK_PRODUCTS," in *,$$1,*) ;; *) return 1 ;; esac; }; \
	addon() { case ",$${STACK_ADDONS:-monitoring,testing,mail-sink}," in *,$$1,*) ;; *) return 1 ;; esac; }; \
	echo ""; \
	echo "pacod stack: $$STACK_URL_SCHEME://<name>.$$STACK_DOMAIN$${STACK_URL_PORT:+:$$STACK_URL_PORT}"; \
	echo ""; \
	echo "  Home (every product)        $$STACK_ORIGIN"; \
	if on ap; then echo "  App (pacod-ap)              $$AP_ORIGIN"; fi; \
	if on gw; then \
		echo "  Gateway console (pacod-gw)  $$GW_CONSOLE_ORIGIN"; \
		echo "  Gateway API (OpenAI)        $$GW_API_ORIGIN/v1"; \
		if [ -n "$$STACK_GW_ADMIN_URL" ]; then \
			echo "  Gateway management (other machines) $$STACK_GW_ADMIN_URL/api/v1, for $$STACK_GW_ADMIN_ALLOW_CIDRS"; fi; \
		if on ap; then echo "  Gateway MCP (tools)         $$GW_API_ORIGIN/mcp (TOOLS_GW_KEY in .state/bootstrap.env)"; fi; \
	fi; \
	if on cms; then \
		echo "  CMS studio (pacod-cms)      $$CMS_STUDIO_ORIGIN"; \
		echo "  CMS demo website            $$CMS_DEMO_ORIGIN"; \
		echo "  CMS minimal website         $$CMS_MINIMAL_ORIGIN"; \
		echo "  CMS space website           $$CMS_SPACE_ORIGIN"; \
	fi; \
	if on kb; then echo "  Knowledge base (pacod-kb)   $$KB_ORIGIN"; fi; \
	if on bench; then echo "  Benchmark (pacod-benchmark) $$BENCH_ORIGIN"; fi; \
	if on broker; then \
		echo "  Broker (pacod-broker)       $$BROKER_ORIGIN"; \
		echo "  Broker API (discovery)      $$BROKER_API_ORIGIN/v1"; \
	fi; \
	if on agg; then \
		echo "  Aggregator (pacod-aggregator) $$AGG_CONSOLE_URL"; \
		echo "  Aggregator API (catalogue)  $$AGG_API_ORIGIN/v1"; \
	fi; \
	if on ap; then echo "  Agents API (pacod-ap)       $$AP_AGENTS_ORIGIN/v1, MCP at /mcp"; fi; \
	echo "  Identity (pacod-id)         $$PACOD_ID_ISSUER/admin"; \
	if [ -n "$$STACK_ID_INTERNAL_URL" ]; then \
		echo "  pacod-id, internal (other machines) $$STACK_ID_INTERNAL_URL, for $$STACK_ID_INTERNAL_ALLOW_CIDRS"; fi; \
	if addon monitoring; then echo "  Grafana                     $$GRAFANA_ORIGIN"; fi; \
	if addon mail-sink; then echo "  Mail (every mail sent)      $$MAIL_ORIGIN"; fi; \
	echo ""; \
	echo "  Sign in everywhere as       $$STACK_ADMIN_EMAIL"; \
	echo "  Password                    $$STACK_ADMIN_PASSWORD"; \
	echo ""; \
	if [ "$$STACK_RESET" = true ]; then \
		echo "  Every change is undone every day at $$STACK_RESET_TIME $$STACK_RESET_TIMEZONE (make reset: now)"; \
		echo "  back to the baseline of $$(cat .state/baseline)"; \
	elif [ -n "$$STACK_RESET_TIME" ]; then \
		echo "  No nightly reset yet: make baseline keeps the data as it is now as the state to return to"; \
	else \
		echo "  No nightly reset (STACK_RESET_TIME is empty)"; fi; \
	echo ""

# The home page's screenshots (home/screenshots/), taken from the running stack as its admin.
shots: network render
	@docker image inspect $(SHOTS) >/dev/null 2>&1 || docker build -q -t $(SHOTS) tools/shots/ >/dev/null
	@echo "shots: home/screenshots/"
	@docker run --rm --network pacod-net --user $$(id -u):$$(id -g) -e HOME=/tmp \
		-v "$(CURDIR):/work" --env-file .state/env/stack.env $(SHOTS) python3 -I /work/scripts/shots.py

# /etc/hosts lines for the host names the edge answers: at 127.0.0.1, for this machine, or at
# ADDR=<the server's address>, for the other machines of a stack on a local server without DNS.
# Not for a stack on localhost: browsers send *.localhost to their own machine whatever /etc/hosts
# says, so another machine reaches it through an SSH tunnel (README).
hosts:
	@addr="$(or $(ADDR),127.0.0.1)"; \
	case $$addr in *[!0-9A-Fa-f.:]*) echo "hosts: ADDR=$$addr is not an IP address" >&2; exit 2 ;; esac; \
	set -a; . "$(CONFIG)/stack.env"; [ ! -f "$(CONFIG)/stack.local.env" ] || . "$(CONFIG)/stack.local.env"; set +a; \
	case $$addr:$$STACK_DOMAIN in 127.*:localhost | ::1:localhost) ;; *:localhost) \
		echo "hosts: STACK_DOMAIN is localhost, which browsers resolve to their own machine whatever" \
			"/etc/hosts says: from another machine, use an SSH tunnel (README: A stack on a local server)" >&2; \
		exit 2 ;; esac; \
	sd=$${STACK_SITE_DOMAIN:-$$STACK_DOMAIN}; \
	echo "# pacod stack: add to /etc/hosts for browsers that do not resolve *.$$STACK_DOMAIN and *.$$sd"; \
	if [ "$$STACK_DOMAIN" != localhost ]; then echo "$$addr $$STACK_DOMAIN"; fi; \
	for h in id app chat console gw $${STACK_STUDIO_SUBDOMAIN:-studio} kb bench broker broker-api agg agg-api agents grafana mail prometheus; do \
		echo "$$addr $$h.$$STACK_DOMAIN"; done; \
	for h in $${STACK_CMS_SUBDOMAIN:-cms} $${STACK_CMS_MINIMAL_SUBDOMAIN:-minimal} $${STACK_CMS_SPACE_SUBDOMAIN:-space}; do \
		echo "$$addr $$h.$$sd"; done
