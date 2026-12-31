"""Tests of scripts/images.py and publish/images.json (make test). Nothing is built or pushed."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
WORKFLOW = HERE.parent / ".github" / "workflows" / "publish-images.yml"
spec = importlib.util.spec_from_file_location("images", HERE / "images.py")
assert spec and spec.loader
images = importlib.util.module_from_spec(spec)
sys.modules["images"] = images
spec.loader.exec_module(images)

COMMIT = "0123456789abcdef0123456789abcdef01234567"
AMD, ARM = "sha256:" + "a" * 64, "sha256:" + "b" * 64
MANIFEST = {
    "namespace": "example",
    "source": "https://git.example.org",
    "projects": {
        "shop": {
            "version": "Cargo.toml",
            "jobs": [
                {
                    "name": "rust",
                    "large": True,
                    "images": [
                        {"image": "shop-api", "file": "Dockerfile", "target": "api"},
                        {"image": "shop-job", "file": "Dockerfile", "args": {"MODULE": "job"}},
                    ],
                },
                {
                    "name": "tool",
                    "images": [
                        {
                            "image": "shop-tool",
                            "file": "pack/Dockerfile",
                            "context": "pack",
                            "stages": {"program": {"file": "pack/Dockerfile.program"}},
                        }
                    ],
                },
            ],
        },
        "blog": {"version": "pom.xml", "jobs": []},
    },
}


class Case(unittest.TestCase):
    def setUp(self) -> None:
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.dir = Path(scratch.name)

    def write(self, name: str, text: str) -> Path:
        path = self.dir / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path


class ListTest(unittest.TestCase):
    """publish/images.json itself."""

    def setUp(self) -> None:
        self.manifest = images.load()
        self.images = [i for p in self.manifest["projects"].values() for i in images.images_of(p)]

    def test_names_are_docker_hubs_and_appear_once(self) -> None:
        names = [image["image"] for image in self.images]
        self.assertEqual(len(names), len(set(names)))
        for name in names:
            self.assertRegex(name, r"^[a-z0-9]+(-[a-z0-9]+)*$")

    def test_keys_are_known(self) -> None:
        # A misspelt key would be ignored, and the image built without it.
        for project in self.manifest["projects"].values():
            self.assertLessEqual(set(project), {"version", "jobs"})
            jobs = [job["name"] for job in project["jobs"]]
            self.assertEqual(len(jobs), len(set(jobs)))
            for job in project["jobs"]:
                self.assertLessEqual(set(job), {"name", "large", "images"})
        for image in self.images:
            self.assertLessEqual(
                set(image), {"image", "file", "context", "target", "args", "stages"}
            )

    def test_the_workflow_offers_every_project(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        options = re.search(r"options:\n((?:\s+- \S+\n)+)", text)
        assert options
        self.assertEqual(
            re.findall(r"- (\S+)", options[1]), ["all", *self.manifest["projects"]]
        )

    def test_only_a_person_starts_the_workflow(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        triggers = text[text.index("\non:\n") + 5 : text.index("\npermissions:")]
        self.assertEqual(re.findall(r"(?m)^  (\w+):", triggers), ["workflow_dispatch"])


class SelectTest(unittest.TestCase):
    def test_all_or_one(self) -> None:
        self.assertEqual(images.select(MANIFEST, "all", ""), ["shop", "blog"])
        self.assertEqual(images.select(MANIFEST, "shop", "1.2.3"), ["shop"])

    def test_refusals(self) -> None:
        for choice, version in [
            ("all", "1.2.3"),
            ("shoes", ""),
            ("shop", "1.2+build"),
            ("shop", "$(id)"),
            ("shop", "-x"),
            ("shop", "latest"),
            ("shop", "sha-0123456"),
        ]:
            with self.subTest(choice=choice, version=version), self.assertRaises(images.Refused):
                images.select(MANIFEST, choice, version)


class CommitTest(unittest.TestCase):
    def test_whole_ids_of_both_kinds(self) -> None:
        for commit in (COMMIT, "0" * 64):
            self.assertEqual(images.commit_id(commit), commit)
        for commit in ("0123456", "0" * 41, "0" * 65, "main", COMMIT.upper()):
            with self.subTest(commit), self.assertRaises(images.argparse.ArgumentTypeError):
                images.commit_id(commit)


class VersionTest(Case):
    def test_each_kind_of_file(self) -> None:
        for name, text in {
            "Cargo.toml": '[workspace]\nmembers = []\n[workspace.package]\nversion = "0.3.1"\n',
            "crate/Cargo.toml": '[package]\nname = "x"\nversion = "0.3.1"\n',
            "pyproject.toml": '[project]\nname = "x"\nversion = "0.3.1"\n',
            "pom.xml": '<project xmlns="http://maven.apache.org/POM/4.0.0"><parent>'
            "<version>4.1.4</version></parent><version>0.3.1</version></project>",
        }.items():
            with self.subTest(name):
                self.assertEqual(images.read_version(self.write(name, text)), "0.3.1")

    def test_a_missing_version_is_refused(self) -> None:
        with self.assertRaisesRegex(images.Refused, "states no version"):
            images.read_version(self.write("Cargo.toml", "[workspace]\nmembers = []\n"))
        with self.assertRaisesRegex(images.Refused, "no pom.xml"):
            images.read_version(self.dir / "pom.xml")


class PlanTest(Case):
    def setUp(self) -> None:
        super().setUp()
        self.write("Cargo.toml", '[workspace.package]\nversion = "0.3.1"\n')
        self.write("Dockerfile", "FROM scratch AS base\nFROM base AS api\n")
        self.write("pack/Dockerfile", "FROM scratch\n")
        self.write("pack/Dockerfile.program", "FROM scratch\n")
        self.shop = MANIFEST["projects"]["shop"]

    def test_a_job_for_each_architecture_on_its_own_runner(self) -> None:
        version, jobs = images.plan(self.shop, self.dir, "")
        self.assertEqual(version, "0.3.1")
        self.assertEqual(
            [(j["job"], j["arch"], j["runner"], j["large"]) for j in jobs],
            [
                ("rust", "amd64", "ubuntu-24.04", True),
                ("rust", "arm64", "ubuntu-24.04-arm", True),
                ("tool", "amd64", "ubuntu-24.04", False),
                ("tool", "arm64", "ubuntu-24.04-arm", False),
            ],
        )

    def test_a_given_version_wins(self) -> None:
        self.assertEqual(images.plan(self.shop, self.dir, "2.0.0")[0], "2.0.0")

    def test_what_is_missing_is_named(self) -> None:
        self.write("Dockerfile", "FROM scratch AS base\n")
        with self.assertRaisesRegex(images.Refused, "shop-api: Dockerfile has no stage api"):
            images.plan(self.shop, self.dir, "")
        self.write("Dockerfile", "FROM scratch AS api\n")
        (self.dir / "pack/Dockerfile.program").unlink()
        with self.assertRaisesRegex(images.Refused, "shop-tool: no pack/Dockerfile.program"):
            images.plan(self.shop, self.dir, "")


class DockerTest(Case):
    """build and tag, with Docker replaced by a recorder."""

    def setUp(self) -> None:
        super().setUp()
        self.calls: list[list[str]] = []
        self.platforms = ["amd64", "arm64"]
        for patch in (
            mock.patch.object(images.subprocess, "run", self.docker),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            patch.__enter__()
            self.addCleanup(patch.__exit__, None, None, None)

    def docker(self, command: list[str], **_: object) -> subprocess.CompletedProcess[bytes]:
        self.calls.append(command)
        if "--metadata-file" in command:
            path = Path(command[command.index("--metadata-file") + 1])
            path.write_text(json.dumps({"containerimage.digest": AMD}), encoding="utf-8")
        index = {"manifests": [{"platform": {"os": "linux", "architecture": p}} for p in self.platforms]}
        return subprocess.CompletedProcess(command, 0, json.dumps(index).encode())

    def build(self, job: str, push: bool) -> None:
        images.build(
            MANIFEST,
            "shop",
            job,
            source=self.dir,
            version="0.3.1",
            commit=COMMIT,
            arch="amd64",
            push=push,
            digests=self.dir / "digests",
        )

    def test_a_push_goes_by_digest_and_records_it(self) -> None:
        self.build("rust", push=True)
        api, job = self.calls
        output = api[api.index("--output") + 1]
        self.assertIn("name=docker.io/example/shop-api,push-by-digest=true", output)
        self.assertEqual(api[api.index("--target") + 1], "api")
        self.assertIn(f"org.opencontainers.image.revision={COMMIT}", api)
        self.assertIn("org.opencontainers.image.source=https://git.example.org/shop", api)
        self.assertIn("VERSION=0.3.1", api)
        self.assertIn("MODULE=job", job)
        self.assertEqual((self.dir / "digests/shop-api.amd64").read_text(), AMD)
        self.assertEqual((self.dir / "digests/shop-job.amd64").read_text(), AMD)

    def test_without_push_nothing_leaves_the_machine(self) -> None:
        self.build("rust", push=False)
        self.assertEqual([c[c.index("--output") + 1] for c in self.calls], ["type=cacheonly"] * 2)
        self.assertFalse((self.dir / "digests").exists())

    def test_a_stage_of_its_own_is_built_first(self) -> None:
        self.build("tool", push=True)
        program, tool = self.calls
        dest = program[program.index("--output") + 1].removeprefix("type=local,dest=")
        self.assertEqual(program[-1], str(self.dir))
        self.assertEqual(tool[tool.index("--build-context") + 1], f"program={dest}")
        self.assertEqual(tool[-1], str(self.dir / "pack"))

    def digests(self) -> Path:
        for name in ("shop-api", "shop-job", "shop-tool"):
            self.write(f"digests/{name}.amd64", AMD)
            self.write(f"digests/{name}.arm64", ARM)
        return self.dir / "digests"

    def tag(self, digests: Path, latest: bool = True) -> str:
        return images.tag(
            MANIFEST, "shop", version="0.3.1", commit=COMMIT, digests=digests, latest=latest
        )

    def test_both_architectures_under_every_tag(self) -> None:
        summary = self.tag(self.digests())
        create = self.calls[0]
        self.assertEqual(
            [create[i + 1].rpartition(":")[2] for i, a in enumerate(create) if a == "--tag"],
            ["0.3.1", "sha-0123456", "latest"],
        )
        self.assertEqual(
            create[-2:],
            [f"docker.io/example/shop-api@{AMD}", f"docker.io/example/shop-api@{ARM}"],
        )
        self.assertIn("example/shop-tool", summary)

    def test_latest_only_when_asked(self) -> None:
        self.tag(self.digests(), latest=False)
        self.assertFalse([a for call in self.calls for a in call if a.endswith(":latest")])

    def test_one_missing_image_moves_no_tag(self) -> None:
        digests = self.digests()
        (digests / "shop-tool.arm64").unlink()
        with self.assertRaisesRegex(images.Refused, "shop-tool was not pushed for arm64"):
            self.tag(digests)
        self.assertEqual(self.calls, [])

    def test_a_missing_platform_in_the_registry_is_an_error(self) -> None:
        self.platforms = ["amd64"]
        with self.assertRaisesRegex(images.Refused, "is not there for arm64"):
            self.tag(self.digests())


if __name__ == "__main__":
    unittest.main()
