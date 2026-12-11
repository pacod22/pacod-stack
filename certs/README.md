# certs/: the stack's HTTPS certificate

stack.env names two files here (`STACK_TLS_CERT`, `STACK_TLS_KEY`). The edge (pacod-caddy) mounts
this directory at `/etc/caddy/tls` and serves every site with that one certificate: nothing is
obtained from a CA.

| File | What |
|---|---|
| `demo.pacod.io.crt` | the certificate, PEM, **the full chain** (the server's certificate first, then the intermediates) |
| `demo.pacod.io.key` | its private key, PEM, unencrypted |

The certificate must cover `demo.pacod.io` and `*.demo.pacod.io`, and `*.<STACK_SITE_DOMAIN>`, the
CMS's websites' own domain (stack.env; e.g. `*.pacod-sites.net`): one certificate with all three
names, since the edge serves just the one. One wildcard level is enough: `app.`, `id.`,
`console.`, `gw.`, `studio.`, `kb.`, `bench.`, `broker.`, `broker-api.`, `agents.`, `grafana.`, `mail.`, `prometheus.` under the first, and the
websites `cms.` and `minimal.` (and any made in the studio) under the second. With
`STACK_SITE_DOMAIN_SHARED=true` and the websites under `STACK_DOMAIN` itself, `*.demo.pacod.io`
covers them too, and two names are enough. `make preflight` warns when it does not cover them.

**The files here now are placeholders:** a self-signed certificate for those names, so that the
edge starts. Browsers warn about it, and the products cannot verify each other's sign-in
through it (they reach the issuer by its public address), so sign-in fails until the real
certificate is in place. Replace both files, keeping the names, then:

```sh
docker restart pacod-caddy     # a running stack; `make up` does the same on its next run
```

Neither file is committed (`.gitignore`): the key must never be. On Linux, the edge runs as
root without the capability to bypass file permissions, so the key must be readable by root as
root itself: owned by root (`sudo chown root:root demo.pacod.io.key`, mode 600), or mode 644.
`make preflight` checks both files for that, and leaves a key it cannot read itself unopened.

## Another directory

To keep the certificates elsewhere on the server, name that directory in `STACK_CERTS_DIR`
(stack.env, or stack.local.env for a path of one machine): absolute, or relative to the directory
stack.env is in. The files keep the names stack.env gives them, and a deployment's own sites name
theirs inside it as `/etc/caddy/tls/<file>`. The stack never makes that directory, and `make up`
stops when it is missing.

- **The edge sees that directory alone** (mounted at `/etc/caddy/tls`): a symbolic link in it to a
  file elsewhere leads nowhere inside the container, and the edge does not start. certbot's
  `live/<name>/` holds only such links (into `archive/`), so point `STACK_CERTS_DIR` at a
  directory of copies, made after each renewal (a certbot deploy hook: `cp -L` of `fullchain.pem`
  and `privkey.pem` into it, then `docker restart pacod-caddy`). Not at `/etc/letsencrypt`
  itself: the edge would see its account keys too. `make preflight` fails on a link that leads
  out.
- **The user who runs make must reach the files:** the render and the preflight check them as that
  user (certbot's directories are root's alone, mode 700). The key's ownership stays as above.

A new placeholder, if the files are missing (with the websites' domain in place of
`pacod-sites.net`):

```sh
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 365 \
  -subj "/CN=demo.pacod.io/O=PLACEHOLDER" \
  -addext "subjectAltName=DNS:demo.pacod.io,DNS:*.demo.pacod.io,DNS:*.pacod-sites.net" \
  -keyout demo.pacod.io.key -out demo.pacod.io.crt
```
