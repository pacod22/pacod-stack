"""Tests of scripts/pins.py (make test). No registry is asked."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("pins", HERE / "pins.py")
assert spec and spec.loader
pins = importlib.util.module_from_spec(spec)
sys.modules["pins"] = pins
spec.loader.exec_module(pins)

OLD, NEW = "sha256:" + "a" * 64, "sha256:" + "b" * 64


def refs(path: str, text: str) -> list[str]:
    return [use.ref for use in pins.uses(path, text)]


class ReadingTest(unittest.TestCase):
    def test_which_files(self) -> None:
        for path, kind in {
            "Dockerfile": "dockerfile",
            "Dockerfile.api": "dockerfile",
            "deploy/docker/ui.Dockerfile": "dockerfile",
            "deploy/docker/ui.Dockerfile.dockerignore": "",
            "docker-compose.yml": "yaml",
            ".github/workflows/ci.yml": "workflow",
            "Makefile": "text",
            "scripts/e2e.sh": "text",
            ".env.example": "env",
            "vendor/pacod-id/Dockerfile": "",
            "README.md": "",
        }.items():
            with self.subTest(path):
                self.assertEqual(pins.kind_of(path), kind)

    def test_dockerfile(self) -> None:
        text = f"""# syntax=docker/dockerfile:1
# FROM old:1
ARG NODE_IMAGE=node:24@{OLD}
ARG VERSION=3.13
FROM --platform=$BUILDPLATFORM ${{NODE_IMAGE}} AS base
FROM base AS build
COPY --from=ghcr.io/astral-sh/uv:0.11.8 /uv /bin/uv
COPY --from=base --chown=node:node /app /app
RUN python -c "\\
from marker.models import x; \\
print(x)"
FROM python:${{VERSION}}-slim
FROM scratch
COPY --from=0 /a /a
"""
        self.assertEqual(
            refs("Dockerfile", text),
            ["docker/dockerfile:1", "node:24", "ghcr.io/astral-sh/uv:0.11.8", "python:3.13-slim"],
        )

    def test_a_version_argument_beside_a_digest_is_refused(self) -> None:
        # Docker would go by the digest: another VERSION would change nothing, without a word.
        text = f"ARG VERSION=3.13\nFROM python:${{VERSION}}-slim@{OLD}\n"
        self.assertIn("does nothing beside a digest", pins.problems(pins.uses("Dockerfile", text))[0])

    def test_yaml(self) -> None:
        text = """
    image: postgres:18 # a comment
  - image: "redis"
    image: ${MONGO_IMAGE:-mongo:8.3}
    image: qdrant/qdrant:${TAG:-v1}
    image: ${PGW_REGISTRY:-}pacod-gw-core:${PGW_VERSION:-0.1.0}
    image: ${PACOD_GATE_IMAGE:-ghcr.io/pacod22/pacod-gate:latest}
    image: kb-ui
    image: {{ include "chart.image" . }}
    # image: caddy:2
    url: http://pacod-postgres:5432
"""
        self.assertEqual(refs("compose.yml", text), ["postgres:18", "redis", "mongo:8.3", "qdrant/qdrant:v1"])

    def test_scripts(self) -> None:
        text = """docker run --rm -v "$PWD:/src:ro" alpine:3.22 sh
NODE_IMAGE=${NODE_IMAGE:-node:24-alpine}
PROM := prom/prometheus:v3.15.0
docker run --user node:node -e URL=redis://ap-redis:6379 -p 127.0.0.1:80:80 pacod-id:dev
curl http://caddy:2019/ pacod-postgres:5432
# alpine:3.20 in a comment
"""
        want = ["alpine:3.22", "node:24-alpine", "prom/prometheus:v3.15.0"]
        self.assertEqual(refs("run.sh", text), want)
        self.assertEqual(refs(".github/workflows/ci.yml", text), want)

    def test_an_example_of_a_setting_counts(self) -> None:
        self.assertEqual(refs(".env.example", "# MONGO_IMAGE=mongo:7.0.45\n"), ["mongo:7.0.45"])


class Case(unittest.TestCase):
    def setUp(self) -> None:
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.dir = Path(scratch.name)
        self.now = {"caddy:2": (NEW, True), "qdrant/qdrant:v1": (NEW, True)}

    def write(self, **files: str) -> None:
        for name, text in files.items():
            (self.dir / name.replace("__", ".")).write_text(text, encoding="utf-8")

    def text(self, name: str) -> str:
        return (self.dir / name).read_text(encoding="utf-8")

    def run_it(self, *argv: str) -> tuple[int, str]:
        """pins.py on the files of the directory: its exit code and all it says."""
        names = "\n".join(sorted(p.name for p in self.dir.iterdir()))
        said = io.StringIO()
        with (
            mock.patch.object(pins, "resolve", lambda ref: self.now[ref]),
            mock.patch.object(pins.sys, "stdin", io.StringIO(names)),
            contextlib.redirect_stdout(said),
            contextlib.redirect_stderr(said),
        ):
            return pins.main([argv[0], "--root", str(self.dir), *argv[1:]]), said.getvalue()


class CheckTest(Case):
    def test_pinned(self) -> None:
        self.write(a__yml=f"image: caddy:2@{OLD}\n", b__sh=f"docker run caddy:2@{OLD}\n")
        code, said = self.run_it("check")
        self.assertEqual((code, said), (0, "pins: 1 third-party images, all by digest (2 files read)\n"))

    def test_an_image_without_a_digest_is_named(self) -> None:
        self.write(a__yml="services:\n  x:\n    image: caddy:2\n")
        code, said = self.run_it("check")
        self.assertEqual(code, 1)
        self.assertIn("a.yml:3: caddy:2 has no digest", said)

    def test_a_tag_with_two_digests_is_refused(self) -> None:
        self.write(a__yml=f"image: caddy:2@{OLD}\n", b__yml=f"image: caddy:2@{NEW}\n")
        code, said = self.run_it("check")
        self.assertEqual(code, 1)
        self.assertRegex(said, r"caddy:2 has 2 digests: a\.yml:1 .*b\.yml:1")

    def test_nothing_to_read_is_no_success(self) -> None:
        self.assertEqual(self.run_it("check")[0], 1)


class UpdateTest(Case):
    def test_every_file_gets_the_digest_of_now(self) -> None:
        self.write(
            a__yml=f"image: caddy:2@{OLD}\nimage: caddy:2-alpine@{OLD}\n",
            b__sh="docker run caddy:2 caddy:2.1-x # caddy:2\n",
            c__yml=f"image: qdrant/qdrant:${{TAG:-v1@{OLD}}}\n",
            d__env=f"TAG=v1@{OLD}\n",
        )
        self.now |= {"caddy:2-alpine": (OLD, True), "caddy:2.1-x": (NEW, True)}
        code, said = self.run_it("update")
        self.assertEqual(code, 0, said)
        self.assertEqual(self.text("a.yml"), f"image: caddy:2@{NEW}\nimage: caddy:2-alpine@{OLD}\n")
        self.assertEqual(self.text("b.sh"), f"docker run caddy:2@{NEW} caddy:2.1-x@{NEW} # caddy:2@{NEW}\n")
        self.assertEqual(self.text("c.yml"), f"image: qdrant/qdrant:${{TAG:-v1@{NEW}}}\n")
        self.assertEqual(self.text("d.env"), f"TAG=v1@{NEW}\n")

    def test_only_the_named_ones(self) -> None:
        self.write(a__yml=f"image: caddy:2@{OLD}\nimage: qdrant/qdrant:v1@{OLD}\n")
        self.assertEqual(self.run_it("update", "caddy")[0], 0)
        self.assertEqual(self.text("a.yml"), f"image: caddy:2@{NEW}\nimage: qdrant/qdrant:v1@{OLD}\n")
        code, said = self.run_it("update", "cady")
        self.assertEqual(code, 1)
        self.assertIn("no file names cady", said)

    def test_one_platform_is_said(self) -> None:
        self.write(a__yml="image: caddy:2\n")
        self.now["caddy:2"] = (NEW, False)
        self.assertIn("one platform only", self.run_it("update")[1])


class AddressTest(unittest.TestCase):
    def test_registries(self) -> None:
        for name, want in {
            "postgres": ("registry-1.docker.io", "library/postgres"),
            "prom/prometheus": ("registry-1.docker.io", "prom/prometheus"),
            "docker.io/prom/prometheus": ("registry-1.docker.io", "prom/prometheus"),
            "gcr.io/cadvisor/cadvisor": ("gcr.io", "cadvisor/cadvisor"),
        }.items():
            with self.subTest(name):
                self.assertEqual(pins.address(name), want)


if __name__ == "__main__":
    unittest.main()
