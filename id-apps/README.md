# Other applications' clients at the stack's pacod-id

An application that runs elsewhere (on another machine, by another operator) and signs its
people in at this stack's pacod-id adds its clients here, as a **bundle**:

```
id-apps/<app>/clients.toml    its [[client]] blocks
id-apps/<app>/secrets.env     NAME=value for every secret_env they name (chmod 600)
```

Everything in this directory but this README is git-ignored: the bundles are the machine's own.

## Applying and removing one

- **Apply:**
  1. Copy the application's directory here: `id-apps/<app>/`.
  2. Run `chmod 600 id-apps/<app>/secrets.env`.
  3. Run `make up`, or `make start` on a stack that has run before.

  Each run appends every bundle to the stack's configuration: `config/pacod-id.toml` becomes
  `.state/pacod-id.toml`, and the secrets go to `.state/env/id-apps.env`. It then checks the
  result twice:
  - against the rules below, with `scripts/id-apps.py`;
  - with pacod-id's own `check-config` (`make id-check`).

  pacod-id is recreated when its configuration has changed. A refused bundle changes nothing: the
  running pacod-id keeps its configuration.
- **Remove:** `rm -r id-apps/<app>`, then `make up`.
  - Its clients are gone from then on.
  - What the application made at pacod-id stays in pacod-id's database: its catalogue (roles),
    role bindings and service accounts. pacod-id has no API that deletes a catalogue.
- **The nightly reset** returns pacod-id's data to the baseline like every product's (README:
  The nightly reset). What the application made at pacod-id after the baseline is undone every
  night. Once it has joined, run `make baseline`.

An application on another machine also reaches pacod-id itself:
- its issuer, `id.<domain>` through the edge;
- its internal listener, for its catalogue, the role feed and token checks (README: Applications
  on other machines).

## The rules

`make up` refuses a bundle, and names it, when:

- `<app>` is not lowercase letters, digits and inner hyphens, or has no `clients.toml`;
- `clients.toml` is not TOML, or holds anything but `[[client]]` tables (no `[[realm]]`, no keys
  above the first table: those would belong to the stack's last client);
- a line other than a comment holds `${...}`. pacod-id fills those in from its environment,
  which holds the stack's secrets, so write every address out;
- a client id is already the stack's or another bundle's. pacod-id refuses an id that appears
  twice, in any realm;
- a client's realm is not one of the stack's (`pacod`);
- a client sets `self_signup = true` (anyone could sign up through it) or `product = "id"`;
- a `secret_env` does not end in `_SECRET`, starts with `PID_`, or is a name the stack or another
  bundle already sets;
- `secrets.env` lacks one of the bundle's secrets, names anything else, or has a value shorter
  than 32 characters or with other characters than letters, digits and `. _ ~ + / = -`
  (`openssl rand -hex 32` makes one).

It warns, and takes the bundle, when:

- a service client speaks for a product the stack's clients (or another bundle's) already do.
  The two installations then share one catalogue, one set of role bindings and one deletion
  queue, and the last catalogue pushed wins;
- a client's `audience` is one the stack's clients use: whatever accepts that audience accepts
  its tokens;
- a client has a `backchannel_logout_uri`: pacod-id calls it from the stack's networks;
- `secrets.env` is readable by others.

## An example

`id-apps/example/clients.toml`:

```toml
# The application's sign-in: its server keeps the tokens (authorization code with PKCE).
[[client]]
id = "example-ui"
realm = "pacod"
kind = "confidential"
secret_env = "EXAMPLE_UI_SECRET"
redirect_uris = ["https://example.internal/auth/callback"]
post_logout_redirect_uris = ["https://example.internal/"]
audience = "example"

# Its server as a service: its catalogue (roles), the role feed, token checks.
[[client]]
id = "example-service"
realm = "pacod"
kind = "service"
product = "example"
secret_env = "EXAMPLE_SERVICE_SECRET"
audience = "example"
```

`id-apps/example/secrets.env`:

```sh
EXAMPLE_UI_SECRET=<openssl rand -hex 32>
EXAMPLE_SERVICE_SECRET=<openssl rand -hex 32>
```

**Another pacod-ap** brings its web app's and its API's clients under ids of its own. The
stack's pacod-ap already holds `pacod-web` and `pacod-api`; its services take `ID_CLIENT_ID`,
and `ID_AUDIENCE` for its API. As product `pacod`, it shares the stack's pacod-ap's catalogue,
roles and deletions (the warning above).
