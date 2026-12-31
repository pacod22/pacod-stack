"""The products' images for Docker Hub: what .github/workflows/publish-*.yml build and publish.

publish/images.json lists every published image by project. The images of one job share layers
(the Rust ones of pacod-gw compile their crates once) and are built one after another on one
runner; jobs run side by side, each once per architecture on a runner of that architecture.

  images.py select <all|project> [--version V]
      The projects to publish, for the workflow's matrix.
  images.py plan <project> --source DIR [--version V]
      The version and the build jobs. Fails when a Dockerfile, a target or the version is missing,
      before anything is built.
  images.py build <project> <job> --source DIR --version V --commit SHA --arch amd64|arm64
                  [--push --digests DIR]
      Builds a job's images. With --push each goes to the registry by its digest alone, without a
      tag, and the digest into DIR; without, the result is thrown away.
  images.py tag <project> --version V --commit SHA --digests DIR [--latest]
      Joins the two architectures of every image under its tags: the version, sha-<commit> and,
      with --latest, latest. Only when every image of the project has both: a build that failed
      moves no tag.

select and plan print GitHub's output lines (name=value) and the last two act. DIR is a checkout
of the project. Works outside GitHub as well (README: Publishing the images).
Standard library only (Python 3.11 or newer).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import tomllib
import xml.etree.ElementTree as ElementTree
from pathlib import Path
from typing import Any

MANIFEST = Path(__file__).resolve().parent.parent / "publish" / "images.json"
RUNNERS = {"amd64": "ubuntu-24.04", "arm64": "ubuntu-24.04-arm"}
# What Docker takes as a tag.
TAG = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}")
# A whole commit id: SHA-1, or SHA-256 in a repository made with it (pacod-gate).
COMMIT = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")

Image = dict[str, Any]


class Refused(Exception):
    """A setting or a file that does not fit; its text is for the person who started the run."""


def load(path: Path = MANIFEST) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def project_of(manifest: dict[str, Any], name: str) -> dict[str, Any]:
    try:
        return manifest["projects"][name]
    except KeyError:
        raise Refused(f"no project {name}: {', '.join(manifest['projects'])}") from None


def images_of(project: dict[str, Any]) -> list[Image]:
    return [image for job in project["jobs"] for image in job["images"]]


def check_version(version: str) -> str:
    if not TAG.fullmatch(version):
        raise Refused(f"{version!r} cannot be a Docker tag: letters, digits, '.', '_' and '-' only")
    if version == "latest" or version.startswith("sha-"):
        raise Refused(f"{version!r} is a tag the pipeline sets itself")
    return version


def select(manifest: dict[str, Any], choice: str, version: str) -> list[str]:
    if version:
        check_version(version)
    if choice != "all":
        project_of(manifest, choice)
        return [choice]
    if version:
        raise Refused("a version is for one project: every project has its own")
    return list(manifest["projects"])


# ---- plan -----------------------------------------------------------------------------------------


def read_version(path: Path) -> str:
    """The version a project states: a Cargo workspace's or crate's, a Python project's, a POM's."""
    if not path.is_file():
        raise Refused(f"no {path.name} to read the version from ({path})")
    if path.name == "pom.xml":
        # The project's own <version>; the first in the file is its parent's.
        found = ElementTree.parse(path).getroot().findtext("{*}version")
    else:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
        found = (
            data.get("workspace", {}).get("package", {}).get("version")
            or data.get("package", {}).get("version")
            or data.get("project", {}).get("version")
        )
    if not isinstance(found, str) or not found.strip():
        raise Refused(f"{path} states no version")
    return check_version(found.strip())


def check_image(image: Image, source: Path) -> None:
    """The files an image is built from are there, and its target is a stage of its Dockerfile."""
    name = image["image"]
    for part in [image, *image.get("stages", {}).values()]:
        dockerfile = source / part["file"]
        if not dockerfile.is_file():
            raise Refused(f"{name}: no {part['file']} in this commit")
        if not (source / part.get("context", ".")).is_dir():
            raise Refused(f"{name}: no directory {part['context']} in this commit")
        target = part.get("target")
        stages = re.findall(r"(?im)^FROM\s.*\sAS\s+(\S+)\s*$", dockerfile.read_text(encoding="utf-8"))
        if target and target not in stages:
            raise Refused(f"{name}: {part['file']} has no stage {target}")


def plan(project: dict[str, Any], source: Path, version: str) -> tuple[str, list[dict[str, Any]]]:
    for image in images_of(project):
        check_image(image, source)
    chosen = check_version(version) if version else read_version(source / project["version"])
    jobs = [
        {"job": job["name"], "large": bool(job.get("large")), "arch": arch, "runner": runner}
        for job in project["jobs"]
        for arch, runner in RUNNERS.items()
    ]
    return chosen, jobs


# ---- build ----------------------------------------------------------------------------------------


def build_command(
    image: Image,
    *,
    source: Path,
    arch: str,
    output: str,
    labels: dict[str, str] | None = None,
    args: dict[str, str] | None = None,
    contexts: dict[str, Path] | None = None,
    metadata: Path | None = None,
) -> list[str]:
    command = ["docker", "buildx", "build", "--platform", f"linux/{arch}", "--progress", "plain"]
    command += ["--file", str(source / image["file"])]
    if image.get("target"):
        command += ["--target", image["target"]]
    for name, value in {**(args or {}), **image.get("args", {})}.items():
        command += ["--build-arg", f"{name}={value}"]
    for name, value in (labels or {}).items():
        command += ["--label", f"{name}={value}"]
    for name, path in (contexts or {}).items():
        command += ["--build-context", f"{name}={path}"]
    if metadata:
        command += ["--metadata-file", str(metadata)]
    return [*command, "--output", output, str(source / image.get("context", "."))]


def run(command: list[str]) -> None:
    print("+", " ".join(command), flush=True)
    subprocess.run(command, check=True)


def build(
    manifest: dict[str, Any],
    name: str,
    job_name: str,
    *,
    source: Path,
    version: str,
    commit: str,
    arch: str,
    push: bool,
    digests: Path | None,
) -> None:
    job = next((j for j in project_of(manifest, name)["jobs"] if j["name"] == job_name), None)
    if job is None:
        raise Refused(f"{name} has no job {job_name}")
    if push and digests is None:
        raise Refused("--push needs --digests")
    for image in job["images"]:
        print(f"::group::{image['image']} ({arch})", flush=True)
        repository = f"docker.io/{manifest['namespace']}/{image['image']}"
        output = "type=cacheonly"
        if push:
            output = f"type=image,name={repository},push-by-digest=true,name-canonical=true,push=true"
        with tempfile.TemporaryDirectory() as scratch:
            # A stage that comes from a Dockerfile of its own (pacod-gate's program), built first and
            # put in the place of the stage of that name.
            contexts = {}
            for stage, part in image.get("stages", {}).items():
                contexts[stage] = Path(scratch) / stage
                run(
                    build_command(
                        part, source=source, arch=arch, output=f"type=local,dest={contexts[stage]}"
                    )
                )
            metadata = Path(scratch) / "metadata.json"
            run(
                build_command(
                    image,
                    source=source,
                    arch=arch,
                    output=output,
                    # Many of the Dockerfiles take these two; the others leave them unread.
                    args={"VERSION": version, "VCS_REF": commit},
                    labels={
                        "org.opencontainers.image.title": image["image"],
                        "org.opencontainers.image.version": version,
                        "org.opencontainers.image.revision": commit,
                        "org.opencontainers.image.source": f"{manifest['source']}/{name}",
                    },
                    contexts=contexts,
                    metadata=metadata,
                )
            )
            if push and digests is not None:
                digest = json.loads(metadata.read_text(encoding="utf-8"))["containerimage.digest"]
                digests.mkdir(parents=True, exist_ok=True)
                (digests / f"{image['image']}.{arch}").write_text(digest, encoding="utf-8")
        print("::endgroup::", flush=True)


# ---- tag ------------------------------------------------------------------------------------------


def read_digests(project: dict[str, Any], digests: Path) -> dict[str, list[str]]:
    """Both architectures' digests of every image of the project, or a refusal that names the gap."""
    found: dict[str, list[str]] = {}
    for image in images_of(project):
        name = image["image"]
        found[name] = []
        for arch in RUNNERS:
            path = digests / f"{name}.{arch}"
            digest = path.read_text(encoding="utf-8").strip() if path.is_file() else ""
            if not DIGEST.fullmatch(digest):
                raise Refused(f"{name} was not pushed for {arch}: no tag of this project is moved")
            found[name].append(digest)
    return found


def tags(version: str, commit: str, latest: bool) -> list[str]:
    return [version, f"sha-{commit[:7]}", *(["latest"] if latest else [])]


def tag(
    manifest: dict[str, Any], name: str, *, version: str, commit: str, digests: Path, latest: bool
) -> str:
    """Sets the tags and returns the run's summary (Markdown)."""
    found = read_digests(project_of(manifest, name), digests)
    names = tags(check_version(version), commit, latest)
    lines = [
        f"### {name} {version} ({commit[:7]})",
        "",
        f"Tags: {', '.join(f'`{t}`' for t in names)}, for {' and '.join(RUNNERS)}.",
        "",
        "| Image | Digest |",
        "|---|---|",
    ]
    for image, sources in found.items():
        repository = f"{manifest['namespace']}/{image}"
        command = ["docker", "buildx", "imagetools", "create"]
        for t in names:
            command += ["--tag", f"docker.io/{repository}:{t}"]
        run([*command, *(f"docker.io/{repository}@{digest}" for digest in sources)])
        raw = subprocess.run(
            ["docker", "buildx", "imagetools", "inspect", "--raw", f"docker.io/{repository}:{names[1]}"],
            check=True,
            capture_output=True,
        ).stdout
        missing = set(RUNNERS) - architectures(raw)
        if missing:
            raise Refused(f"{repository}:{names[1]} is not there for {', '.join(sorted(missing))}")
        digest = hashlib.sha256(raw).hexdigest()
        link = f"[{repository}](https://hub.docker.com/r/{repository}/tags)"
        lines.append(f"| {link} | `sha256:{digest}` |")
    return "\n".join(lines) + "\n\n"


def architectures(index: bytes) -> set[str]:
    platforms = [m.get("platform", {}) for m in json.loads(index).get("manifests", [])]
    return {p["architecture"] for p in platforms if p.get("os") == "linux"}


# ---- command line ---------------------------------------------------------------------------------


def commit_id(value: str) -> str:
    if not COMMIT.fullmatch(value):
        raise argparse.ArgumentTypeError("a full commit id (40 or 64 hexadecimal digits)")
    return value


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="images.py", description="The images for Docker Hub.")
    commands = parser.add_subparsers(dest="command", required=True)

    p = commands.add_parser("select")
    p.add_argument("choice")
    p.add_argument("--version", default="")

    p = commands.add_parser("plan")
    p.add_argument("project")
    p.add_argument("--source", type=Path, required=True)
    p.add_argument("--version", default="")

    p = commands.add_parser("build")
    p.add_argument("project")
    p.add_argument("job")
    p.add_argument("--source", type=Path, required=True)
    p.add_argument("--version", required=True, type=check_version)
    p.add_argument("--commit", required=True, type=commit_id)
    p.add_argument("--arch", required=True, choices=RUNNERS)
    p.add_argument("--push", action="store_true")
    p.add_argument("--digests", type=Path)

    p = commands.add_parser("tag")
    p.add_argument("project")
    p.add_argument("--version", required=True, type=check_version)
    p.add_argument("--commit", required=True, type=commit_id)
    p.add_argument("--digests", type=Path, required=True)
    p.add_argument("--latest", action="store_true")

    try:
        a = parser.parse_args(argv)
        manifest = load()
        if a.command == "select":
            print(f"projects={json.dumps(select(manifest, a.choice, a.version))}")
        elif a.command == "plan":
            version, jobs = plan(project_of(manifest, a.project), a.source, a.version)
            print(f"namespace={manifest['namespace']}")
            print(f"version={version}")
            print(f"jobs={json.dumps(jobs)}")
        elif a.command == "build":
            build(
                manifest,
                a.project,
                a.job,
                source=a.source,
                version=a.version,
                commit=a.commit,
                arch=a.arch,
                push=a.push,
                digests=a.digests,
            )
        else:
            summary = tag(
                manifest,
                a.project,
                version=a.version,
                commit=a.commit,
                digests=a.digests,
                latest=a.latest,
            )
            print(summary)
            if os.environ.get("GITHUB_STEP_SUMMARY"):
                with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as file:
                    file.write(summary)
    except Refused as refused:
        # On GitHub an annotation, on the run's own page.
        prefix = "::error::" if os.environ.get("GITHUB_ACTIONS") else "images.py: "
        print(f"{prefix}{refused}", file=sys.stderr)
        return 1
    except subprocess.CalledProcessError as failed:
        print(f"images.py: {' '.join(failed.cmd[:4])} failed ({failed.returncode})", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
