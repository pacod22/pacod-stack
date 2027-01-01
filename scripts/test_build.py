"""Tests of which images are built before the start (make test): gw-broker, which the bootstrap
turns on later, is built with the others, and does not start before.

Each test makes a pacod-stack home of its own from the real scripts and stack.env.example, renders
it (scripts/init-secrets.sh, scripts/render-env.sh) and runs scripts/build.sh. `docker` is a
stand-in: it knows two services and their images, and writes down what it is asked to build.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HOME = Path(__file__).resolve().parent.parent
DOCKER = """\
#!/bin/sh
case "$1" in
compose)
	services='pacod-gw'
	case ",$COMPOSE_PROFILES," in *,broker,*) services='pacod-gw gw-broker' ;; esac
	case "$*" in
	*' config --services') printf '%s\\n' $services ;;
	*' config --format json')
		for s in $services; do printf '"%s":{"image":"%s:dev","build":{"context":"/nowhere"}},' "$s" "$s"; done |
			sed 's/^/{"name":"pacod-stack","services":{/; s/,$/}}/' ;;
	*' build '*) for s; do :; done; echo "$s" >>"$BUILT" ;;
	esac ;;
image) for i; do :; done; case " $PRESENT " in *" $i "*) echo sha256:0 ;; *) exit 1 ;; esac ;;
run) while [ $# -gt 0 ] && [ "$1" != jq ]; do shift; done; [ $# -eq 0 ] || exec "$@"; echo stand-in ;;
esac
"""


class BuildTest(unittest.TestCase):
    def setUp(self) -> None:
        top = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, top)
        self.home, self.built = top / "pacod-stack", top / "built"
        self.home.mkdir()
        for name in ("scripts", "config"):
            shutil.copytree(HOME / name, self.home / name, ignore=shutil.ignore_patterns("__pycache__"))
        shutil.copy(HOME / "compose.yml", self.home)
        (top / "pacod-ap" / "pacod-api").mkdir(parents=True)
        (top / "pacod-ap" / "pacod-api" / ".env.example").write_text("LOG_LEVEL=info\n")
        (top / "bin").mkdir()
        (top / "bin" / "docker").write_text(DOCKER)
        (top / "bin" / "docker").chmod(0o755)
        (self.home / ".state").mkdir()
        (self.home / ".state" / "deployment").write_text(".\n")
        self.env = {"PATH": f"{top / 'bin'}:{os.environ['PATH']}", "BUILT": str(self.built),
                    "PRESENT": "pacod-stack-tools:dev pacod-gw:dev"}

    def run_script(self, *args: str) -> None:
        done = subprocess.run(["sh", *args], cwd=self.home, env=self.env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def render(self, products: str) -> tuple[list[str], list[str]]:
        """The profiles that run, and those whose images are built."""
        (self.home / "stack.env").write_text(
            (HOME / "stack.env.example").read_text() + f"\nSTACK_DOMAIN=localhost\nSTACK_BIND=127.0.0.1\n"
            f"STACK_HTTP_PORT=8800\nSTACK_TLS_CERT=\nSTACK_TLS_KEY=\nSTACK_PRODUCTS={products}\n"
            "STACK_ADDONS=none\nEMBEDDINGS_BACKEND=mock\n")
        self.run_script("scripts/init-secrets.sh")
        self.run_script("scripts/render-env.sh")
        state = self.home / ".state"
        return tuple((state / f).read_text().strip().split(",") for f in ("profiles", "build-profiles"))

    def build(self, *args: str) -> list[str]:
        self.run_script("scripts/build.sh", *args)
        return self.built.read_text().split() if self.built.exists() else []

    def bootstrapped(self) -> None:
        state = self.home / ".state"
        (state / "bootstrap.env").write_text("GWB_GW_TOKEN=x\n")
        (state / "broker").mkdir()
        (state / "broker" / "gw-broker.yaml").write_text("organisations: []\n")

    def test_a_new_stack_builds_the_bridge_and_does_not_start_it(self) -> None:
        runs, builds = self.render("id,gw,broker")
        self.assertNotIn("broker", runs)
        self.assertEqual(builds, [*runs, "broker"])
        self.assertEqual(self.build("--missing"), ["gw-broker"])

    def test_after_the_bootstrap_both_have_it_once(self) -> None:
        self.bootstrapped()
        runs, builds = self.render("id,gw,broker")
        self.assertIn("broker", runs)
        self.assertEqual(builds, runs)

    def test_an_image_that_is_there_is_not_built(self) -> None:
        self.env["PRESENT"] += " gw-broker:dev"
        self.render("id,gw,broker")
        self.assertEqual(self.build("--missing"), [])

    def test_make_build_has_the_bridge_too(self) -> None:
        self.render("id,gw,broker")
        self.assertEqual(self.build(), ["pacod-gw", "gw-broker"])

    def test_no_bridge_without_both_products(self) -> None:
        for products in ("id,gw", "id,broker"):
            with self.subTest(products):
                runs, builds = self.render(products)
                self.assertEqual(builds, runs)
                self.assertNotIn("broker", builds)
        self.assertEqual(self.build("--missing"), [])

    def test_a_state_rendered_before_builds_what_runs(self) -> None:
        self.render("id,gw,broker")
        (self.home / ".state" / "build-profiles").unlink()
        self.assertEqual(self.build("--missing"), [])


if __name__ == "__main__":
    unittest.main()
