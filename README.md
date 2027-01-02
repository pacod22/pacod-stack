# pacod-stack

[![Release](https://img.shields.io/github/v/release/pacod22/pacod-stack?label=release)](https://github.com/pacod22/pacod-stack/releases/latest)

The whole pacod stack on one machine: identity (pacod-id), the AI gateway (pacod-gw), the agent
platform (pacod-ap), the CMS (pacod-cms), the knowledge base (pacod-kb), the gateway's
benchmarks (pacod-benchmark), the discovery broker (pacod-broker) and model data from the vendors'
own pages (pacod-aggregator), working together as one
platform. One configuration file, one `make`.

**Status:** the badge shows the current official release. The eight pacod products and pacod-stack are
released together, under one version number. They are before version 1.0: settings and interfaces may still
change between releases. New work goes on the branch `development` ([how releases work](#releases)).

```sh
make up-hub    # start from the published images on Docker Hub, bootstrap; prints the addresses
               # and the admin's password
make up-build  # the same with images built here from the eight checkouts (the first time 30 to 60 minutes)
make up        # start again with the images of the last of these two
make verify    # check that everything works together
make reset     # undo every change: back to the baseline (also every night, 05:00 UTC by default)
make down      # stop (data is kept)
make start     # start it again quickly: no new images, bootstrap or seed
make redeploy S=ap-api   # rebuild (or pull) and recreate only the named services (restart S=… restarts them)
make clean     # remove everything the stack made (IMAGES=1: its images too; MODELS=1: the models too)
make shots     # retake the home page's screenshots from the running stack
```

Then open **https://demo.pacod.io** (or, for a stack on your machine, http://localhost:8800):
the stack's home page, with every product, what it is, a screenshot, and the links to its
administration and its websites.

## What you need

- Docker with Compose 2.26 or newer, and make. Everything else (secret generation, the
  bootstrap, the checks) runs in containers.
- The eight products' repositories checked out next to this one, all nine at the same release
  ([Releases](#releases)):

  ```sh
  mkdir pacod && cd pacod
  for r in pacod-stack pacod-id pacod-gw pacod-ap pacod-cms pacod-kb pacod-benchmark pacod-broker pacod-aggregator; do
    git clone --branch v0.6.0 https://github.com/pacod22/$r.git
  done
  ```

  ```
  pacod/
    pacod-stack/   (this)
    pacod-id/  pacod-gw/  pacod-ap/  pacod-cms/  pacod-kb/  pacod-benchmark/  pacod-broker/
    pacod-aggregator/
  ```

- Memory: 8 GB for Docker (Docker Desktop's default setting); the whole stack with the real
  embedding model uses about 5 GiB (measured before pacod-benchmark joined: it and the gateway's
  load agent and load mock add under 100 MiB at rest). Below that, the default `EMBEDDINGS_BACKEND=auto`
  picks a light stand-in (about 4 GiB).
- Disk: about 25 GiB, of which 19 GB are images (4 GB to download when you take the published ones) and
  5 GB models. Building the images yourself takes about 18 GB more, for the build cache. A production
  stack of some products without the add-ons takes much less ([Production](#production), "The smallest
  footprint").

### Published images, or your own

The products' images come from one of two places, and you choose with the command that starts the stack
(both commands are newer than release 0.6.0: until the next release they are on `development` only):

| | Images | Use it |
|---|---|---|
| `make up-hub` | the published ones, `pacod22/<image>:0.6.0` on Docker Hub; no product is built | to run a release |
| `make up-build` | built here from the eight checkouts as they are, one service at a time (three Rust workspaces, a Maven build, several Python images, three SvelteKit apps): 30 to 60 minutes the first time, later only what changed | to run your own changes, or `development` |

- **The stack remembers the choice** (`.state/images-from`): `make up`, `make start`, `make bootstrap`,
  `make redeploy` and the nightly reset go on with it. `make up` on a new stack builds what is missing, and
  after `make clean` a stack is new: start it with `make up-hub` again if it ran the published images.
- **Both need the eight checkouts**, because the compose files and much of the configuration come from
  there. `make up-hub` runs the release that `HUB_VERSION` in the [Makefile](Makefile) names, so keep the
  checkouts at that release, or close to it on `development`. Where a checkout has newer commits,
  `make up-hub` names it at the end: that code does not run. Another release:
  `make up-hub HUB_VERSION=<version>`.
- **The images are there before anything is stopped.** When a pull or a build fails, the stack keeps running
  as it was. If it ran its own builds, those finished before a failed `make up-build` are already the new
  ones, though, and the next start takes them: repair the build and run it again first.
- **You can switch at any time**, and the data stays. Going from newer code to an older release is a downgrade,
  though: a product whose database newer code has already migrated may refuse to start. Make a backup first
  ([Backups](#backups)).
- Without sign-in, Docker Hub allows 100 pulls an hour from one address. The whole stack takes about 50, and
  `docker login` raises the limit.
- Two small images of the stack's own (its tools and the nightly reset's) are built here either way.
- The images of the other choice stay on the disk. `docker image prune -a` removes them, and with them every
  other image on the machine that no container uses, so run it while the stack is up.

## The addresses

Everything is behind one Caddy, as host names under `STACK_DOMAIN` (stack.env: `demo.pacod.io`):

| Address | What |
|---|---|
| https://demo.pacod.io | the stack's home page: every product, with its links ([home/](home/)) |
| https://app.demo.pacod.io | the agent platform (pacod-ap): chat and its admin console |
| https://console.demo.pacod.io | the gateway console (pacod-gw): providers, models, keys, usage |
| https://gw.demo.pacod.io/v1 | the gateway's OpenAI-compatible API |
| https://gw.demo.pacod.io/mcp | the gateway's governed MCP server: the approved tools of the tool servers an organisation registers (here pacod-ap's, as `pacod-ap__list_agents` and so on) that a key's bundles grant, and pacod-broker's discovery tools. It takes a gateway key, such as `TOOLS_GW_KEY` in `.state/bootstrap.env`. The gateway's A2A proxy is at `/a2a/<name>`; no service in the stack speaks A2A yet, so no remote agent is registered |
| https://studio.demo.pacod.io | the CMS studio (pacod-cms; `STACK_STUDIO_SUBDOMAIN`) |
| https://cms.pacod-sites.net | a CMS demo website, "Demo Journal" (also "Demo Notes" at minimal.pacod-sites.net and "Starward", the space travels, at space.pacod-sites.net): the websites have a domain of their own, `STACK_SITE_DOMAIN` (below), or with `STACK_SITE_DOMAIN_SHARED=true` the stack's, cms.demo.pacod.io; the subdomains are `STACK_CMS_SUBDOMAIN`, `STACK_CMS_MINIMAL_SUBDOMAIN` and `STACK_CMS_SPACE_SUBDOMAIN` |
| https://kb.demo.pacod.io | the knowledge base (pacod-kb) |
| https://bench.demo.pacod.io | benchmarks of the gateway (pacod-benchmark): suites, runs, comparisons; published reports show in the gateway console |
| https://broker.demo.pacod.io | the discovery broker's console (pacod-broker): resources, providers, reputation, leases |
| https://broker-api.demo.pacod.io/v1 | the broker's public API: `POST /v1/discover`, announcements, MCP at `/mcp` |
| https://agg.demo.pacod.io | the aggregator's console (pacod-aggregator): vendors, their pages, runs, the catalogue |
| https://agg-api.demo.pacod.io/v1 | the aggregator's catalogue: models, parameters and prices. It takes a token. |
| https://agents.demo.pacod.io/v1 | pacod-ap's offered agents as an OpenAI-compatible API (an agent's slug is the model), and their reference facts over MCP at `/mcp`; both need a pacod-id token, and pacod-broker lists them. The starter agent is offered there out of the box (`AP_BROKER_OFFER`) |
| https://id.demo.pacod.io/admin | identity administration (pacod-id) |
| https://grafana.demo.pacod.io | dashboards of every product |
| https://mail.demo.pacod.io | every mail the stack sends (invitations, confirmations) |
| https://prometheus.demo.pacod.io | the metrics, for ad-hoc queries |

Sign in anywhere as `STACK_ADMIN_EMAIL` (default `admin@pacod.demo`); the password is in
`stack.local.env`, or generated and shown by `make urls`. One sign-in covers every product.

### The CMS's demo websites

The studio creates its three demo websites, with their sections, authors, articles and pictures,
**on its first start only, while it has no website at all**: "Demo Journal" (the editorial
template set), "Demo Notes" (minimal) and "Starward" (magazine). Starward is the showcase: an
image-led magazine with a full-width cover story, 24 long-form articles illustrated with NASA
photographs, its own pages, menus and journal issues, and five invented advertisers with animated
HTML5 creatives. A website whose demo content failed then stays empty, and is never filled again by
itself. `make up` starts the images it finds and never rebuilds them, so after pulling the
repositories run `make up-build` instead: the studio's image carries the demo content, the template
sets and the seeds. (When only one product changed, `make redeploy S="<service>..."` rebuilds and
recreates just those services; see [Re-deploying](#re-deploying).)

- **From scratch**, every website with its content (this also deletes the accounts, keys and
  data of every product; stack.env and stack.local.env stay): pull the eight repositories, then
  `make clean` and `make up-build`.
- **Keeping the data**: pull, `make up-build`, then fill each empty website:
  `make cms-seed SITE=demo`, `make cms-seed SITE=minimal` and `make cms-seed SITE=space DEMO=space`.
  It refuses a website that has articles and writes nothing then. It keeps the website's template
  set, so Starward gets its design only in a `space` website that is already on magazine; any
  other is replaced as below.
- **Starward on a stack started before it, or with its earlier version** (on the editorial set,
  without the photographs; `make verify` says "Starward renders on the magazine set: FAIL"): demo
  content goes only into a website without articles, so the old one goes first.
  1. Pull pacod-cms, then `make up-build`.
  2. In the studio, open Starward, *Settings → Delete this website*, and type its id, `space`.
  3. Wait three minutes, until the id is free again, then `make cms-space`. It creates Starward on
     the magazine set in the demo websites' organisation (`ORG=org_...` another).
  4. `make baseline`. Until then `make reset`, and the nightly reset at `STACK_RESET_TIME`, bring the
     old Starward back: keep the whole procedure clear of that time. `make baseline` keeps
     everything else as it is at that moment too, so run it right after the step above.

**New articles into a website** that has content already, a production stack's included:
`make cms-articles SITE=<website id> SEED_DIR=<folder> ARTICLES=14,15,16` reports what it would add,
and `APPLY=1` adds it. The folder is a seed, a `seed.json` with the files it names, such as the one
pacod-web's `make seed` builds; pacod-web's `make blog-add` runs this target when its website's CMS
runs on the stack. Only the articles named are written, with their new tags and the pictures the
website lacks. No page, menu, section, author or existing article changes, an article already
there is skipped, and a number taken by another article stops it before anything is written. It
needs a studio image built from pacod-cms 347ba12 or later, and says so otherwise. The studio runs
as the user who runs make, so it also needs the CMS's files (`.state/cms/storage`) to be that
user's: files with another owner, from an import or a restore that kept them, stop `APPLY=1` with
the command that gives them to you.

### HTTPS on a domain

With `STACK_TLS_CERT` and `STACK_TLS_KEY` set, the stack answers on HTTPS (`STACK_HTTPS_PORT`, 443)
with that one certificate, and plain HTTP (`STACK_HTTP_PORT`, 80) only redirects to it. What it
needs:

- **The websites' domain:** `STACK_SITE_DOMAIN`, another registrable domain than `STACK_DOMAIN`'s
  (`pacod-sites.net` in these examples; not `sites.pacod.io`). A website runs its owner's
  script, which on the studio's registrable domain could set cookies the studio and the sign-in
  receive: the studio refuses to start then, and `make up` stops before it when it can tell.
  Or `STACK_SITE_DOMAIN_SHARED=true`, for a stack whose websites are all trusted: the websites then
  answer under `STACK_DOMAIN` itself (`cms.demo.pacod.io`), the studio starts with a warning, and
  the certificate and DNS need no other name. Over HTTPS only (stack.env.example says what it costs).
  Without the CMS ([Only some products](#configuration-stackenv-and-stacklocalenv)) neither is needed.
- **DNS:** `demo.pacod.io`, `*.demo.pacod.io` and `*.pacod-sites.net` pointing at the server.
  Before the DNS is set, `make hosts` prints `/etc/hosts` lines to try it on the server itself, and
  `make hosts ADDR=<the server's address>` the lines for another machine.
- **The certificate:** one for `demo.pacod.io`, `*.demo.pacod.io` and `*.pacod-sites.net`, full
  chain, in [certs/](certs/README.md). The files there now are self-signed placeholders: the edge starts,
  but browsers warn and the products' sign-in fails until the real ones replace them. They
  are not committed.
- **Ports 80 and 443** free on the server (`STACK_BIND=0.0.0.0`: every interface).

Published beyond this machine (`STACK_BIND` not a loopback address), the stack closes what is only
safe on a laptop: the mail viewer (it shows every reset and invitation link), Prometheus and
Grafana (a viewer can query Prometheus through it) ask for the admin's email and password, the
gateway console's `/grafana` answers 403, the home page does not name the admin, and the app's
dev tokens (sign-in without a password) are off, so `make verify` skips its chat turn. The app runs
in production mode (pacod-ap's `APP_ENV`). The
products' own administration (pacod-ap's `/monitoring` included) is behind their sign-in as
always.

### A stack on this machine only

In stack.env, or in stack.local.env to leave stack.env as the server's: `STACK_DOMAIN=localhost`,
`STACK_TLS_CERT=` and `STACK_TLS_KEY=` (empty), `STACK_HTTP_PORT=8800`, `STACK_BIND=127.0.0.1`. Then
everything is plain HTTP at http://<name>.localhost:8800 (browsers and curl resolve `*.localhost`
to 127.0.0.1 without DNS; Safari may not: use another browser, or add `make hosts`'s lines to
`/etc/hosts`).

To work on some of the products only, set `STACK_PRODUCTS` there as well, e.g. `STACK_PRODUCTS=gw,cms`
([Only some products](#configuration-stackenv-and-stacklocalenv)): the first `make up` builds fewer
images, and the stack takes less of Docker's memory.

### A stack on a local server, without DNS

A server on the local network (192.168.1.50 in these examples) with no DNS names of its own. The
containers need no DNS either way: they reach every address through the edge, whose network
aliases are those names. Only the browsers have to find the server. HTTPS is not an option here:
the products verify the certificate when they reach the sign-in at its public address, so a
self-signed one makes sign-in fail ([certs/](certs/README.md)).

**Through an SSH tunnel**, for one person or a few. The server keeps the settings of
[a stack on this machine only](#a-stack-on-this-machine-only), and every user runs

```sh
ssh -N -L 8800:127.0.0.1:8800 user@192.168.1.50
```

then opens http://localhost:8800, http://app.localhost:8800 and so on, as on the server. The
stack is still bound to the loopback address, so it keeps what a stack published beyond the
machine closes: the mail viewer, the dev tokens, `make verify`'s chat turn. Browsers treat
localhost as a secure context, so everything works as on a laptop.

**Under wildcard DNS names**, for everyone on the network. Services such as nip.io and sslip.io
answer `*.192.168.1.50.nip.io` with 192.168.1.50, with nothing to set up. In stack.local.env on the
server, then `make up`:

```sh
STACK_DOMAIN=192.168.1.50.nip.io
# Another registrable domain than STACK_DOMAIN's, which plain HTTP requires: hence the other service.
STACK_SITE_DOMAIN=192.168.1.50.sslip.io
STACK_TLS_CERT=
STACK_TLS_KEY=
STACK_HTTP_PORT=80
STACK_BIND=0.0.0.0
```

The addresses are then http://192.168.1.50.nip.io, http://app.192.168.1.50.nip.io and so on
(`make urls`). The clients need the internet to resolve them, and some routers drop public DNS
answers that point at a private address (DNS rebinding protection). Without either, use made-up
names (`STACK_DOMAIN=demo.lan`, `STACK_SITE_DOMAIN=sites.lan`) and add `make hosts
ADDR=192.168.1.50`'s lines to `/etc/hosts` on every client. A hosts file has no wildcards, so a
website made in the CMS studio later needs a line of its own.

Under these names:

- The stack is published beyond the server (`STACK_BIND` not a loopback address), so it closes what
  [HTTPS on a domain](#https-on-a-domain) lists: the mail viewer, Prometheus and Grafana ask for
  the admin's sign-in, and `make verify` skips its chat turn.
- Plain HTTP on a name other than localhost is not a secure context. The products' sign-in cookies
  are Secure only over HTTPS, so sign-in works, but pacod-ap's chat page calls `crypto.randomUUID()`,
  which browsers offer only in a secure context: expect it to fail there. The tunnel avoids that; so does
  Chrome's `chrome://flags/#unsafely-treat-insecure-origin-as-secure` with the app's address.
- A stack that already has data under another domain needs `make clean` first: the bootstrap
  registered every address with the old one (stack.env.example).
- The server's firewall must let the port through.

### Google Search and Analytics

The home page and Starward can each be verified in Google Search Console and counted by Google
Analytics, set in stack.env (empty: nothing of Google's on the page, the default):

| stack.env | |
|---|---|
| `STACK_HOME_GOOGLE_TAG` | the home page's GA4 measurement id (`G-…`, loaded with gtag.js) or Tag Manager container (`GTM-…`) |
| `STACK_HOME_GOOGLE_SITE_VERIFICATION` | the `content` of the home page's Search Console meta tag (the "HTML tag" method) |
| `STACK_STARWARD_GTM_ID` | Starward's Tag Manager container (`GTM-…`): the CMS loads Tag Manager only, so GA4 comes through a Google tag with the measurement id inside the container |
| `STACK_STARWARD_GOOGLE_SITE_VERIFICATION` | the `content` of Starward's Search Console meta tag |

`make up` stops on a value that is not of Google's shape. The home page's apply on `make up`
(the edge is recreated). Starward's are written into its settings in the CMS by `make up`,
`make reset` (so also every night) and `make cms-space`, and show within the CMS's 60-second
cache. stack.env owns those two fields: a value removed there is removed from Starward too.
Instead of the two verifications, a Search Console domain property (a DNS TXT record on the
registrable domain) covers both hosts. Each CMS website answers its own `/robots.txt` and
`/sitemap.xml`, which Search Console takes for Starward. The home page answers its own too
([home/robots.txt](home/robots.txt), [home/sitemap.xml](home/sitemap.xml)), and
[/llms.txt](home/llms.txt): the stack and its addresses for a language model
([llmstxt.org](https://llmstxt.org)). They are templates like the page, with the stack's addresses.

## The nightly reset

Every day at `STACK_RESET_TIME` (stack.env, default `05:00`) in `STACK_RESET_TIMEZONE` (default
`UTC`) the stack undoes every change made to it: accounts, agents, articles, documents, keys,
settings. Every product's data goes back to the **baseline**, and the products are unavailable for
a few minutes meanwhile. The home page announces it in a band under its header, with the time in
the visitor's own zone and how long until the next reset; `make urls` says it too.

- **The baseline** is the stack's data at one moment: the first `make up` of a fresh stack keeps
  what it made, once the CMS has written its demo websites. `make baseline` keeps the data as it is
  now instead, e.g. on a stack that existed before the reset did (it has no baseline, and no
  nightly reset until it gets one), or after adding content every visitor should find. For the
  original state from scratch: `make clean`, `make up`.
- **What it holds**: every data volume of the stack (PostgreSQL, MongoDB, Qdrant, ClickHouse,
  Redis, the knowledge base's and the app's files, Grafana, Alertmanager), the CMS's files
  (`.state/cms/storage`) and the bootstrap's credentials. Not the models, Prometheus's metrics or
  the edge's own data, nor the gateway's response cache, which is kept in memory only: every reset
  empties it. It is kept, compressed, in the Docker volume `pacod-stack-baseline`;
  `make clean` deletes it with the rest.
- **Benchmarks** go back too: pacod-benchmark's runs, its schedules, the gateways, agents and
  settings added in its UI, and the reports published to the gateway console. To keep a report,
  download it (its run's page, *Download the report*); the console takes it back by upload
  (*Platform → Testing → Benchmarks*). A baseline from before
  pacod-benchmark joined the stack has no token for it, and its admin has no `bench.admin`: every
  reset's bootstrap makes the token and gives the role again, until `make baseline` keeps both.
- **`make reset`** does the same as the nightly reset, now. Both stop every service but the edge
  (the home page stays up), put the baseline back, start the stack and run the bootstrap again,
  which applies what `stack.local.env` has gained since the baseline (a provider key). The admin's
  password is the baseline's: after changing it, `make baseline` again.
- **The scheduler** is the container `pacod-stack-reset` that `make up` starts (and `make down`
  stops). It is outside the compose project, since a reset stops the project, runs `make reset`
  from this checkout through Docker's socket, and logs to `docker logs pacod-stack-reset`. It skips a
  night when the stack is not running, or when the machine was asleep at the time (a laptop).
- **Off**: `STACK_RESET_TIME=` (empty), then `make up`.

## Configuration: stack.env and stack.local.env

`stack.env` is the configuration. It sets the domains (the stack's and the websites') and ports,
the certificate, the first administrator's email, the products that run (`STACK_PRODUCTS`), the
nightly reset's time, the optional components
(`STACK_PROFILES`), the models each product uses, whether pacod-ap's starter agent is
offered on pacod-broker (`AP_BROKER_OFFER`), the embedding backend and the log directory. Run `make up` after a change. Git
ignores it: the first `make` copies it from `stack.env.example`, the committed template; change
the template only for what every machine should get.

`stack.local.env` holds this machine's secrets, the admin's password and the LLM provider keys,
and what this machine runs differently from `stack.env`, such as a stack on localhost or other
products. Git ignores it. It is read after `stack.env`, and what it sets wins:

```sh
# stack.local.env
STACK_ADMIN_PASSWORD=a-long-passphrase
ANTHROPIC_API_KEY=sk-...
# This machine runs the gateway and the CMS only, whatever stack.env says.
STACK_PRODUCTS=gw,cms
```

**Only some products.** `STACK_PRODUCTS` names the products that run, separated by commas
without spaces: `gw`, `ap`, `cms`, `kb`, `bench`, `broker` and `agg` (or the repositories'
names). Empty, or `all`, means every product. pacod-id, the edge and PostgreSQL always run, Qdrant
while pacod-ap or pacod-kb does, and the add-ons as `STACK_ADDONS` says (below). A product brings
what it needs:

- `ap` needs the gateway.
- `kb` needs the gateway and pacod-ap, because the embeddings service comes with pacod-ap.
- `bench` needs the gateway.

For example, `STACK_PRODUCTS=gw,cms` runs the gateway and the CMS, and `STACK_PRODUCTS=cms` runs the
CMS without its AI features.

Set in `stack.local.env`, it applies to this machine only: a laptop can run `STACK_PRODUCTS=cms`
while the server's `stack.env` runs every product. An empty `STACK_PRODUCTS=` there also wins and
means every product; to keep `stack.env`'s choice, leave the line out of `stack.local.env` or comment
it out.

`make up` gets the images of only those products, and starts, bootstraps and seeds them alone. It removes the other products'
containers, but their data stays in their volumes until they come back. `make verify`, `make urls`,
`make shots` and the home page cover only what runs. Without the CMS, neither `make up` nor
`make preflight` checks its websites' domain (`STACK_SITE_DOMAIN`), and the certificate only needs
to cover `*.STACK_DOMAIN`. These stay as they are:

- The edge keeps every product's site, so one that does not run answers 502.
- Prometheus keeps every product's scrape jobs, so their targets show down.
- All eight checkouts are still needed, because the shared layer mounts files from each.

After changing `STACK_PRODUCTS`, run `make up`, not `make start`: a product that comes back may need
its images and its credentials from the bootstrap. A baseline holds the data of the products
that ran when it was taken. After adding one, run `make baseline`, or the nightly reset leaves that
product's data as it is.

**Only some add-ons.** `STACK_ADDONS` names the add-ons that run: what no product needs to work.
Empty, or `all`, means every add-on, as before; `none` means none. What a product that runs cannot
do without runs anyway, and `make up` says so:

| Add-on | What runs | Without it |
|---|---|---|
| `monitoring` | Prometheus, Alertmanager, Grafana, the trace collector (pacod-otel) and the exporters | the gateway sends no traces; the consoles' Monitoring and Metrics pages say that they are not set up; `grafana.` and `prometheus.` answer 502 |
| `testing` | the gateway's tester, the load tests' agent and mock, and the mock provider (gw-mock) | the gateway console's Testing page says that testing is not set up. Kept while pacod-benchmark runs (it drives the agent and the mock); a demo stack keeps the mock provider, which its gateway answers through without a provider key |
| `mail-sink` | the mail sink (pacod-mailpit, `mail.`) | nothing changes, as long as `STACK_SMTP_HOST` names a mail server: without one every mail goes to the sink, so it runs whatever `STACK_ADDONS` says |

The gateway's private-address allow-lists name only the mocks that run. `make verify` checks that
what is left out does not run, and skips its checks of Prometheus and Grafana without monitoring.
After a change, run `make up`: it removes the containers of what is left out, and their data stays
in their volumes. Like `STACK_PRODUCTS`, it can be set for one machine in `stack.local.env`.

**Optional components** (`STACK_PROFILES`, comma-separated):

- `ingestion` runs the app's document ingestion service and loads the starter agent's knowledge
  base (its corpus); without it the starter agent answers from its reference facts only. It is a
  ~10 GB image and may use 7 GiB of memory, so it wants 16 GiB for Docker.
- `kb-levels` is accepted and ignored. It once added the knowledge base's organisations,
  workspaces and private spaces, `kb-api` ([pacod-kb/docs/levels.md](../pacod-kb/docs/levels.md)),
  which now run whenever the knowledge base does. What is published
  there for AI agents is a tool server the gateway may reach, `http://kb-api:8000/mcp`
  ([pacod-kb/docs/agents.md](../pacod-kb/docs/agents.md): registering it), and is announced on
  pacod-broker while that runs. For pacod-ap's agents to read a person's private space too, where
  its owner has switched that on, the gateway must learn whom a call is made for. In the gateway's
  console, give the key `pacod-api` the user token audience `pacod-api`, and have that tool server
  told who is asking. Then set `GATEWAY_USER_TOKENS=true` in the deployment's
  `env/ap.container.env` and run `make up`. In this order: without the audience the gateway refuses
  every tool call of a signed-in person, which `make verify` points out.

**The embedding backend is fixed at the first `make up`**: the stored vectors depend on it, so
switching between `bge` and `hash` later needs `make clean`. The downloaded models live in the
external volume `pacod-hf-cache` (shared with pacod-ap's own stacks), which `make clean` keeps, so
the next `make up` does not download them again; `make clean MODELS=1` deletes them.

**Logs.** Every product logs the same way ([docs/LOGGING.md](docs/LOGGING.md)): one event per line
on its container's output (`make logs S=<service>`), with the same keys everywhere (`timestamp`,
`level`, `service`, `logger`, `message`), and Docker keeps 5 files of 10 MB per container.
`STACK_LOG_LEVEL` (`debug`, `info`, `warn`, `error`) and `STACK_LOG_FORMAT` (`text` to read,
`json` for a log collector) set every product and the edge's request log; `STACK_LOG_DIR` is where
the app and the CMS also write JSON log files.

<a id="whose-the-files-are"></a>**Whose the files are.** No image of the products runs as root. The
app's Python services, `pacod-embeddings`, `kb-pipeline` and `kb-api` are uid 10001; the CMS runs as
you, who run make. Two one-shots, `ap-volumes` and `kb-volumes`, run before the app and the knowledge
base at every start and then stop: what root owns in their volumes (from images that still ran as
root, or from a backup or baseline of that time) becomes uid 10001's. The log directories under
`STACK_LOG_DIR/ap` stay yours, and get the group 10001 with the right to write.

**LLM providers.** With no key set, every model call goes to the gateway's mock provider: the
stack runs offline and `make verify` is deterministic, but chat answers are canned. Set
`ANTHROPIC_API_KEY` (the app's default models are Anthropic's) and others as you like in
`stack.local.env`, then
`make bootstrap`: the gateway is set up with the real providers.

**Azure OpenAI.** Opt-in, beside the mock or the real providers. In `stack.env` set
`AZURE_OPENAI_ENDPOINT` to the resource's endpoint (`https://<resource>.openai.azure.com`, as the
Azure portal shows it) and `AZURE_OPENAI_DEPLOYMENTS` to its deployments, comma-separated; put one
of its two keys into `stack.local.env` as `AZURE_OPENAI_API_KEY`. A region's address
(`https://<region>.api.cognitive.microsoft.com`, which the portal shows for a resource without a
name of its own) is taken too, but whether Azure's v1 API answers there is not yet confirmed.
`make bootstrap` adds the gateway's provider `azure` and a model `azure/<deployment>` for each
deployment, activated and granted. A deployment the resource lacks, or one the catalogue has no
price for, stays a draft and is named in the output: price it in the gateway's console, then
bootstrap again. On a new stack every deployment is named so once: the gateway gets its prices
only after that, and the bootstrap then activates it a few lines further on. The bootstrap
activates drafts only: a model retired or disabled in the console stays so. Name deployments after
their models (`gpt-5.6-luna`), as the portal does, so that prices and capabilities are found.
Point `AP_PRIMARY_MODEL`, `CMS_AI_MODEL*` or `KB_*` at `azure/<deployment>` to use one.
`make verify` makes one chat completion on the first deployment: with a real resource, a real
call. `AZURE_OPENAI_ENDPOINT=mock` uses the mock provider's emulation of Azure (deployment
`gpt-5.6-luna` unless named), whose models are free; a real endpoint set later turns that off. Unlike the other keys this applies to a production stack's gateway too, whose
providers are otherwise its own: setting the variables is the operator's choice. A resource
reached over a private endpoint is not supported (the gateway's egress allows only the stack's
mocks as private hosts).

**Model data.** The aggregator reads the OpenRouter and LiteLLM lists from the internet. Three mock
providers name a vendor, so the models with real names take their prices and properties from it.
The demo's Anthropic and OpenAI models all call the mock's `claude-mock` and `gpt-mock`, which no
list knows: pacod-ap's demo configuration pins their prices, so they never count as outdated.
Without the aggregator (`STACK_PRODUCTS`) the bootstrap pins the other mock models' prices too, until
it runs.
Offline the catalogue stays empty, and `make verify` warns about that instead of failing.

**The aggregator's model.** It reads the vendors' pages through the gateway. Its console's Settings
can switch it to standalone mode, where it calls a provider itself, without a restart. To offer that
mode, set `AGG_LLM_URL` and `AGG_LLM_MODEL` in `stack.env` and `AGG_LLM_KEY` in `stack.local.env`, then
`make up`. Until a mode is saved on Settings, it then uses standalone mode, and saving that page
stores the mode it shows. The gateway's daily spending cap on its key does not apply in that mode,
so set a limit at the provider.

With an Azure OpenAI resource (above), `AGG_LLM_URL=azure` reads with one of its deployments,
by the resource's own key. `AGG_LLM_MODEL` names the deployment, and `AGG_LLM_KEY` stays empty.
`make up` refuses it without a real `AZURE_OPENAI_ENDPOINT`.

The aggregator reads Azure's own pricing page too, for its Global Standard and Batch prices. Confirm
the page on its console's Pages. A contract's discount, or a Data Zone deployment's higher price,
is the gateway's provider's **price factor** (console: Providers, `azure`): 0.85 for 15% off, 1.1
for Data Zone.
`stack.env.example` lists the settings.

## Deployments: a platform's own configuration

The stack can run a platform whose configuration lives outside this checkout, in a directory of
its own (a repository of that platform's, for example): a **deployment**. The stack reads the
deployment's files instead of its own and adds what the deployment brings to the products; the
products' repositories and this one stay as they are.

```sh
make up STACK_DEPLOYMENT=/srv/acme/platform     # once; the stack remembers it (.state/deployment)
make status                                      # later targets use it without being told
```

What a deployment directory holds (only `stack.env` is required):

| File | What it does |
|---|---|
| `stack.env`, `stack.local.env` | the configuration, as this checkout's two files (`stack.env.example` lists every name); `stack.local.env` keeps the secrets out of the deployment's repository |
| `certs/` | the certificates, in place of this checkout's `certs/`: `STACK_TLS_CERT`'s and those of the deployment's own sites (mounted at `/etc/caddy/tls`). Another directory: its `STACK_CERTS_DIR` ([certs/](certs/README.md#another-directory)) |
| `caddy/*.caddy` | the deployment's own sites on the edge: its other domains, its redirects. Other files there (not `*.caddy`) can be imported by those sites or by a product's hook (`/etc/caddy/deployment/<file>`) |
| `pacod-id.toml` | merged into pacod-id's configuration before the bundles of `id-apps/`: its `[[realm]]` named `pacod` changes the stack's realm (each key it sets: `brand`, `self_signup`, `terms_url`, `google`, ...), its other realms and its clients are added. Trusted as the stack's own file is: `${...}` and sign-ups are allowed |
| `env/<name>.env` | appended to the rendered `.state/env/<name>.env` (`stack`, `id`, `id.container`, `gw`, `ap`, `ap.container`, `cms`, `kb`, `bench`, `broker`, `agg`, or `caddy` for the edge): the last value of a name wins, so it changes any setting the stack renders. `${NAME}` in a value is filled in from the rendered `stack.env` (its own `stack.env` and `stack.local.env` included); a name that is not there stops the render |
| `gateway/platform-config.json` | on a production stack, the gateway configuration `make bootstrap` imports (a platform-config export of pacod-gw's: providers, models, prices). Without it a production stack's gateway keeps what it holds |
| `overlays/<product>.yml` | added to that product's compose files after the stack's own overlay (`id`, `gw`, `ap`, `exporters`, `cms`, `kb`, `bench`, `broker`, `agg`); `overlays/platform.yml` to the shared layer; `overlays/deployment.yml` is an include of its own, for services of the deployment's. Paths in them are absolute: `${STACK_CONFIG}` is the deployment directory |

- **One deployment per checkout.** The secrets in `.state` and the data in the volumes are that
  deployment's: `make` with another `STACK_DEPLOYMENT`, or without one on a deployment's stack, is
  refused until `make clean`. `make init` records the deployment when it makes the secrets.
- **The deployment's own sites** read their variables from its `env/caddy.env` (the edge's
  `env_file`), e.g. a second domain's addresses and its `tls` line. The edge's network aliases for
  their host names, so that containers reach them through the edge, go in `overlays/platform.yml`.
- **A service of the deployment's that calls an internal listener** (pacod-id's `:8071`, the
  gateway's management API) joins `pacod-admin-net` and says so with the label
  `io.pacod.stack.admin-net: caller` in `overlays/deployment.yml`. `make verify` fails on any other
  container it finds there.
- **Checked as the stack's own are:** `make id-check` runs pacod-id's checks on the merged
  configuration, and `make config` compose's on the merged compose files.
- Without `STACK_DEPLOYMENT` nothing changes: this checkout's `stack.env`, `certs/` and `id-apps/`.

## Production

`STACK_MODE=production` (in a deployment's `stack.env`, usually) is for a stack that holds real
data, not a showcase:

| | demo (the default) | production |
|---|---|---|
| The nightly reset | at `STACK_RESET_TIME` | none: `STACK_RESET_TIME` must be empty; `make baseline` and `make reset` refuse |
| Demo content | the CMS's demo websites; the app's starter facts and dev users (`make seed`) | none: `make seed` makes the app's tables only; `make cms-space` and `make cms-seed` refuse (`make cms-articles` only adds, and works) |
| The app's dev tokens | on a stack kept on this machine | off |
| The app's mode (pacod-ap's `APP_ENV`) | `development` on a stack kept on this machine, `production` when published | `production` |
| The CMS's Spring profile | `prod` over HTTPS, `dev` over plain HTTP | `prod` (`make preflight` wants HTTPS) |
| Mail | the sink, `mail.<domain>` | `STACK_SMTP_HOST` (`make preflight` wants one): pacod-id and the app send through it |
| The starter agent on pacod-broker | offered (`AP_BROKER_OFFER=platform`) | only what `AP_BROKER_OFFER` says (empty: nothing) |
| `make clean` | asks y/N | refuses unless `YES=<STACK_DOMAIN>` |
| `make preflight` | | also wants HTTPS with a real certificate, `STACK_ADMIN_PASSWORD` set, no reset |
| The gateway's configuration | `make bootstrap` imports pacod-ap's (the mock provider, or the real ones with a key) and gives the mock providers their vendors | its own: only the deployment's `gateway/platform-config.json`, if it has one |

A deployment can still change the products' modes: pacod-cms's `SPRING_PROFILE` in its
`env/cms.env`, the app's `APP_ENV` in its `env/ap.container.env`.
**Taking over another installation's data.** `make init SECRETS_FROM=<file>` takes that
installation's secrets, by the stack's names, before the first start: the keys that seal or hash
stored data must be its own (`PID_KEK`, `PID_TOKEN_PEPPER`, `PGW_KEK`, `PGW_KEY_PEPPER`,
`APP_SECRETS_KEY`, ...). So must the KEKs' ids, which every sealed value names: `PID_KEK_ID` and
`PGW_KEK_ID` (a new stack's are `default`), and the older KEKs or peppers it still reads with
(`PID_KEK_OLD`, `PID_LEGACY_PEPPERS`, `PGW_KEK_OLD`), taken only when the file holds them.
`STACK_HOME_REDIRECT` sends the bare domain elsewhere (a production website) instead of showing the
home page. `make dc ARGS="..."` runs docker compose on the stack's project, for what the targets
here do not do (a deployment restoring its data before the first start:
`make dc ARGS="up -d --wait pacod-postgres"`).

### The smallest footprint

A production stack runs only what its products need with `STACK_ADDONS=none`
([Only some add-ons](#configuration-stackenv-and-stacklocalenv)) and a mail server of its own. For
the gateway, the broker and the aggregator:

```sh
# the deployment's stack.env
STACK_MODE=production
STACK_PRODUCTS=gw,broker,agg
STACK_ADDONS=none                  # or monitoring, to keep Prometheus, Grafana and the alerts
STACK_SMTP_HOST=smtp.example.com   # else every mail goes to the sink, which then runs
```

That runs `pacod-caddy`, `pacod-postgres`, `pacod-id`, `pacod-gw`, `gw-analytics`,
`gw-clickhouse`, `gw-valkey`, `gw-console`, `gw-broker` (once the bootstrap has made its tokens),
`pacod-broker`, `broker-console`, `pacod-aggregator`, `agg-scraper`, `agg-browser` and
`agg-console`, plus `pacod-db-init` and `gw-preflight`, which stop after the start. Measured just
after the start (December 2026), they use about 1.5 GiB together: ClickHouse about 720 MiB (it
settles at about 200 MiB in a stack that has run for days), the aggregator's browser about 230 MiB
(up to about 700 MB while it renders a page), PostgreSQL about 200 MiB, and each of the others under
75 MiB. Their memory limits add up to about 7.75 GiB (pacod-id has none here), so plan 8 GB of
memory, as pacod-gw's runbook does for the gateway alone, and 4 CPUs. The images take about 4.2 GB
and the data starts below 100 MB. Building them takes far more memory and disk than running them
(the build cache of the full stack is about 18 GB): on a small server, run the published images
(`make up-hub`). Without
monitoring nothing alerts: leave it out only where other monitoring watches the stack.

### Backups

```sh
make backup BACKUP_DIR=/srv/backups/stack KEEP=14   # while the stack runs; nothing stops
make backup-test FROM=/srv/backups/stack/<time>      # restores each part into throwaway containers
```

`make backup` writes `BACKUP_DIR/<UTC time>/`. Each store is copied with its own tool, and
everything gets a manifest and checksums (scripts/backup.sh lists the files):

| Part | How |
|---|---|
| PostgreSQL | `pg_dump -Fc` of every database with tables, and each table's row count from the dump |
| The gateway's analytics (ClickHouse) | its `BACKUP DATABASE`, as pacod-gw's own backup does, and each table's rows as a query sees them (`FINAL`: merges drop replaced rows at any time) |
| Qdrant | a snapshot of each collection |
| The CMS's MongoDB and files | `mongodump`, and `.state/cms/storage` |
| Every other data volume | a tar archive (pacod-kb's files, the broker's state, pacod-ap's documents, ...) |
| A deployment's own volumes | a tar archive each: the volumes its overlays declare `external` (made by its Makefile, outside the project, so that `make clean` leaves them). A restore makes a missing one the same way, without the project's labels |
| The bootstrap's credentials | `.state/bootstrap.env` and `.state/broker/` |

- **Not in it, on purpose:**
  - `.state/secrets.env`: the keys that seal what the databases keep (`PID_KEK`, `PGW_KEK`, ...),
    the peppers and the passwords;
  - the deployment's `stack.local.env` (provider keys, SMTP) and `certs/`.

  Together with a backup they open every stored credential; apart, neither does. Keep a copy of
  them elsewhere, and copy `secrets.env` again after an update that adds a secret. The manifest
  holds each secret's fingerprint (sixteen hex characters of its SHA-256), never the value.
- **Not in it either:**
  - caches and sessions (Redis, Valkey; `kb-ui-data`, the Python kb-ui's sessions, until it is removed);
  - the models, metrics, logs, the edge's data and the gateway's spool.
- **`BACKUP_DIR`** must be outside this checkout and the deployment. A backup holds every entry,
  document and account in clear text: copy it off the machine encrypted.
- **`KEEP=<n>`** removes all but the newest `n` backups there afterwards.
- **One part at a time.** The parts are taken seconds apart, and what is written meanwhile can be
  in one and not another. A PostgreSQL dump is consistent in itself.
- **`make backup-test`** checks what a backup holds without touching the stack. It checks the
  checksums, then restores each part into a container of the image the stack ran, on a network of
  its own that reaches nothing. It compares the rows, points, documents and files with the backup's
  counts, and removes the containers with what was restored into them.

**Restoring**, into a new stack before its first start (a new server, or after `make clean`):

```sh
make init STACK_DEPLOYMENT=<dir> SECRETS_FROM=<the kept copy of .state/secrets.env>
make restore FROM=<backup>
make up && make verify
```

`make restore` checks the backup before it changes anything, and refuses:

- when the checksums do not match;
- when `STACK_DOMAIN` is not the backup's;
- when a secret differs from the backup's fingerprint (it names the secret);
- while any product runs;
- when the stack holds data already (`FORCE=1` replaces it).

Then it starts the databases only, restores each part, and compares the restored rows, points
and documents with the backup's counts. Each database is restored as its product's role, as
pacod-gw's restore does; the tables pacod-db-init makes before a product's first start are
replaced by the backup's. Every file keeps its owner, but for the CMS's: they go to the user who
runs make, as the CMS runs as that user, whose id can differ on another machine. `make up` then
starts everything, and the products bring their schemas up to their own release. On a demo
stack, that first `make up` keeps the restored data as the baseline. When something was written
while the backup ran, pacod-kb's search can lack a document its database has: pacod-kb's
`rebuild` of every project fixes it.

## Applications on other machines

Applications that run elsewhere can sign their people in at this stack's pacod-id. An application
here is another installation of pacod-ap, or an application of its own on another machine, run by
another operator. Each one brings a **bundle** of its pacod-id clients.

- **The bundle:** `id-apps/<app>/clients.toml` with its `[[client]]` blocks, and
  `id-apps/<app>/secrets.env` with their secrets. [id-apps/README.md](id-apps/README.md) has the
  format, the rules and an example.
- **Applying it:** copy the bundle into `id-apps/`, then run `make up` or `make start`.
  - Every bundle is appended to pacod-id's configuration, `.state/pacod-id.toml`, which is
    `config/pacod-id.toml` plus the bundles.
  - The bundles are checked: no client id twice, no `${...}`, no secret the stack's.
  - pacod-id's own `check-config` runs on the result (`make id-check`).
  - pacod-id is recreated once its configuration has changed.
  - A refused bundle changes nothing.
- **Removing it:** `rm -r id-apps/<app>`, then `make up`. What the application made at pacod-id
  (its roles, bindings and accounts) stays in pacod-id's database.
- **The nightly reset** also undoes what an application made at pacod-id after the baseline. Run
  `make baseline` once it has joined.
- **pacod-id's internal listener.** Applications use it for their catalogue (roles), the role
  feed and token checks. The stack keeps it on `pacod-admin-net`, which no other machine
  reaches. To publish it, set `STACK_ID_INTERNAL_BIND` (an address of this machine),
  `STACK_ID_INTERNAL_PORT` (default 8071) and `STACK_ID_INTERNAL_ALLOW_CIDRS` (the other machines'
  addresses), then run `make up`.
  - A forwarder, `id-internal-edge`, publishes the listener on that address alone and answers
    only those machines. `make urls` shows its address.
  - It speaks plain HTTP. `make up` takes only a private address (a LAN's, a VPN's, an IPv6
    unique-local one; never `0.0.0.0`) and narrow ranges (not `0.0.0.0/0`, nor Docker's own).
  - It goes by the address a connection comes from. On Docker Desktop, or with rootless Docker,
    every client comes from one address: `make logs S=id-internal-edge` shows which. The address
    you bind and this machine's firewall are then what keep others out.
  - The applications also need the stack's sites, so `STACK_BIND` must not be loopback, and
    they must resolve the stack's domain.
- **The gateway.** An application that offers tools registers its tool server at the gateway's
  management API, with an admin token of the gateway's. The gateway then calls that server.
  - `STACK_GW_ADMIN_BIND`, `STACK_GW_ADMIN_PORT` (default 8081) and `STACK_GW_ADMIN_ALLOW_CIDRS`
    publish the management API (`/api/v1`) through a second forwarder, `gw-admin-edge`, under the
    same rules.
  - `STACK_GW_TOOL_EGRESS_ALLOW_PRIVATE` names the tool servers' hosts when they are at private
    addresses. The gateway refuses private addresses it is not told of.
  - Granting the application's tool bundle to the stack's keys and agents is then the platform
    admin's choice, in the gateway console.

## Releases

The eight products and this stack are released together, under one number: release 0.6.0 is the tag
`v0.6.0` in all nine repositories, and the products' images on Docker Hub carry it as `0.6.0`
([Publishing the images](#publishing-the-images)). What a release brings and what to do for it is in
[docs/releases/](docs/releases/); the first is [0.6.0](docs/releases/0.6.0.md). Between releases
all new work goes on the branch `development`, in each of the nine repositories, and is made to run with the
other eight on `development`; `main` stays at the last release, apart from corrections that cannot wait. So
keep all nine at one release, or all nine on `development`. To move the checkouts to a release:

```sh
for r in pacod-stack pacod-id pacod-gw pacod-ap pacod-cms pacod-kb pacod-benchmark pacod-broker pacod-aggregator; do
  git -C ../$r fetch --tags && git -C ../$r checkout v0.6.0
done
```

pacod-gate, which the stack does not run, has versions of its own.

**Making one.** Raise the version on `development` in every repository, in the order in which they vendor each
other: pacod-id, then pacod-broker and pacod-aggregator, then pacod-gw and pacod-kb, then pacod-ap and
pacod-benchmark; pacod-cms and this one at any time (here `HUB_VERSION` in the [Makefile](Makefile), with the
release's notes in `docs/releases/`, and the version and date on the home page, `home/index.html` and
`home/llms.txt`; until its images are published, `make up-hub` needs the last release's
number: `HUB_VERSION=0.6.0`). Each vendors the commits before it (`scripts/vendor-*.sh`), and the vendored
files' names, which hold the version, change in `ui/package.json`, `pyproject.toml` and the
lockfiles with them. Build all images without publishing them (`-f ref=development -f push=false`), run this
stack from `development` with `make verify`, merge `development` into `main`, and wait for `main`'s checks. Only
then tag all nine on `main` and publish from the tag (`-f ref=v0.6.0`). Once the GitHub releases are out, bring
the section Status of the [pacod22 profile](https://github.com/pacod22/pacod22) up to date.

**CI** ([ci.yml](.github/workflows/ci.yml)) runs on every push to `main`, `development` or `ci/<anything>` and on
every pull request: `make test`, `make lint`, and, with the eight products beside it (on `main` for `main`, else
on `development`), `make pins` and a new installation's `make config`, with built and with published images. It does not start the stack, so
`make verify` stays a step on a machine of yours.

## Updating

After moving all nine repositories to the new release (above), or pulling them all on `development`:

```sh
make up-hub     # the new release's published images, or: make up-build, to build the checkouts'
                # (make up alone keeps the images there are, and names those that are older than their code)
make reset      # the original data, migrated by the new releases...
make baseline   # ...kept as the state every nightly reset returns to
```

Both also make any secret a new release needs (pacod-gw's `PGW_VALKEY_PASSWORD`).

Without the last two steps every reset puts back the older releases' data, which the products then
migrate again at each start.

`make up-build` rebuilds every product's image, not only the gateway's (`make build` does that alone and
starts nothing). That matters when the gateway
and pacod-ap change together, as with registered agents. A stack whose pacod-ap image is older than
the bootstrap would bind pacod-ap's keys to agents its calls do not name, and the gateway would
refuse them. The images are built from the checkouts as they are, `../pacod-gw` among them, so move
all of them first.

When only some services are redeployed, a gateway release goes analytics first
(`make redeploy S="gw-analytics pacod-gw"`; pacod-gw's runbook, section 6). An older analytics
service does not know a newer core's records (the tool calls' `/ingest/tool-calls`), and the core
keeps them in its spool until it does. Tool servers and remote agents are reached under an egress
list of their own, `PGW_TOOL_EGRESS_ALLOW_PRIVATE` in [overlays/gw.yml](overlays/gw.yml): `ap-api`,
the two mocks, and `kb-api` with the knowledge base's levels.

From the update that gave pacod-aggregator its two modes, a stack that reached the gateway keeps
doing so, in gateway mode. A model saved on the aggregator's Settings before that is now the
standalone mode's: enter it again there as the model in gateway mode. Until then its pages wait,
and its Overview says why.

### From pacod-demo

This repository was called pacod-demo, with `demo.env`, `demo.local.env` and `DEMO_*` names, and
its compose project was `pacod-demo`. A checkout that ran under that name is carried over once:

```sh
cd .. && mv pacod-demo pacod-stack && cd pacod-stack
git remote set-url origin git@github.com:pacod22/pacod-stack.git && git pull
make migrate    # stack.env and stack.local.env (DEMO_* becomes STACK_*); the old containers
                # stopped; every pacod-demo_* volume copied to pacod-stack_*; the images re-tagged
make up && make verify
```

`make migrate` keeps the old volumes and images, and ends with the commands that remove them once
`make verify` passes. Until it has run, `make up` refuses to start: a fresh project would start on
empty volumes beside the old data.

## Re-deploying

`make up`, `make up-hub`, `make up-build` and `make build` touch the whole stack. For a stack that has run before:

```sh
make start                              # start every service from the images there are: no build,
                                        # bootstrap, seed or baseline (after make down, or a reboot)
make redeploy S="ap-api ap-admin-api"   # rebuild those images, recreate only those containers (with
                                        # published images: pull what is missing, recreate them)
make restart S=kb-pipeline              # restart them as they are
```

`redeploy` passes `--no-deps`: compose would otherwise rebuild and recreate what the services
depend on as well, `pacod-embeddings` among them, which then loads its models again (tens of
seconds on CPU, while everything that waits for it waits too). `make redeploy S=pacod-embeddings`
when the embeddings service itself changed. The exception is `ap-volumes` and `kb-volumes`, which it
runs first: they give the volumes to the user the new images run as ([Whose the files
are](#whose-the-files-are)). A service that reads the bootstrap's credentials
(`ap-api`, `cms-studio`, …) keeps them across a redeploy; after adding a provider key run
`make bootstrap` instead.

**The models** (bge-m3 and its reranker, about 4 GB) are downloaded once per machine into the
Docker volume `pacod-hf-cache`, made by `make up` / `make start`. It belongs to no compose project
(pacod-ap's own stacks use it too), so `make down`, `make reset` and `make clean` keep it;
`make clean MODELS=1` deletes it, unless another stack still mounts it. On a machine that ran
pacod-demo before, the first `make up` copies the models over from the old `pacod-demo_pacod-hf-cache`.

## Publishing the images

The products' images are published on Docker Hub, under
[pacod22](https://hub.docker.com/u/pacod22), by a GitHub workflow that only a person starts:
**Actions → Publish images → Run workflow**, or

```sh
gh workflow run publish-images.yml -f project=pacod-gw                 # one project
gh workflow run publish-images.yml -f project=all                      # all nine
gh workflow run publish-images.yml -f project=pacod-gw -f push=false   # build only, publish nothing
gh workflow run publish-images.yml -f project=pacod-gw -f ref=v0.6.0   # a release, from its tag
```

| Input | Default | |
|---|---|---|
| `project` | `all` | one product, or all of them; one that fails does not stop the others |
| `ref` | `main` | the product's branch, tag or full commit id |
| `version` | the one in the product's files | for one product only, not with `all` |
| `latest` | yes | also move the tag `latest` |
| `push` | yes | no: build everything and publish nothing |

It builds from GitHub, not from the checkouts here, so push first. Every image is built for amd64 and
arm64 and gets the tags `<version>`, `sha-<commit>` and `latest`. The next run with the same version
replaces `<version>`; `sha-<commit>` names one commit for good. `<version>` and `latest` move only when
all of the product's images were built for both architectures, have an SBOM and are signed; a run that
fails leaves them where they were. The run's summary lists the images, their digests and how many
packages each SBOM names.

**A released version keeps its images.** Once a product has the tag `v<version>`, the workflow publishes that
version only from the tag's commit, and refuses any other: to publish something newer, raise the version in the
product's files first. Start the workflow on this repository's `main` also for a release, and give the tag as
`ref`: the signature names the branch the workflow ran on.

To publish a branch, give it a `version` of its own (`0.6.1-test`) and untick `latest`. Otherwise it
replaces `<version>`, which the compose files run by default, unless that version is released.

**Once, before the first run:** on Docker Hub, as `pacod22`, set the default visibility of new
repositories to public (the first push of an image makes its repository) and create an access token
with Read & Write. Then `gh secret set DOCKERHUB_TOKEN -R pacod22/pacod-stack`, which asks for it.

**What is published** is [publish/images.json](publish/images.json): by product, the file with its
version and its build jobs. The images of one job share layers and are built one after another;
`large` makes room on the runner's disk first. An image has its name on Docker Hub (which cannot be
renamed there), its Dockerfile (`file`) and, where needed, `context`, `target`, build `args`, and
`stages`: stages of the Dockerfile that come from another Dockerfile, as pacod-gate's program does.
A new product also goes into the `project` list of
[publish-images.yml](.github/workflows/publish-images.yml). `make test` checks both files.
Development and test images (mock sign-in, the aggregator's mock, this stack's own tools) are left
out; `pacod-gw-mock` is in, because load tests and pacod-benchmark run it. `pacod-embeddings` is the
CPU build: a host with an AMD GPU builds its own. `pacod-ap-ingestion` (pacod-ap's `gpu` profile) is
left out too: it holds marker-pdf's model weights, whose licence (a modified Open RAIL-M) limits
their commercial use, so whoever needs it builds it from pacod-ap.

This stack runs the published images after `make up-hub` ([Published images, or your
own](#published-images-or-your-own)): [overlays/hub/](overlays/hub/) names them, so a new image goes there
too (`make test` compares the two). A product on its own runs them
through its compose file's registry setting, for example `PGW_REGISTRY=pacod22/` and
`PGW_VERSION=0.6.0` for pacod-gw. Its standalone stack takes `pacod-id` from the same registry at
the same version, so pacod-id must be published under it too. Such a version can be a digest as well,
`PGW_VERSION=0.6.0@sha256:...`, where one image has one.

### Signatures and SBOMs

Every published image is signed with [cosign](https://docs.sigstore.dev/), without a key: the
certificate names the workflow that built it, and the signature is in Sigstore's public log for good.
To check that an image came out of this repository's workflow, as it is on `main` (the product's own
commit is in the image's label `org.opencontainers.image.revision`):

```sh
cosign verify docker.io/pacod22/pacod-gw-core:0.6.0 \
  --certificate-identity https://github.com/pacod22/pacod-stack/.github/workflows/publish-project.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

The signature is the index's, so it covers both architectures and their SBOMs (SPDX), which are in the
registry with the image:

```sh
docker buildx imagetools inspect pacod22/pacod-gw-core:0.6.0 --format '{{json (index .SBOM "linux/amd64").SPDX}}'
```

An SBOM names the packages of the base image and of Python, Node and Java, and a Rust program's crates:
`cargo auditable` writes their list into the program, which would otherwise show none. It does not name
what a web UI's build bundled into its JavaScript. The `sha-<commit>` tags of 2026-12-31 are from before
all this: not signed, without an SBOM.

The workflow uses the account's token only for what pushes. Base images and all checks are read with the
sign-in that GitHub puts on its runners, which has no pull limit; a free account has 200 pulls an hour,
and an image takes about 8. So publish all projects in two or three rounds. Without enough pulls left, the
job `Tag` refuses before it moves a version's tags; run the failed job again in an hour.

Only the job `tag` of [publish-project.yml](.github/workflows/publish-project.yml) may sign, and it runs
none of a product's code.

## Third-party images

Every image that is not ours is named by tag and digest (`postgres:18.6-alpine3.24@sha256:...`) in all
ten repositories, with the same digest for the same tag: base images, compose files, scripts, CI. Docker
goes by the digest, so nobody can put another image under it; the tag is for the reader.

```sh
make pins                                # is everything pinned, and alike?
make pins-update                         # give every tag the digest it has now
make pins-update ONLY="python postgres"  # only these
```

A pinned image gets no security fixes by itself, so run `make pins-update` **every month and before
publishing**, then commit what changed in each repository. It leaves the tags as they are: a newer
version is a change of the tag, made by hand, and `make pins-update` then gives it its digest. In a
Dockerfile the whole name is one argument (`ARG NODE_IMAGE=node:24...@sha256:...`), because a version
argument beside a digest would do nothing. The publishing workflow refuses a product with an image that
is not pinned. `vendor/` directories are copies of another repository's commit and get its pins when
they are vendored again.

## How it is put together

- **Two networks, unique names.** All eight repositories follow one convention
  ([docs/NETWORK.md](docs/NETWORK.md)): every container joins the external network `pacod-net`
  under a name unique across the repositories. Shared components are `pacod-*`; everything else
  carries its owner's prefix (`gw-`, `ap-`, `cms-`, `kb-`, `bench-`, `broker-`, `agg-`). The gateway's
  management API, pacod-id's internal listener, the benchmark's API and the broker's admin API are
  on the internal network `pacod-admin-net` alone, as `pacod-gw-admin:8081`,
  `pacod-id-internal:8071`, `bench-api-internal:8190` and `pacod-broker-admin:8061`, and only
  their callers join it. For applications on other machines, stack.env can have one of them
  published on a private address by a forwarder (Applications on other machines).
- **The repositories' own compose files.** Each repository splits its compose setup into an
  app file (its own services) and a standalone file (its own copies of the shared components,
  for running it alone). [compose.yml](compose.yml) includes the eight app files unchanged; a
  small overlay per repository ([overlays/](overlays/)) only removes published ports, points
  settings at the stack's files and sets the public addresses. The stack runs from
  `.state/compose.yml`, a copy that [scripts/render-env.sh](scripts/render-env.sh) makes without
  the products `STACK_PRODUCTS` leaves out. After `make up-hub` that copy has
  [overlays/hub/](overlays/hub/) as well, which puts each product's published images in the place of its
  builds and changes nothing else. The add-ons (`STACK_ADDONS`) and Qdrant are compose
  profiles instead, which render-env.sh turns on in `.state/profiles`: the gateway's mocks come
  with the same files as its image builds. So is `gw-broker`, which the bootstrap turns on;
  `.state/build-profiles` has it from the start, so its image is built before the stack runs.
- **One of each shared component** ([platform.yml](platform.yml)): one Caddy, one PostgreSQL
  (a database and owner role per product), one Qdrant, one embeddings service, one pacod-id
  (one realm for every product, [config/pacod-id.toml](config/pacod-id.toml)), one gateway, one
  mail sink, and one monitoring stack (Prometheus, Alertmanager, Grafana, the OpenTelemetry
  collector), the last two add-ons. Each `extends` the definition a repository already ships, and takes the products'
  contributions from their `platform/` directories: their Caddy site blocks, database scripts,
  Prometheus jobs, rules and dashboards.
- **Product-owned stores stay with their product**: the gateway's ClickHouse (analytics) and
  Valkey (its response cache), the CMS's MongoDB (one database per website) and Gotenberg (PDFs),
  the app's Redis and pgbouncer.
- **Generated state** lives in `.state/` (git-ignored): the secrets (made once, never changed),
  the credentials the bootstrap makes (gateway keys, service tokens), and each product's
  variables rendered from `stack.env` ([scripts/render-env.sh](scripts/render-env.sh)).
- **The bootstrap** ([scripts/bootstrap.py](scripts/bootstrap.py)) drives the products' own
  scripts: pacod-ap's gateway and identity bootstrap and pacod-cms's provisioner. It also makes
  pacod-benchmark's token for the gateway's management API (a platform admin: the benchmark sets
  up and removes an organisation of its own for every run), and pacod-gw's credentials towards
  pacod-broker: a `broker_bridge` token for the bridge (`gw-broker`), pacod-id service accounts
  for the bridge (`broker.consumer`, `broker.witness`) and the core (`broker.consumer`), and one
  per gateway organisation holding `broker.provider` there, so that each organisation announces
  its offered templates and models as itself. The bridge's profile is on once they exist. pacod-ap gets one
  account holding `broker.consumer` and `broker.provider` at the platform (`BROKER_AP_TOKEN`:
  its agents' search tool, the console's Broker page, and the agents and the MCP server it
  announces at `agents.`), the CMS studio one holding `broker.consumer` (`CMS_BROKER_TOKEN`), pacod-kb
  one holding only `broker.consumer` (`KB_BROKER_TOKEN`; it reads the broker and announces
  nothing, and reaches kb-pipeline as `BROKER_URL` and `BROKER_TOKEN` through `overlays/kb.yml`,
  so it never gets pacod-ap's token; kb's admin **Broker** page shows it as the deployment's; with
  its levels, kb-api gets one of its own holding `broker.provider`, `KB_ANNOUNCE_TOKEN`), and
  all three connect to the address in `STACK_BROKER_URL` when stack.env sets one (with `STACK_BROKER_TOKEN`
  in stack.local.env replacing their accounts' tokens; empty for a broker in open mode), the stack's own otherwise;
  the studio's provisioner `broker.provisioner`, with which the studio makes each organisation's
  own provider account when that organisation first offers a website. pacod-ap's connection (the
  broker's address on `pacod-net`, `BROKER_AP_TOKEN`, and the `agents.` addresses it announces)
  reaches ap-api and ap-admin-api as the deployment's `BROKER_*`: the console's **Broker** page
  shows it as such, with **Test connection**, and a superuser may change it there (a reset brings
  the deployment's back). Last, it gives the admin every role of
  `PID_BOOTSTRAP_ADMIN_ROLES` its account lacks, and takes none away: pacod-id gives them only to
  the account it creates, so an account older than a product never got that product's role.
  Then it hands the CMS studio its gateway key live: a `PUT` to cms-studio's
  `/internal/v1/ai-gateway` with a pacod-id service token of its own (`CMS_ADMIN_TOKEN`, an account
  "pacod-stack cms admin" holding `cms.platform_admin`, kept while the studio takes it). The studio
  uses the stored key from its next call. `PACOD_GW_API_KEY` in cms's variables stays as the
  fallback, and a studio that is down or older than the API keeps using it. Then, the same way,
  the models (`/internal/v1/ai-models`): `CMS_AI_MODEL` as the default and
  `CMS_AI_MODEL_<FEATURE>` (translate, pdf, assist, vision, design) per feature, a blank one meaning
  the default. stack.env decides, so a choice made on the studio's installation screen gives way at
  the next bootstrap; the studio refuses a model the gateway does not offer, or one that cannot do
  a feature's work (alt text needs images), and the bootstrap says so. `make verify` checks that
  the studio holds the key and uses those models.
- **The gateway's agents and tools** (pacod-gw's runbook, section 21).
  - **Agents.** The bootstrap registers the agents of workspace pacod/pacod:
    - `pacod-ap`, to which pacod-ap's four keys are bound. This happens only while the running
      pacod-ap images name each call's agent ([scripts/ap-names-agents.sh](scripts/ap-names-agents.sh)).
      An older image sends it in a way a bound key refuses, so with one its keys stay unbound
      until `make up-build`, which bootstraps too;
    - one agent per product, `pacod-cms`, `pacod-kb` and `pacod-aggregator`, each product's key
      bound to its own. [scripts/render-env.sh](scripts/render-env.sh) names the same agent to the
      product (`PACOD_GW_AGENT_ID`, `AGG_GW_AGENT`).
  - **pacod-ap's profiles.** Once the services are recreated, pacod-ap's admin API registers each
    profile (`starter` first) as an agent and binds pacod-ap's keys to it. It does so again every
    minute and whenever an agent is created. Each call then names its agent in `x-gw-agent-id`.
    - In the gateway console (Workspace, Agents), switching an agent off stops its calls within a
      second, and its chat says so. A question it answered before may still come back from
      pacod-ap's caches, which call no model, so try the switch with a new one.
    - A limit can count one agent's calls.
  - **Tools** (`bootstrap.py tools`). ap-api's `/mcp` becomes the tool server `pacod-ap`:
    - the gateway calls it with a role-less pacod-id service token of its own (`GW_AP_MCP_TOKEN`);
    - its tools are approved as the gateway's probe sees them, a definition that changed included.
      It is the stack's own server, so the stack gives up the hold a changed definition would get
      elsewhere; a tool switched off in the console stays off;
    - they go into the bundle `pacod-ap-tools`, granted to the key `pacod-tools` (`TOOLS_GW_KEY`)
      that an MCP client of `gw./mcp` uses.

    `make verify` calls them there and finds the record under Insight, Tool calls.
- **The gateway's prices** (`bootstrap.py prices`). The gateway syncs its models' data from
  pacod-aggregator when it first runs and then every night. The first sync of a new stack is refused,
  as the bootstrap makes the token for it only later, so the bootstrap asks for another one whenever
  the last one failed, waits for it (about a minute at most, as a rule), and tries the Azure
  deployments again that had no price.
- **pacod-ap's starter agent on pacod-broker.** After the bootstrap recreated the app's services,
  [scripts/broker-offer.sh](scripts/broker-offer.sh) offers the starter as `AP_BROKER_OFFER` says
  (`platform`, the default: everyone signed in to the stack's pacod-id; `public`; or empty: not
  offered, and an earlier offer withdrawn) with pacod-ap's own `python -m scripts.agent_editor
  offer`: a release of the starter's published version with only its offer changed, the agent
  handed to the agent editor first if it is not there yet (behaviour-neutral, but its settings are
  then edited in the agent editor, and the older settings pages show them as managed by it).
  Nothing changes when the published version already says so.
  It runs in `make up` and in `make reset` (so every night too). ap-admin-api announces the agent
  at `agents.` within a minute; `make verify` checks that pacod-ap reaches the broker with its
  token (its Broker page's test) and that the broker lists the starter there, as offered. The
  starter's turns do not change: it does not search the broker (its `broker_search` tool is opt-in,
  added in the agent editor).

## Troubleshooting

| Symptom | What to do |
|---|---|
| `ap-volumes` or `kb-volumes` exits with 1, and what waits for it does not start | `docker logs ap-volumes` names the volume its services' user (uid 10001) cannot write and the `chown` to run: the file system refused the change ([Whose the files are](#whose-the-files-are)). |
| `preflight: other pacod containers are running` | A repository's own stack holds the shared names (`pacod-postgres`, ...). Stop it (`make down` or `make compose-down` there). |
| `preflight: ../pacod-<repo>/... is missing`, or `is a directory where ../pacod-<repo> has a file`; or `pacod-caddy` exits at start with nothing on the terminal | A sibling checkout is older than the stack, so a file the stack mounts from it is not there. Compose then mounts an empty directory in its place, and the service reading it fails, saying why only in its log (`docker logs pacod-caddy`: "Could not import ...: is a directory"). Run what the preflight's line says: remove a directory it names (`sudo rmdir`, as Docker made it); restore a file the checkout's git has but the disk lacks (`git -C ../pacod-<repo> checkout -- <path>`, as no pull brings that back); or pull a checkout that is older, whose branch and commit it names (if the pull says up to date, `git -C ../pacod-<repo> status` says why). Then `make up`. |
| `up` stops with a container unhealthy | `make status`, then `make logs S=<service>`. A first start downloads models; `make up` again continues. |
| A model download reports "Not enough free disk space", or PostgreSQL fails to write | Docker's own disk is full (Docker Desktop: Settings, Resources, disk usage limit). `docker system df` shows what uses it; `docker builder prune` frees the build cache without touching images or data. |
| `up: these images were built before the last commit to their code` (or `start:`) | The checkouts were pulled since those images were built, and `make up` builds only missing images, so their containers run the older code. Run the `make redeploy S="..."` it prints, or `make build` and `make up`. Where the commit did not touch what an image holds (a context is often a whole repository), the rebuild comes from the build cache, and the warning stops (`.state/images` records the commit each image was built at). |
| `up: the stack runs the published images of 0.6.0. These checkouts have newer commits, which do not run` | `make up-hub` runs the release's images, whatever the checkouts hold. To run their code: `make up-build`. To have both the same: move the checkouts to the release ([Releases](#releases)). |
| `make up-hub` stops with `not found` or `toomanyrequests` | The version is not on Docker Hub (`HUB_VERSION`), or this address has pulled too much within the hour: `docker login`, or run it again later. What was downloaded stays, and the stack goes on with the images it had. |
| `make up-build` or `make build` stops with `Error 255` | The kernel killed compose: the machine ran out of memory (`journalctl -k \| grep -i 'out of memory'`). Builds run one service at a time, but a Rust build beside a running stack can still be too much: add swap, or `make down` first. |
| Containers exit with code 137 | Docker ran out of memory: give it more (Docker Desktop: Settings, Resources) or set `EMBEDDINGS_BACKEND=hash`. |
| `init: .state/secrets.env is missing but the stack's volumes exist` | The data needs the secrets that were deleted: `make clean`, then `make up`. |
| A port (80, 443, 8800) is in use | Change `STACK_HTTP_PORT` or `STACK_HTTPS_PORT` in stack.env; then `make clean` and `make up` (the address is part of the sign-in configuration). |
| `preflight: certs/... is the self-signed placeholder`, sign-in fails, browsers warn | Put the real certificate and key in certs/, or in the directory `STACK_CERTS_DIR` names ([certs/README.md](certs/README.md)), then `docker restart pacod-caddy`. |
| `preflight: ... is a link to ..., outside ...`, or pacod-caddy stops at start without a certificate | A file in the certificates' directory is a link out of it, which leads nowhere inside the edge: copy the file in (`cp -L`), or name a directory that holds the links' targets too ([certs/README.md](certs/README.md#another-directory)). |
| Caddy cannot read the key (Linux), or `preflight: ...: the edge cannot read it` | The edge runs as root without the capability to bypass file permissions: `sudo chown root:root certs/<key>`, or `chmod 644` it. |
| The CMS's websites have no articles | Their demo content failed on the first start, and the studio does not try again. `make logs S=cms-studio` says why ("Could not store the demo picture ..." was the CMS writing its files as another user than the one owning `.state/`, fixed). Then `make up-build` and `make cms-seed` per website ([The CMS's demo websites](#the-cmss-demo-websites)). |
| `baseline: another save or restore is running` | A reset is running (`docker logs pacod-stack-reset`); if none is, one was interrupted: remove `.state/baseline.lock`. |
| The home page announces no nightly reset | There is no baseline yet (`make urls` says so): `make baseline`. |
| The admin is refused in the benchmark (or another product added later) | Its account is older than the product's role in `PID_BOOTSTRAP_ADMIN_ROLES`: `make bootstrap` gives it, then `make baseline` keeps it through the nightly reset. |
| Chat answers are "echo: ..." or off-topic | That is the mock provider: set a provider key in stack.local.env and run `make bootstrap`. |
