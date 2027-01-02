"""Tests of where the products' images come from (make test): make up-hub's published ones, make
up-build's own, and that the choice stays (scripts/images-from.sh, scripts/render-env.sh, scripts/build.sh).

Each test makes a pacod-stack home of its own from the real scripts, as test_build.py does. `docker`
is a stand-in that writes down what it is asked to pull and build; it takes a service as built while
the compose file it is given lists nothing of overlays/hub/ (a comment may name it). `git` is one too: the tools image has none.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HOME = Path(__file__).resolve().parent.parent
HUB = HOME / "overlays" / "hub"
COMMIT = "0123456789abcdef0123456789abcdef01234567"
DOCKER = """\
#!/bin/sh
case "$1" in
compose)
	file=; for a; do [ "$last" = -f ] && file=$a; last=$a; done
	hub=; grep -q -e "- overlays/hub/" "$file" && hub=1
	case "$*" in
	*' config --services') echo pacod-gw; echo gw-console; echo own ;;
	*' config --images') [ -z "$hub" ] || printf 'pacod22/%s:0.6.0\\n' pacod-gw-core pacod-gw-ui; echo own:dev ;;
	*' config --format json')
		if [ -n "$hub" ]; then
			echo '{"name":"p","services":{"pacod-gw":{"image":"pacod22/pacod-gw-core:0.6.0"},"gw-console":{"image":"pacod22/pacod-gw-ui:0.6.0"},"own":{"build":{"context":"/nowhere"}}}}'
		else
			echo '{"name":"p","services":{"pacod-gw":{"image":"pacod-gw-core:dev","build":{"context":"/nowhere"}},"gw-console":{"image":"pacod-gw-ui:dev","build":{"context":"/nowhere"}},"own":{"build":{"context":"/nowhere"}}}}'
		fi ;;
	*' pull '*) echo "pull ${*#* pull }" >>"$DONE"; [ -z "$FAIL_PULL" ] || { echo 'not found' >&2; exit 1; } ;;
	*' build '*) echo "build $last" >>"$DONE"; [ -z "$FAIL_BUILD" ] || exit 1 ;;
	esac ;;
image)
	for i; do :; done
	case "$*" in *opencontainers*) echo "https://github.com/pacod22/pacod-gw $COMMIT"; exit ;; esac
	case " $PRESENT " in *" $i "*) echo sha256:0 ;; *) exit 1 ;; esac ;;
run) while [ $# -gt 0 ] && [ "$1" != jq ]; do shift; done; [ $# -eq 0 ] || exec "$@"; echo stand-in ;;
esac
"""
GIT = """\
#!/bin/sh
case "$*" in *"rev-list --count $COMMIT..HEAD"*) [ -n "$NEWER" ] || exit 128; echo "$NEWER" ;; *) exit 1 ;; esac
"""


class ChoiceTest(unittest.TestCase):
    def setUp(self) -> None:
        top = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, top)
        self.home, self.done = top / "pacod-stack", top / "done"
        self.home.mkdir()
        for name in ("scripts", "config", "overlays"):
            shutil.copytree(HOME / name, self.home / name, ignore=shutil.ignore_patterns("__pycache__"))
        shutil.copy(HOME / "compose.yml", self.home)
        (top / "pacod-ap" / "pacod-api").mkdir(parents=True)
        (top / "pacod-ap" / "pacod-api" / ".env.example").write_text("LOG_LEVEL=info\n")
        (top / "pacod-gw").mkdir()
        (top / "bin").mkdir()
        for name, text in (("docker", DOCKER), ("git", GIT)):
            (top / "bin" / name).write_text(text)
            (top / "bin" / name).chmod(0o755)
        self.state = self.home / ".state"
        self.state.mkdir()
        (self.state / "deployment").write_text(".\n")
        self.env = {"PATH": f"{top / 'bin'}:{os.environ['PATH']}", "DONE": str(self.done), "COMMIT": COMMIT,
                    "FAIL_PULL": "", "FAIL_BUILD": "", "NEWER": "", "PRESENT": "pacod-stack-tools:dev"}
        (self.home / "stack.env").write_text(
            (HOME / "stack.env.example").read_text() + "\nSTACK_DOMAIN=localhost\nSTACK_BIND=127.0.0.1\n"
            "STACK_HTTP_PORT=8800\nSTACK_TLS_CERT=\nSTACK_TLS_KEY=\nSTACK_PRODUCTS=gw,cms\nSTACK_ADDONS=none\n"
            "EMBEDDINGS_BACKEND=mock\n")
        self.sh("scripts/init-secrets.sh")
        self.sh("scripts/render-env.sh")

    def sh(self, *args: str, code: int = 0) -> str:
        done = subprocess.run(["sh", *args], cwd=self.home, env=self.env, capture_output=True, text=True)
        self.assertEqual(done.returncode, code, done.stdout + done.stderr)
        return done.stdout + done.stderr

    def choose(self, *args: str, code: int = 0) -> str:
        return self.sh("scripts/images-from.sh", *args, code=code)

    def asked(self) -> list[str]:
        """What docker was asked to pull and build since the last look."""
        lines = self.done.read_text().splitlines() if self.done.exists() else []
        self.done.unlink(missing_ok=True)
        return lines

    def compose(self, name: str = "compose.yml") -> str:
        return (self.state / name).read_text()

    def version(self) -> str:
        return re.search(r"^STACK_HUB_VERSION=(.*)$", (self.state / "env" / "stack.env").read_text(), re.M)[1]

    def test_a_new_stack_builds(self) -> None:
        self.assertNotIn("- overlays/hub/", self.compose())
        self.assertNotIn("- overlays/hub/", self.compose("compose.all.yml"))
        self.assertEqual(self.version(), "")
        self.sh("scripts/build.sh", "--missing")
        self.assertEqual(self.asked(), ["build pacod-gw", "build gw-console", "build own"])

    def test_hub_pulls_and_builds_only_what_is_not_published(self) -> None:
        self.choose("hub", "0.6.0")
        self.assertEqual(self.asked(), ["pull --policy missing --ignore-buildable", "build own"])
        self.assertEqual(self.version(), "0.6.0")

    def test_the_overlay_follows_the_stacks_own_for_the_products_that_run(self) -> None:
        self.choose("hub", "0.6.0")
        for product in ("id", "gw", "cms"):
            self.assertIn(f"      - overlays/{product}.yml\n      - overlays/hub/{product}.yml\n", self.compose())
        self.assertNotIn("overlays/hub/kb.yml", self.compose())
        everything = self.compose("compose.all.yml")
        for path in HUB.glob("*.yml"):
            self.assertIn(f"      - overlays/{path.name}\n      - overlays/hub/{path.name}\n", everything)
        self.assertNotIn("overlays/hub/exporters.yml", everything)

    def test_the_choice_stays_when_rendered_again(self) -> None:
        self.choose("hub", "0.6.0")
        before = self.compose()
        self.sh("scripts/render-env.sh")
        self.assertEqual(self.compose(), before)
        self.assertEqual((self.state / "images-from").read_text(), "hub 0.6.0\n")

    def test_back_to_building_builds_every_image(self) -> None:
        self.choose("hub", "0.6.0")
        self.asked()
        self.env["PRESENT"] += " pacod-gw-core:dev pacod-gw-ui:dev"
        self.choose("build")
        self.assertEqual(self.asked(), ["build pacod-gw", "build gw-console", "build own"])
        self.assertNotIn("- overlays/hub/", self.compose())
        self.assertFalse((self.state / "images-from").exists())

    def test_a_failed_pull_keeps_the_builds(self) -> None:
        before = self.compose()
        self.env["FAIL_PULL"] = "1"
        said = self.choose("hub", "9.9.9", code=1)
        self.assertIn("the stack keeps its choice: build", said)
        self.assertEqual((self.compose(), self.version()), (before, ""))
        self.assertFalse((self.state / "images-from").exists())

    def test_a_failed_pull_keeps_the_version_it_had(self) -> None:
        self.choose("hub", "0.6.0")
        self.env["FAIL_PULL"] = "1"
        self.choose("hub", "9.9.9", code=1)
        self.assertEqual((self.state / "images-from").read_text(), "hub 0.6.0\n")
        self.assertEqual(self.version(), "0.6.0")

    def test_a_failed_build_keeps_the_published_images(self) -> None:
        self.choose("hub", "0.6.0")
        self.env["FAIL_BUILD"] = "1"
        self.choose("build", code=1)
        self.assertEqual((self.state / "images-from").read_text(), "hub 0.6.0\n")
        self.assertIn("overlays/hub/gw.yml", self.compose())

    def test_what_is_no_version_is_refused(self) -> None:
        for version in ("", "-x", "0.6.0 x", "0.6.0/x", "$(id)", "a\nb"):
            with self.subTest(version):
                self.choose("hub", version, code=2)
                self.assertFalse((self.state / "images-from").exists())

    def test_redeploy_pulls_a_published_service_and_builds_an_own_one(self) -> None:
        self.choose("hub", "0.6.0")
        self.asked()
        self.sh("scripts/build.sh", "gw-console", "own")
        self.assertEqual(self.asked(), ["pull --policy missing --ignore-buildable gw-console own", "build own"])

    def test_the_note_names_a_checkout_that_is_newer(self) -> None:
        self.env["NEWER"] = "3"
        self.assertEqual(self.choose("note", "up", "0.6.0"), "")  # built here: scripts/stale-images.sh's
        self.choose("hub", "0.6.0")
        said = self.choose("note", "up", "0.6.0")
        self.assertIn(f"../pacod-gw: 3 since {COMMIT[:7]}", said)
        self.assertIn("make up-build", said)
        self.assertNotIn("moves it there", said)
        for nothing in ("0", ""):  # no newer commit; a checkout that does not know the images' commit
            self.env["NEWER"] = nothing
            self.assertEqual(self.choose("note", "up", "0.6.0"), "")

    def test_the_note_says_when_the_checkout_is_another_release(self) -> None:
        self.choose("hub", "0.6.0")
        self.assertIn("this checkout goes with 0.7.0: make up-hub moves it there", self.choose("note", "start", "0.7.0"))


class NamesTest(unittest.TestCase):
    """overlays/hub/ against what is published, and the release it is for."""

    OVERLAYS = {"id": "pacod-id", "gw": "pacod-gw", "ap": "pacod-ap", "cms": "pacod-cms", "kb": "pacod-kb",
                "bench": "pacod-benchmark", "broker": "pacod-broker", "agg": "pacod-aggregator"}
    # Published and not in the stack: the gateway in one container, for other people's own stacks.
    NOT_RUN = {"pacod-gw-lite"}

    def services(self, product: str) -> dict[str, list[str]]:
        text = re.sub(r"(?m)^\s*#.*\n", "", (HUB / f"{product}.yml").read_text())
        found = re.findall(r"(?m)^  ([a-z0-9-]+):\n((?:    .*\n)+)", text)
        return {name: [line.strip() for line in body.splitlines()] for name, body in found}

    def test_every_product_has_its_published_images(self) -> None:
        projects = json.loads((HOME / "publish" / "images.json").read_text())["projects"]
        self.assertEqual({p.stem for p in HUB.glob("*.yml")}, set(self.OVERLAYS))
        for product, repository in self.OVERLAYS.items():
            with self.subTest(product):
                published = {i["image"] for job in projects[repository]["jobs"] for i in job["images"]}
                used = set()
                for name, lines in self.services(product).items():
                    image = re.fullmatch(r"image: pacod22/([a-z0-9-]+):\$\{STACK_HUB_VERSION\}", lines[0])
                    self.assertIsNotNone(image, f"{name}: {lines[0]}")
                    used.add(image[1])
                    # gw-load-mock has no build to take out (overlays/gw.yml).
                    self.assertEqual(lines[1:], ["pull_policy: missing"] if name == "gw-load-mock" else ["build: !reset null"])
                self.assertEqual(used, published - self.NOT_RUN)

    def test_the_release_has_its_notes(self) -> None:
        version = re.search(r"^HUB_VERSION \?= (\S+)$", (HOME / "Makefile").read_text(), re.M)[1]
        self.assertTrue((HOME / "docs" / "releases" / f"{version}.md").is_file(), f"HUB_VERSION {version}: no release notes")

    def test_the_home_page_names_the_release(self) -> None:
        version = re.search(r"^HUB_VERSION \?= (\S+)$", (HOME / "Makefile").read_text(), re.M)[1]
        for page in ("index.html", "llms.txt"):
            with self.subTest(page):
                text = (HOME / "home" / page).read_text()
                self.assertEqual(set(re.findall(r"Official release (\d[\w.-]*)", text)), {version})
                self.assertEqual(set(re.findall(r"pacod-stack/releases/tag/v([\w.-]+)", text)), {version})


if __name__ == "__main__":
    unittest.main()
