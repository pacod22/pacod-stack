"""Other applications' clients at the stack's pacod-id: id-apps/<app>/ merged into its configuration.

pacod-id reads one configuration file, once, and has no API for clients. An application that runs
elsewhere (another machine, another operator) and signs its people in at this stack's pacod-id
brings a bundle (id-apps/README.md):

  id-apps/<app>/clients.toml   its [[client]] blocks, with their addresses written out
  id-apps/<app>/secrets.env    NAME=value for every secret_env they name (keep it 0600)

scripts/render-env.sh runs this, in the tools image, whenever id-apps/ holds a bundle. It writes
the stack's configuration with every bundle appended (.state/pacod-id.toml.new, 0644: pacod-id
runs as another user) and the bundles' secrets (.state/env/id-apps.env.new, 0600), which
render-env moves into place. pacod-id is recreated when its configuration changes (the label in
overlays/id.yml), after make id-check has run pacod-id's own checks on it.

Rules it keeps, because one bad entry stops pacod-id for every product:

- A bundle is [[client]] tables alone: no realm, no other key. A bare key at its top would
  belong to the last table before it, a client of the stack.
- No ${...} outside comments: pacod-id fills those in from its environment, which holds the
  stack's secrets, so a bundle could publish one in an address.
- A client id appears once in the whole configuration, and its realm is one of the stack's.
- No client opens the realm to sign-ups (self_signup = true) or speaks for pacod-id (product id).
- Every secret_env name ends in _SECRET, is neither pacod-id's own (PID_...) nor one the stack
  sets, and is given in that bundle's secrets.env with at least 32 characters; secrets.env names
  nothing else. Compose reads the file, so a value keeps to characters it takes as they are.
- Warned of, not refused: a product or an audience the stack's clients (or another bundle's)
  already use (a second installation of a product shares its catalogue, role bindings and
  deletions with the first: the last catalogue pushed wins), a back-channel logout address
  (pacod-id calls it from the stack's networks), a secrets.env that others may read.

On a refusal nothing is written, and the running pacod-id keeps its configuration. Nothing
secret is printed.

  id-apps.py [<pacod-stack checkout>]      Standard library only (Python 3.11 or newer).
"""

from __future__ import annotations

import os
import re
import sys
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

APP = re.compile(r"^[a-z0-9][a-z0-9-]*$")
SECRET_NAME = re.compile(r"^[A-Z][A-Z0-9_]*_SECRET$")
# At least 32 characters (pacod-id's minimum), and none that compose would read as anything else.
SECRET_VALUE = re.compile(r"^[A-Za-z0-9._~+/=-]{32,}$")
BASE = "config/pacod-id.toml"


class Refused(Exception):
    """A bundle the stack does not take; the message names it and says why."""


@dataclass(frozen=True)
class Bundle:
    app: str
    text: str
    clients: tuple[dict[str, Any], ...]
    secrets: dict[str, str]


@dataclass
class Taken:
    """What the configuration holds so far, and where from (the stack's file or a bundle): each
    bundle that is taken adds its own."""

    realms: frozenset[str]
    ids: dict[str, str]
    products: dict[str, str]
    audiences: dict[str, str]
    names: set[str]


def read_env(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    if path.is_file():
        for line in path.read_text().splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                key, _, value = line.partition("=")
                out[key.strip()] = value.strip()
    return out


def parse(text: str, where: str) -> dict[str, Any]:
    try:
        return tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        raise Refused(f"{where} is not TOML: {e}") from e


def clients_of(data: dict[str, Any]) -> list[dict[str, Any]]:
    clients = data.get("client", [])
    return [c for c in clients if isinstance(c, dict)] if isinstance(clients, list) else []


def taken_by_stack(home: Path) -> Taken:
    data = parse((home / BASE).read_text(), BASE)
    clients = clients_of(data)
    state = home / ".state" / "env"
    names = {*read_env(state / "id.container.env"), *read_env(state / "id.env")}
    return Taken(
        realms=frozenset(str(r.get("name")) for r in data.get("realm", []) if isinstance(r, dict)),
        ids={str(c.get("id")): BASE for c in clients},
        products={str(c["product"]): "the stack's clients" for c in clients if c.get("product")},
        audiences={str(c["audience"]): "the stack's clients" for c in clients if c.get("audience")},
        names=names,
    )


def load(app_dir: Path, taken: Taken, warn: list[str]) -> Bundle:
    """One bundle, checked against the configuration so far (`taken`, which it extends)."""
    app = app_dir.name
    where = f"id-apps/{app}"
    if not APP.match(app):
        raise Refused(f"{where}: an application's name is lowercase letters, digits and inner hyphens")
    path = app_dir / "clients.toml"
    if not path.is_file():
        raise Refused(f"{where}: no clients.toml")
    text = path.read_text()
    for n, line in enumerate(text.splitlines(), 1):
        if "${" in line and not line.lstrip().startswith("#"):
            raise Refused(
                f"{where}/clients.toml:{n}: ${{...}} is filled in from pacod-id's environment, "
                "which holds the stack's secrets: write the value itself"
            )
    data = parse(text, f"{where}/clients.toml")
    other = sorted(set(data) - {"client"})
    if other:
        raise Refused(
            f"{where}/clients.toml holds {', '.join(other)}: a bundle is [[client]] tables alone"
        )
    clients = clients_of(data)
    if not clients or len(clients) != len(data.get("client", [])):
        raise Refused(f"{where}/clients.toml holds no [[client]] tables")

    wanted: set[str] = set()
    for c in clients:
        cid = str(c.get("id", ""))
        label = f"{where}: client {cid or '(no id)'}"
        if not cid:
            raise Refused(f"{label} has no id")
        if cid in taken.ids:
            raise Refused(f"{label} is already in {taken.ids[cid]}: a client id appears once")
        if str(c.get("realm")) not in taken.realms:
            raise Refused(
                f"{label}: its realm {c.get('realm')!r} is not one of the stack's "
                f"({', '.join(sorted(taken.realms))})"
            )
        if c.get("self_signup") is True:
            raise Refused(f"{label} would let anyone sign up (self_signup = true)")
        if c.get("product") == "id":
            raise Refused(f"{label} speaks for pacod-id itself (product = \"id\")")
        name = c.get("secret_env")
        if name is not None:
            name = str(name)
            if not SECRET_NAME.match(name) or name.startswith("PID_"):
                raise Refused(
                    f"{label}: secret_env {name} must be a name in capitals ending in _SECRET, "
                    "not one of pacod-id's own (PID_...)"
                )
            if name in taken.names:
                raise Refused(f"{label}: secret_env {name} is already set by the stack or a bundle")
            wanted.add(name)
        product, audience = c.get("product"), c.get("audience")
        if product and str(product) in taken.products:
            warn.append(
                f"{label} speaks for the product {product}, as {taken.products[str(product)]} do: "
                "one catalogue, one set of role bindings and one deletion queue for both "
                "(the last catalogue pushed wins)"
            )
        if audience and str(audience) in taken.audiences:
            warn.append(
                f"{label}: its tokens are for {audience}, as {taken.audiences[str(audience)]}' "
                "are: whatever accepts that audience accepts them"
            )
        if c.get("backchannel_logout_uri"):
            warn.append(
                f"{label}: pacod-id calls its back-channel logout address from the stack's "
                f"networks ({c['backchannel_logout_uri']}): it must be reachable from there"
            )

    secrets_file = app_dir / "secrets.env"
    secrets = read_env(secrets_file)
    if wanted and not secrets_file.is_file():
        raise Refused(f"{where}: no secrets.env for {', '.join(sorted(wanted))}")
    if set(secrets) - wanted:
        raise Refused(
            f"{where}/secrets.env names {', '.join(sorted(set(secrets) - wanted))}, which none of "
            "its clients does"
        )
    for name in sorted(wanted):
        if name not in secrets:
            raise Refused(f"{where}/secrets.env lacks {name}")
        if not SECRET_VALUE.match(secrets[name]):
            raise Refused(
                f"{where}/secrets.env: {name} must have at least 32 characters, of letters, "
                "digits and . _ ~ + / = -"
            )
    if secrets_file.is_file() and secrets_file.stat().st_mode & 0o077:
        warn.append(f"{where}/secrets.env may be read by others: chmod 600 it")

    for c in clients:
        taken.ids[str(c["id"])] = where
        if c.get("product"):
            taken.products.setdefault(str(c["product"]), f"{where}'s clients")
        if c.get("audience"):
            taken.audiences.setdefault(str(c["audience"]), f"{where}'s clients")
    taken.names |= wanted
    return Bundle(app, text, tuple(clients), secrets)


def merge(base: str, bundles: list[Bundle]) -> str:
    parts = [base.rstrip("\n") + "\n"]
    for b in bundles:
        parts.append(
            f"\n# ---- id-apps/{b.app}: an application of its own (scripts/id-apps.py) "
            + "-" * max(4, 40 - len(b.app))
            + "\n\n"
            + b.text.rstrip("\n")
            + "\n"
        )
    return "".join(parts)


def write(path: Path, text: str, mode: int) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.chmod(path, mode)


def main(argv: list[str]) -> int:
    home = Path(argv[1]) if len(argv) > 1 else Path.cwd()
    state = home / ".state"
    config_out = state / "pacod-id.toml.new"
    env_out = state / "env" / "id-apps.env.new"
    for stale in (config_out, env_out):
        stale.unlink(missing_ok=True)
    apps = home / "id-apps"
    found = apps.iterdir() if apps.is_dir() else iter(())
    dirs = sorted(d for d in found if d.is_dir() and not d.name.startswith("."))
    warn: list[str] = []
    try:
        taken = taken_by_stack(home)
        bundles = [load(d, taken, warn) for d in dirs]
        base = (home / BASE).read_text()
        merged = merge(base, bundles)
        expected = len(clients_of(parse(base, BASE))) + sum(len(b.clients) for b in bundles)
        if len(clients_of(parse(merged, "the merged configuration"))) != expected:
            raise Refused("the merged configuration does not hold every client (a bundle's TOML?)")
    except Refused as e:
        for w in warn:
            print(f"id-apps: warning: {w}", file=sys.stderr)
        print(f"id-apps: {e}; nothing changed", file=sys.stderr)
        return 1
    for w in warn:
        print(f"id-apps: warning: {w}", file=sys.stderr)
    (state / "env").mkdir(parents=True, exist_ok=True)
    write(config_out, merged, 0o644)
    env = "".join(f"{k}={v}\n" for b in bundles for k, v in sorted(b.secrets.items()))
    head = "# Generated by scripts/id-apps.py from id-apps/*/secrets.env. Do not edit.\n"
    write(env_out, head + env, 0o600)
    shown = ", ".join(f"{b.app} ({len(b.clients)} clients)" for b in bundles)
    print(f"id-apps: pacod-id takes the clients of id-apps/: {shown or 'none'}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
