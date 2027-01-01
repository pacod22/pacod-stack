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
PROJECT = WORKFLOW.with_name("publish-project.yml")
spec = importlib.util.spec_from_file_location("images", HERE / "images.py")
assert spec and spec.loader
images = importlib.util.module_from_spec(spec)
sys.modules["images"] = images
spec.loader.exec_module(images)

COMMIT = "0123456789abcdef0123456789abcdef01234567"
AMD, ARM = "sha256:" + "a" * 64, "sha256:" + "b" * 64
SIGN_IN = Path("/sign-in")
IDENTITY = "https://git.example.org/stack/.github/workflows/publish-project.yml@refs/heads/main"
SCANNER = "scanner:1@sha256:" + "c" * 64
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

    def test_only_the_job_that_signs_may_sign(self) -> None:
        # Whoever has id-token can sign as this workflow: not a job that runs a project's code, and
        # the caller only because a called workflow gets no more than it has.
        for path, jobs in ((WORKFLOW, ["project"]), (PROJECT, ["tag"])):
            text = path.read_text(encoding="utf-8")
            of_job = re.split(r"(?m)^  (\w+):\n", text[text.index("\njobs:\n") :])
            named = dict(zip(of_job[1::2], of_job[2::2], strict=True))
            self.assertEqual([j for j, body in named.items() if "id-token: write" in body], jobs)
            self.assertEqual(text.count("id-token: write"), 1)
        self.assertNotIn("source", re.findall(r"path: (\w+)", named["tag"]))

    def test_the_workflow_signs_in_for_pushing_alone(self) -> None:
        text = PROJECT.read_text(encoding="utf-8")
        self.assertRegex(text, r"\n  PUSH_ONLY: /home/runner/\.docker-push\n")
        logins = [line for line in text.splitlines() if "docker login" in line]
        self.assertEqual(len(logins), 2)
        for line in logins:
            self.assertIn('DOCKER_CONFIG="$PUSH_ONLY" docker login', line)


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

    def test_the_workflow_says_when_it_publishes(self) -> None:
        # Without --push the plan does not ask whether the version is released.
        step = PROJECT.read_text(encoding="utf-8").split("- id: plan\n")[1].split("\n  build:")[0]
        self.assertIn("PUSH: ${{ inputs.push && '--push' || '' }}", step)
        self.assertIn('${PUSH:+"$PUSH"}', step)


class ReleasedTest(Case):
    """A released version keeps its images. Git's answers are made up: the tools image has no git."""

    def setUp(self) -> None:
        super().setUp()
        self.shop = {"version": "Cargo.toml", "jobs": []}
        self.write("Cargo.toml", '[workspace.package]\nversion = "0.3.1"\n')
        self.tags: dict[str, str] = {}
        patch = mock.patch.object(images.subprocess, "run", side_effect=self.git)
        patch.start()
        self.addCleanup(patch.stop)

    def git(self, command: list[str], **_: object) -> subprocess.CompletedProcess[str]:
        self.assertEqual(command[:3], ["git", "-C", str(self.dir)])
        if command[3:] == ["rev-parse", "HEAD"]:
            answer = f"{COMMIT}\n"
        else:
            # The repository is asked, not the checkout: it may be older than the tag.
            self.assertEqual(command[3:5], ["ls-remote", "origin"])
            answer = "".join(f"{self.tags[n]}\t{n}\n" for n in sorted(self.tags) if n in command[5:])
        return subprocess.CompletedProcess(command, 0, stdout=answer)

    def plan(self, version: str = "", push: bool = True) -> str:
        return images.plan(self.shop, self.dir, version, push)[0]

    def release(self, version: str, commit: str, annotated: bool) -> None:
        name = f"refs/tags/v{version}"
        self.tags = {name: "d" * 40, f"{name}^{{}}": commit} if annotated else {name: commit}

    def test_a_version_without_a_tag_is_free(self) -> None:
        self.release("0.3.10", "e" * 40, annotated=True)
        self.assertEqual(self.plan(), "0.3.1")

    def test_its_own_commit_may_be_published_again(self) -> None:
        for annotated in (False, True):
            with self.subTest(annotated=annotated):
                self.release("0.3.1", COMMIT, annotated)
                self.assertEqual(self.plan(), "0.3.1")

    def test_another_commit_is_refused(self) -> None:
        for annotated in (False, True):
            with self.subTest(annotated=annotated):
                self.release("0.3.1", "e" * 40, annotated)
                for version in ("", "0.3.1"):
                    with self.assertRaisesRegex(images.Refused, r"0\.3\.1 is released \(v0\.3\.1, commit eeeeeee"):
                        self.plan(version)
                self.assertEqual(self.plan("0.3.2-test"), "0.3.2-test")
                self.assertEqual(self.plan(push=False), "0.3.1")


class DockerTest(Case):
    """build and tag, with Docker replaced by a recorder."""

    def setUp(self) -> None:
        super().setUp()
        self.calls: list[list[str]] = []
        self.signed_in: list[list[str]] = []  # the calls under the sign-in that may push
        self.platforms = ["amd64", "arm64"]
        self.sboms = {"linux/amd64": 3, "linux/arm64": 2}
        self.unsigned = ""  # an image whose signature does not check out
        self.unlisted = 0  # how often the registry does not list a signature yet
        self.waits: list[int] = []
        self.pulls: list[int | None] = []  # the answers about the pull limit; then there is none
        for patch in (
            mock.patch.object(images.subprocess, "run", self.docker),
            mock.patch.object(images.time, "sleep", self.waits.append),
            mock.patch.object(
                images, "pulls_left", lambda _: (self.pulls.pop(0) if self.pulls else None, "so many")
            ),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            patch.__enter__()
            self.addCleanup(patch.__exit__, None, None, None)

    def docker(
        self, command: list[str], env: dict[str, str] | None = None, **_: object
    ) -> subprocess.CompletedProcess[bytes]:
        self.calls.append(command)
        if env is not None:
            self.assertEqual(env["DOCKER_CONFIG"], str(SIGN_IN))
            self.signed_in.append(command)
        if "--metadata-file" in command:
            path = Path(command[command.index("--metadata-file") + 1])
            path.write_text(json.dumps({"containerimage.digest": AMD}), encoding="utf-8")
        if command[:2] == ["cosign", "verify"] and self.unsigned and self.unsigned in command[-1]:
            raise subprocess.CalledProcessError(1, command)
        if command[:2] == ["cosign", "verify"] and self.unlisted:
            self.unlisted -= 1
            raise subprocess.CalledProcessError(images.NO_SIGNATURE, command)
        answer: object = {
            "manifests": [{"platform": {"os": "linux", "architecture": p}} for p in self.platforms]
        }
        if "{{json .SBOM}}" in command:
            package = {"externalRefs": [{"referenceType": "purl", "referenceLocator": "pkg:x/y"}]}
            # The document itself is a package too, without a purl.
            answer = {p: {"SPDX": {"packages": [{}, *[package] * n]}} for p, n in self.sboms.items()}
        return subprocess.CompletedProcess(command, 0, json.dumps(answer).encode())

    def build(self, job: str, push: bool) -> None:
        images.build(
            MANIFEST,
            "shop",
            job,
            source=self.dir,
            version="0.3.1",
            commit=COMMIT,
            arch="amd64",
            scanner=SCANNER,
            push=push,
            digests=self.dir / "digests",
            sign_in=SIGN_IN,
        )

    def test_a_push_goes_by_digest_and_records_it(self) -> None:
        self.build("rust", push=True)
        api, job = self.signed_in
        output = api[api.index("--output") + 1]
        self.assertIn("name=docker.io/example/shop-api,push-by-digest=true", output)
        self.assertEqual(api[api.index("--target") + 1], "api")
        self.assertIn(f"org.opencontainers.image.revision={COMMIT}", api)
        self.assertIn("org.opencontainers.image.source=https://git.example.org/shop", api)
        self.assertIn("VERSION=0.3.1", api)
        self.assertIn("MODULE=job", job)
        self.assertEqual((self.dir / "digests/shop-api.amd64").read_text(), AMD)
        self.assertEqual((self.dir / "digests/shop-job.amd64").read_text(), AMD)

    def test_it_is_built_without_our_sign_in_and_then_pushed_with_it(self) -> None:
        self.build("rust", push=True)
        built, pushed = self.calls[::2], self.calls[1::2]
        self.assertEqual(self.signed_in, pushed)
        for first, second in zip(built, pushed, strict=True):
            at = first.index("--output") + 1
            self.assertEqual(first[at], "type=cacheonly")
            # But for that, and for the file of a folder of its own, the same: all of it is in the cache.
            self.assertEqual([*first[:at], *first[at + 1 :]], [*second[:at], *second[at + 1 :]])

    def test_a_push_needs_a_sign_in(self) -> None:
        with self.assertRaisesRegex(images.Refused, "--sign-in"):
            images.build(
                MANIFEST,
                "shop",
                "rust",
                source=self.dir,
                version="0.3.1",
                commit=COMMIT,
                arch="amd64",
                scanner=SCANNER,
                push=True,
                digests=self.dir / "digests",
            )
        self.assertEqual(self.calls, [])

    def test_without_push_nothing_leaves_the_machine(self) -> None:
        self.build("rust", push=False)
        self.assertEqual([c[c.index("--output") + 1] for c in self.calls], ["type=cacheonly"] * 2)
        self.assertFalse((self.dir / "digests").exists())

    def test_a_stage_of_its_own_is_built_first(self) -> None:
        self.build("tool", push=True)
        program, tool, _ = self.calls
        dest = program[program.index("--output") + 1].removeprefix("type=local,dest=")
        self.assertEqual(program[-1], str(self.dir))
        self.assertEqual(tool[tool.index("--build-context") + 1], f"program={dest}")
        self.assertEqual(tool[-1], str(self.dir / "pack"))

    def test_the_image_gets_an_sbom_and_its_parts_none(self) -> None:
        # Not a stage's own build: its SBOM would be a file among the stage's files.
        for push in (True, False):
            self.calls.clear()
            self.build("tool", push=push)
            program, *tools = self.calls
            self.assertNotIn("--attest", program)
            self.assertEqual(len(tools), 2 if push else 1)
            for tool in tools:
                self.assertEqual(tool[tool.index("--attest") + 1], f"type=sbom,generator={SCANNER}")

    def digests(self) -> Path:
        for name in ("shop-api", "shop-job", "shop-tool"):
            self.write(f"digests/{name}.amd64", AMD)
            self.write(f"digests/{name}.arm64", ARM)
        return self.dir / "digests"

    def tag(self, digests: Path, latest: bool = True) -> str:
        return images.tag(
            MANIFEST,
            "shop",
            version="0.3.1",
            commit=COMMIT,
            digests=digests,
            identity=IDENTITY,
            sign_in=SIGN_IN,
            latest=latest,
        )

    def moved(self) -> list[str]:
        """The tags set so far, in order."""
        return [
            call[i + 1].rpartition("/")[2] for call in self.calls for i, a in enumerate(call) if a == "--tag"
        ]

    def test_both_architectures_are_one_image(self) -> None:
        summary = self.tag(self.digests())
        self.assertEqual(
            self.calls[0][-2:],
            [f"docker.io/example/shop-api@{AMD}", f"docker.io/example/shop-api@{ARM}"],
        )
        self.assertIn("example/shop-tool", summary)
        self.assertIn("3 (amd64), 2 (arm64)", summary)

    def test_the_version_and_latest_move_when_all_images_are_signed(self) -> None:
        self.tag(self.digests())
        names = ("shop-api", "shop-job", "shop-tool")
        self.assertEqual(
            self.moved(),
            [f"{n}:sha-0123456" for n in names] + [f"{n}:{t}" for n in names for t in ("0.3.1", "latest")],
        )
        signing = [i for i, call in enumerate(self.calls) if call[0] == "cosign"]
        moving = [i for i, call in enumerate(self.calls) if any(a.endswith(":0.3.1") for a in call)]
        self.assertLess(max(signing), min(moving))

    def test_what_is_signed_is_what_the_tags_name(self) -> None:
        self.tag(self.digests())
        signed = [call for call in self.calls if call[:2] == ["cosign", "sign"]]
        checked = [call for call in self.calls if call[:2] == ["cosign", "verify"]]
        latest = [call for call in self.calls if any(a.endswith(":latest") for a in call) and "create" in call]
        self.assertEqual([c[-1] for c in signed], [c[-1] for c in checked])
        self.assertEqual([c[-1] for c in signed], [c[-1] for c in latest])
        for call in signed:
            self.assertRegex(call[-1], r"^docker\.io/example/shop-\w+@sha256:[0-9a-f]{64}$")
        for call in checked:
            self.assertEqual(call[call.index("--certificate-identity") + 1], IDENTITY)
            self.assertEqual(call[call.index("--certificate-oidc-issuer") + 1], images.ISSUER)

    def test_only_what_pushes_goes_by_our_sign_in(self) -> None:
        # The checks read a lot, and would use up its pull limit.
        self.tag(self.digests())
        pushes = [c for c in self.calls if c[:2] == ["cosign", "sign"] or c[2:4] == ["imagetools", "create"]]
        self.assertEqual(self.signed_in, pushes)
        self.assertEqual(len(pushes), 3 * 3)
        self.assertGreater(len(self.calls), len(pushes))

    def test_a_signature_that_fails_moves_neither(self) -> None:
        self.unsigned = "shop-tool"  # the last: the others are signed by then
        with self.assertRaises(subprocess.CalledProcessError):
            self.tag(self.digests())
        self.assertEqual({t.rpartition(":")[2] for t in self.moved()}, {"sha-0123456"})
        self.assertEqual(self.waits, [])

    def test_a_signature_may_be_listed_a_moment_later(self) -> None:
        self.unlisted = 2
        self.tag(self.digests())
        self.assertEqual(self.waits, list(images.SIGNATURE_WAITS[:2]))
        self.assertEqual(len([c for c in self.calls if c[:2] == ["cosign", "sign"]]), 3)
        self.assertEqual(self.moved()[-1], "shop-tool:latest")

    def test_a_signature_that_is_never_listed_moves_neither(self) -> None:
        self.unlisted = 1000
        with self.assertRaises(subprocess.CalledProcessError):
            self.tag(self.digests())
        self.assertEqual(self.waits, list(images.SIGNATURE_WAITS))
        self.assertEqual(self.moved(), ["shop-api:sha-0123456"])

    def test_a_used_up_pull_limit_stops_it_before_anything_is_half_done(self) -> None:
        for pulls, done in (([29], set()), ([200, 14], {"sha-0123456"})):
            self.calls.clear()
            self.pulls = list(pulls)
            with self.subTest(pulls), self.assertRaisesRegex(images.Refused, "pull limit: so many, and"):
                self.tag(self.digests())
            self.assertEqual({t.rpartition(":")[2] for t in self.moved()}, done)
        self.pulls = [30, 15]
        self.tag(self.digests())
        self.assertEqual(self.moved()[-1], "shop-tool:latest")

    def test_an_image_without_an_sbom_is_not_signed(self) -> None:
        for sboms in ({"linux/amd64": 3}, {"linux/amd64": 3, "linux/arm64": 0}, {}):
            self.calls.clear()
            self.sboms = sboms
            with self.subTest(sboms), self.assertRaisesRegex(images.Refused, "no SBOM.*arm64"):
                self.tag(self.digests())
            self.assertEqual(self.moved(), ["shop-api:sha-0123456"])
            self.assertFalse([call for call in self.calls if call[0] == "cosign"])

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
