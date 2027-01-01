"""Third-party images, pinned by digest: postgres:18.6-alpine3.24@sha256:...

A tag can be moved by whoever publishes the image; a digest names one image for good. The tag stays
in front of it for the reader (Docker goes by the digest alone) and for `update`, which asks the
registry what the tag names now. The digest is the index's, which holds every platform.

  git ls-files | pins.py check [--root DIR]
      Fails on a third-party image without a digest, and on a tag with two digests, naming the file
      and the line.
  git ls-files | pins.py update [--root DIR] [<image>...]
      Gives every tag the digest it has in its registry now, in every file, and pins what is not
      pinned yet. Tags stay as they are. With names (python, postgres:18.6-alpine3.24) those only.

The files come in on standard input, relative to DIR. Of them these are read: Dockerfiles, YAML,
Makefiles, shell scripts and .env examples; vendor/ is left out (copies of another repository's
commit, never edited). Comments do not count, nor do this project's own images. `make pins` and
`make pins-update` run it on the stack's and the products' checkouts, and publish-project.yml on a
project before its images are built. Standard library only (Python 3.11 or newer).
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

DIGEST = r"sha256:[0-9a-f]{64}"
NAME = r"[a-z0-9]+(?:[._-]+[a-z0-9]+)*(?:/[a-z0-9]+(?:[._-]+[a-z0-9]+)*)*"
IMAGE = re.compile(rf"(?P<name>{NAME})(?::(?P<tag>\w[\w.-]*))?(?:@(?P<digest>{DIGEST}))?")
# The products' and the stack's own: built here, or published by publish-images.yml.
OWN = re.compile(r"(?:(?:docker\.io/|ghcr\.io/)?pacod22/)?(?:pacod|kb)-")
# In a script's text any word before a colon could be an image: these are, and so is a name with a
# slash and a tag that starts like a version (prom/prometheus:v3.15.0).
OFFICIAL = (
    "adminer|alpine|busybox|caddy|clickhouse|debian|docker|eclipse-temurin|golang|httpd|mongo|mysql|"
    "nginx|node|postgres|python|redis|registry|rust|traefik|ubuntu|valkey"
)
IN_TEXT = re.compile(
    rf"(?<![\w./@:$}}])(?<![\w}}]-)(?:(?:{OFFICIAL}):(?=[\w.-]*\d)|(?:{NAME}/)+{NAME}:(?=v?\d))"
    rf"\w[\w.-]*(?:@{DIGEST})?(?![\w/])"
)
YAML_IMAGE = re.compile(r"""^\s*(?:-\s+)?image:\s*["']?([^\s"'#]+)""")
DEFAULT = re.compile(r"\$\{\w+:?-([^${}]*)\}")
VARIABLE = re.compile(r"\$\{?(\w+)\}?")
INDEXES = (
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
)
MANIFESTS = (
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
)


class Failed(Exception):
    """What stops the run; its text is for the person who started it."""


@dataclass(frozen=True)
class Use:
    """An image a file names."""

    path: str
    line: int
    name: str
    tag: str
    digest: str
    # A tag made of variables beside a digest: Docker ignores the tag, so a new value does nothing.
    variable: bool = False

    @property
    def ref(self) -> str:
        return f"{self.name}:{self.tag}" if self.tag else self.name


# ---- reading --------------------------------------------------------------------------------------


def kind_of(path: str) -> str:
    """How a file is read; '' for one that is not."""
    parts = PurePosixPath(path)
    name = parts.name.lower()
    if {"vendor", "node_modules"} & set(parts.parts[:-1]) or name.endswith(".dockerignore"):
        return ""
    if name.endswith(".dockerfile") or name.split(".")[0] == "dockerfile":
        return "dockerfile"
    if name.endswith((".yml", ".yaml")):
        return "workflow" if ".github" in parts.parts else "yaml"
    if name.startswith(".env") or name.endswith((".env", ".env.example")):
        return "env"
    if name == "makefile" or name.endswith((".mk", ".sh")):
        return "text"
    return ""


def parse(path: str, line: int, value: str, variable: bool = False) -> Use | None:
    """The image a value names; None for an own one and for what is no image's name."""
    while (plain := DEFAULT.sub(r"\1", value)) != value:
        value = plain
    found = IMAGE.fullmatch(value)
    if not found or OWN.match(value):
        return None
    return Use(path, line, found["name"], found["tag"] or "", found["digest"] or "", variable)


def in_dockerfile(path: str, lines: list[str]) -> Iterator[Use | None]:
    arguments: dict[str, str] = {}
    stages = {"scratch"}
    continued = False  # a line of the instruction above it: a script's own words, such as Python's from
    for number, line in enumerate(lines, 1):
        first, continued = not continued, line.rstrip().endswith("\\")
        if found := re.match(r"#\s*syntax\s*=\s*(\S+)", line):
            yield parse(path, number, found[1])
        elif first and (found := re.match(r"ARG\s+(\w+)=(\S+)", line)):
            if len(stages) == 1:  # before the first FROM: what a FROM can use
                arguments[found[1]] = found[2].strip("\"'")
            if found[1].endswith("_IMAGE"):
                yield parse(path, number, found[2].strip("\"'"))
        elif first and (found := re.match(r"(?i)FROM\s+(?:--\S+\s+)*(\S+)(?:\s+AS\s+(\S+))?", line)):
            given = found[1]
            value = VARIABLE.sub(lambda v: arguments.get(v[1], v[0]), given)
            # An argument that is the whole image is reported where it is declared.
            whole = VARIABLE.fullmatch(given)
            if given not in stages and not (whole and whole[1].endswith("_IMAGE")):
                yield parse(path, number, value, variable=value != given)
            stages.add(found[2] or "")
        elif found := re.search(r"(?:--|,)from=([^\s,]+)", line):
            if found[1] not in stages and not found[1].isdigit() and not line.startswith("#"):
                yield parse(path, number, found[1])


def in_text(path: str, lines: list[str], comments: bool = False) -> Iterator[Use | None]:
    for number, line in enumerate(lines, 1):
        if comments or not line.lstrip().startswith("#"):
            for found in IN_TEXT.finditer(line):
                yield parse(path, number, found[0])


def in_yaml(path: str, lines: list[str]) -> Iterator[Use | None]:
    for number, line in enumerate(lines, 1):
        if found := YAML_IMAGE.match(line):
            yield parse(path, number, found[1])


def uses(path: str, text: str) -> list[Use]:
    lines = text.splitlines()
    kind = kind_of(path)
    found: Iterator[Use | None] = iter(())
    if kind == "dockerfile":
        found = in_dockerfile(path, lines)
    elif kind == "yaml":
        found = in_yaml(path, lines)
    elif kind in ("workflow", "text", "env"):
        # An example of a setting is a comment in an .env file, and is meant to be used as it is.
        found = in_text(path, lines, comments=kind == "env")
    return [use for use in found if use]


def read(root: Path, paths: list[str]) -> dict[str, str]:
    """The text of every file that is read; a link is its target's business."""
    files = [(p, root / p) for p in paths if kind_of(p)]
    return {p: f.read_text(encoding="utf-8") for p, f in files if f.is_file() and not f.is_symlink()}


# ---- check ----------------------------------------------------------------------------------------


def problems(found: list[Use]) -> list[str]:
    lines = []
    digests: dict[str, dict[str, Use]] = {}
    for use in found:
        at = f"{use.path}:{use.line}"
        if not use.digest:
            lines.append(f"{at}: {use.ref} has no digest")
        elif use.variable:
            lines.append(f"{at}: {use.ref} has its tag from an argument, which does nothing beside a digest")
        elif use.tag:
            digests.setdefault(use.ref, {}).setdefault(use.digest, use)
    for ref, of_ref in digests.items():
        if len(of_ref) > 1:
            places = ", ".join(f"{u.path}:{u.line} ({d[7:19]})" for d, u in of_ref.items())
            lines.append(f"{ref} has {len(of_ref)} digests: {places}")
    return lines


# ---- update ---------------------------------------------------------------------------------------


def address(name: str) -> tuple[str, str]:
    """An image's registry and its name there."""
    host, _, rest = name.partition("/")
    if not rest or not ("." in host or host == "localhost"):
        host, rest = "docker.io", name
    if host == "docker.io":
        return "registry-1.docker.io", rest if "/" in rest else f"library/{rest}"
    return host, rest


def ask(url: str, method: str = "GET", token: str = "") -> urllib.request.Request:
    headers = {"Accept": ", ".join((*INDEXES, *MANIFESTS)), "User-Agent": "pins.py"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return urllib.request.Request(url, method=method, headers=headers)


def resolve(ref: str) -> tuple[str, bool]:
    """The digest a tag has now, and whether it is an index (every platform) or one image."""
    name, _, tag = ref.rpartition(":")
    host, repository = address(name)
    url = f"https://{host}/v2/{repository}/manifests/{tag}"
    try:
        try:
            # HEAD: Docker Hub does not count it as a pull.
            answer = urllib.request.urlopen(ask(url, "HEAD"), timeout=30)
        except urllib.error.HTTPError as refused:
            if refused.code != 401:
                raise
            # Public images too want a token, which anyone gets.
            challenge = dict(re.findall(r'(\w+)="([^"]*)"', refused.headers.get("WWW-Authenticate", "")))
            realm = challenge.pop("realm", "")
            if not realm.startswith("https://"):
                raise
            challenge.setdefault("scope", f"repository:{repository}:pull")
            with urllib.request.urlopen(ask(f"{realm}?{urllib.parse.urlencode(challenge)}"), timeout=30) as given:
                body = json.load(given)
            token = body.get("token") or body.get("access_token") or ""
            answer = urllib.request.urlopen(ask(url, "HEAD", token), timeout=30)
        with answer:
            digest = answer.headers.get("Docker-Content-Digest", "")
            media = answer.headers.get("Content-Type", "").split(";")[0]
    except (OSError, ValueError) as error:
        raise Failed(f"{ref}: {error}") from error
    if not re.fullmatch(DIGEST, digest):
        raise Failed(f"{ref}: {host} names no digest")
    return digest, media in INDEXES


def rewrite(text: str, here: list[Use], pinned: set[Use], now: dict[str, str]) -> str:
    """A file's text with the digests of `now`: the images it names, and every digest known by now."""
    for ref in {use.ref for use in here if not use.digest and use.ref in now}:
        text = re.sub(rf"(?<![\w./])(?<![\w}}]-){re.escape(ref)}(?![\w.@-])", f"{ref}@{now[ref]}", text)
    for use in pinned:
        # By the tag alone: the name can stand elsewhere, as in an .env file's IMAGE_TAG=v1@sha256:...
        text = text.replace(f"{use.tag}@{use.digest}", f"{use.tag}@{now[use.ref]}")
    return text


def update(root: Path, files: dict[str, str], only: list[str]) -> list[str]:
    """Writes the files that change, and returns what changed."""
    found = {path: uses(path, text) for path, text in files.items()}
    every = [use for of_file in found.values() for use in of_file if use.tag]
    wanted = sorted({u.ref for u in every if not only or u.ref in only or u.name in only})
    if missing := [o for o in only if o not in {x for u in every for x in (u.ref, u.name)}]:
        raise Failed(f"no file names {', '.join(missing)}")
    with ThreadPoolExecutor(8) as pool:
        answers = dict(zip(wanted, pool.map(resolve, wanted), strict=True))
    now = {ref: digest for ref, (digest, _) in answers.items()}
    pinned = {u for u in every if u.digest and u.ref in now}
    lines = []
    for ref in wanted:
        before = {u.digest for u in every if u.ref == ref}
        if before != {now[ref]}:
            was = ", ".join(sorted(d[7:19] or "no digest" for d in before))
            lines.append(f"{ref}: {was} -> {now[ref][7:19]}")
        if not answers[ref][1]:
            lines.append(f"{ref}: one platform only, its registry has no index for it")
    for path, text in files.items():
        if (new := rewrite(text, found[path], pinned, now)) != text:
            (root / path).write_text(new, encoding="utf-8")
            lines.append(f"  wrote {path}")
    return lines


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="pins.py", description="Third-party images, pinned by digest.")
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("check", "update"):
        p = commands.add_parser(name)
        p.add_argument("--root", type=Path, default=Path())
        if name == "update":
            p.add_argument("images", nargs="*")
    a = parser.parse_args(argv)
    try:
        files = read(a.root, sys.stdin.read().splitlines())
        if not files:
            raise Failed("no file to read: give their names on standard input (git ls-files)")
        if a.command == "update":
            print("\n".join(update(a.root, files, a.images)) or "every tag has the digest it had")
            files = read(a.root, list(files))
        found = [use for path, text in files.items() for use in uses(path, text)]
        if wrong := problems(found):
            raise Failed("\n".join([*wrong, "make pins-update in pacod-stack pins them (README: Third-party images)"]))
        print(f"pins: {len({u.ref for u in found})} third-party images, all by digest ({len(files)} files read)")
    except Failed as failed:
        print(f"pins.py: {failed}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
