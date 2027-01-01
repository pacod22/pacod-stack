"""The products' images for Docker Hub: what .github/workflows/publish-*.yml build and publish.

publish/images.json lists every published image by project. The images of one job share layers
(the Rust ones of pacod-gw compile their crates once) and are built one after another on one
runner; jobs run side by side, each once per architecture on a runner of that architecture.

  images.py select <all|project> [--version V]
      The projects to publish, for the workflow's matrix.
  images.py plan <project> --source DIR [--version V] [--push]
      The version and the build jobs. Fails when a Dockerfile, a target or the version is missing,
      before anything is built. With --push also when the version is released (the project has its tag
      v<version>) and DIR is not at that tag's commit: a released version keeps its images.
  images.py build <project> <job> --source DIR --version V --commit SHA --arch amd64|arm64
                  --scanner IMAGE [--push --digests DIR]
      Builds a job's images, each with an SBOM that IMAGE (a BuildKit scanner) makes of it. With
      --push each goes to the registry by its digest alone, without a tag, and the digest into DIR;
      without, the result is thrown away.
  images.py tag <project> --version V --commit SHA --digests DIR --identity URL [--latest]
      Joins the two architectures of every image under sha-<commit>, looks for both SBOMs, and signs
      the result with cosign as the workflow that runs (URL, which the signature is then checked
      against). Only when every image of the project got this far do its version and, with --latest,
      latest move: they never name an image that is not signed, and a run that fails leaves them.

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
import time
import tomllib
import urllib.error
import urllib.request
import xml.etree.ElementTree as ElementTree
from pathlib import Path
from typing import Any

REGISTRY = "docker.io"
MANIFEST = Path(__file__).resolve().parent.parent / "publish" / "images.json"
# Who vouches for the identity of a workflow on GitHub.
ISSUER = "https://token.actions.githubusercontent.com"
# The exit code of "cosign verify" for an image without any signature, and the seconds between attempts.
NO_SIGNATURE = 10
SIGNATURE_WAITS = (2, 4, 8, 16, 30, 30)
# What an image takes of our sign-in's pull limit: to sign and tag it, and of that to move its tags.
# Measured on 2027-01-01: 15 for the two of pacod-benchmark. More here, as a limit must not end a run halfway.
PULLS, PULLS_TO_MOVE = 10, 5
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


def released_at(source: Path, version: str) -> str:
    """The commit a version was released at: of the tag v<version> in the repository DIR comes from."""
    tag = f"refs/tags/v{version}"
    # An annotated tag is an object of its own; the line with ^{} names its commit, and comes second.
    command = ["git", "-C", str(source), "ls-remote", "origin", tag, f"{tag}^{{}}"]
    lines = subprocess.run(command, check=True, capture_output=True, text=True).stdout.splitlines()
    return lines[-1].split()[0] if lines else ""


def check_not_released(source: Path, version: str) -> None:
    released = released_at(source, version)
    command = ["git", "-C", str(source), "rev-parse", "HEAD"]
    head = subprocess.run(command, check=True, capture_output=True, text=True).stdout.strip()
    if released and released != head:
        raise Refused(
            f"{version} is released (v{version}, commit {released[:7]}) and this is {head[:7]}: "
            "raise the version in the project's files, or give this run a version of its own"
        )


def plan(
    project: dict[str, Any], source: Path, version: str, push: bool = False
) -> tuple[str, list[dict[str, Any]]]:
    for image in images_of(project):
        check_image(image, source)
    chosen = check_version(version) if version else read_version(source / project["version"])
    if push:
        check_not_released(source, chosen)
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
    scanner: str = "",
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
    if scanner:
        command += ["--attest", f"type=sbom,generator={scanner}"]
    return [*command, "--output", output, str(source / image.get("context", "."))]


def run(command: list[str], sign_in: Path | None = None) -> None:
    """Runs a command; with a folder, under the sign-in to Docker Hub that is there."""
    print("+", " ".join(command), flush=True)
    env = None
    if sign_in:
        # Buildx keeps its builders in Docker's folder: they stay where they are.
        docker = os.environ.get("DOCKER_CONFIG") or str(Path.home() / ".docker")
        env = {"BUILDX_CONFIG": f"{docker}/buildx", **os.environ, "DOCKER_CONFIG": str(sign_in)}
    subprocess.run(command, check=True, env=env)


def build(
    manifest: dict[str, Any],
    name: str,
    job_name: str,
    *,
    source: Path,
    version: str,
    commit: str,
    arch: str,
    scanner: str,
    push: bool,
    digests: Path | None,
    sign_in: Path | None = None,
) -> None:
    job = next((j for j in project_of(manifest, name)["jobs"] if j["name"] == job_name), None)
    if job is None:
        raise Refused(f"{name} has no job {job_name}")
    if push and (digests is None or sign_in is None):
        raise Refused("--push needs --digests and --sign-in")
    for image in job["images"]:
        print(f"::group::{image['image']} ({arch})", flush=True)
        repository = f"{REGISTRY}/{manifest['namespace']}/{image['image']}"
        # Built without our sign-in, whose pulls are limited; then pushed under it, out of the builder's
        # cache. One build cannot do both: for an image that shares layers with the one before, it asks
        # for two repositories at once, and for that Buildx passes over a sign-in for pushing alone.
        outputs: list[tuple[str, Path | None]] = [("type=cacheonly", None)]
        if push:
            to = f"type=image,name={repository},push-by-digest=true,name-canonical=true,push=true"
            outputs.append((to, sign_in))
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
            for output, who in outputs:
                command = build_command(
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
                    scanner=scanner,
                )
                run(command, who)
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


def tag(
    manifest: dict[str, Any],
    name: str,
    *,
    version: str,
    commit: str,
    digests: Path,
    identity: str,
    sign_in: Path,
    latest: bool,
) -> str:
    """Signs the images, sets their tags and returns the run's summary (Markdown)."""
    found = read_digests(project_of(manifest, name), digests)
    at_commit = f"sha-{commit[:7]}"
    moving = [check_version(version), *(["latest"] if latest else [])]
    lines = [
        f"### {name} {version} ({commit[:7]})",
        "",
        f"Tags: {', '.join(f'`{t}`' for t in [*moving, at_commit])}, for {' and '.join(RUNNERS)}.",
        f"Signed by `{identity}`.",
        "",
        "| Image | Digest | Packages in the SBOM |",
        "|---|---|---|",
    ]
    enough_pulls(sign_in, PULLS * len(found), "nothing is signed yet")
    signed: dict[str, str] = {}
    for image, sources in found.items():
        repository = f"{manifest['namespace']}/{image}"
        at = f"{REGISTRY}/{repository}"
        join(at, [at_commit], sources, sign_in)
        index = inspect(f"{at}:{at_commit}", "--raw")
        missing = set(RUNNERS) - architectures(index)
        if missing:
            raise Refused(f"{repository}:{at_commit} is not there for {', '.join(sorted(missing))}")
        digest = f"sha256:{hashlib.sha256(index).hexdigest()}"
        count = packages(inspect(f"{at}@{digest}", "--format", "{{json .SBOM}}"))
        if empty := [arch for arch in RUNNERS if not count.get(arch)]:
            raise Refused(f"{repository}:{at_commit} has no SBOM, or an empty one, for {', '.join(empty)}")
        sign(f"{at}@{digest}", identity, sign_in)
        signed[at] = digest
        link = f"[{repository}](https://hub.docker.com/r/{repository}/tags)"
        lines.append(f"| {link} | `{digest}` | {', '.join(f'{count[a]} ({a})' for a in RUNNERS)} |")
    enough_pulls(sign_in, PULLS_TO_MOVE * len(signed), f"no {' or '.join(moving)} has moved yet")
    for at, digest in signed.items():
        join(at, moving, [digest], sign_in)
        for t in moving:
            if hashlib.sha256(inspect(f"{at}:{t}", "--raw")).hexdigest() != digest.removeprefix("sha256:"):
                raise Refused(f"{at}:{t} is not the image that was signed ({digest})")
    return "\n".join(lines) + "\n\n"


def join(at: str, names: list[str], digests: list[str], sign_in: Path) -> None:
    """Puts images of a repository under tags; a single one, an index, as it is.

    All under the sign-in that may push: "create" also reads, and keeps the sign-in it began with."""
    command = ["docker", "buildx", "imagetools", "create"]
    for name in names:
        command += ["--tag", f"{at}:{name}"]
    run([*command, *(f"{at}@{digest}" for digest in digests)], sign_in)


def inspect(reference: str, *options: str) -> bytes:
    command = ["docker", "buildx", "imagetools", "inspect", *options, reference]
    return subprocess.run(command, check=True, capture_output=True).stdout


def architectures(index: bytes) -> set[str]:
    platforms = [m.get("platform", {}) for m in json.loads(index).get("manifests", [])]
    return {p["architecture"] for p in platforms if p.get("os") == "linux"}


def packages(sboms: bytes) -> dict[str, int]:
    """How many packages the SBOM of each architecture names, of the SBOMs as buildx prints them."""
    return {
        platform.removeprefix("linux/"): sum(
            any(ref.get("referenceType") == "purl" for ref in package.get("externalRefs", []))
            for package in (sbom.get("SPDX") or {}).get("packages", [])
        )
        for platform, sbom in (json.loads(sboms) or {}).items()
    }


def sign(reference: str, identity: str, sign_in: Path) -> None:
    """Signs an index, and with it all it names by digest: both images and their SBOMs.

    Without a key: cosign takes the workflow's identity from GitHub, and the certificate names it."""
    run(["cosign", "sign", "--yes", reference], sign_in)
    check = ["--certificate-identity", identity, "--certificate-oidc-issuer", ISSUER]
    verify = ["cosign", "verify", *check, "--output", "text", reference]
    # Docker Hub lists a new signature a moment after it has taken it. Only for that is there a wait:
    # a signature that is there and not the right one is an error at once.
    for wait in SIGNATURE_WAITS:
        try:
            return run(verify)
        except subprocess.CalledProcessError as failed:
            if failed.returncode != NO_SIGNATURE:
                raise
        print(f"The registry does not list the signature yet: again in {wait} s", flush=True)
        time.sleep(wait)
    run(verify)


def enough_pulls(sign_in: Path, needed: int, state: str) -> None:
    left, said = pulls_left(sign_in)
    if left is not None and left < needed:
        raise Refused(
            f"Docker Hub's pull limit: {said}, and {needed} are needed; {state}. "
            "Run the failed job again in an hour"
        )


def pulls_left(sign_in: Path) -> tuple[int | None, str]:
    """What Docker Hub says about the pull limit of a sign-in. Asking costs no pull."""
    image = "ratelimitpreview/test"  # Docker's own image for this question
    who = "not signed in"
    token = urllib.request.Request(
        f"https://auth.docker.io/token?service=registry.docker.io&scope=repository:{image}:pull"
    )
    try:
        auths = json.loads((sign_in / "config.json").read_text(encoding="utf-8")).get("auths", {})
        if basic := auths.get("https://index.docker.io/v1/", {}).get("auth"):
            token.add_header("Authorization", f"Basic {basic}")
            who = "signed in"
    except (OSError, ValueError):
        pass
    try:
        with urllib.request.urlopen(token, timeout=30) as answer:
            bearer = json.load(answer)["token"]
        head = urllib.request.Request(
            f"https://registry-1.docker.io/v2/{image}/manifests/latest",
            method="HEAD",
            headers={"Authorization": f"Bearer {bearer}"},
        )
        with urllib.request.urlopen(head, timeout=30) as answer:
            headers = answer.headers
    except urllib.error.HTTPError as refused:
        headers = refused.headers
    except (OSError, ValueError, KeyError) as error:
        return None, f"{who}: unknown ({error})"
    limit, left = headers.get("RateLimit-Limit"), headers.get("RateLimit-Remaining")
    if not limit or not left:
        return None, f"{who}: no limit"
    return int(left.partition(";")[0]), f"{who}: {left} left of {limit} (w: seconds)"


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
    p.add_argument("--push", action="store_true")

    p = commands.add_parser("build")
    p.add_argument("project")
    p.add_argument("job")
    p.add_argument("--source", type=Path, required=True)
    p.add_argument("--version", required=True, type=check_version)
    p.add_argument("--commit", required=True, type=commit_id)
    p.add_argument("--arch", required=True, choices=RUNNERS)
    p.add_argument("--scanner", required=True)
    p.add_argument("--push", action="store_true")
    p.add_argument("--digests", type=Path)
    p.add_argument("--sign-in", type=Path, help="the folder of the sign-in that may push")

    p = commands.add_parser("tag")
    p.add_argument("project")
    p.add_argument("--version", required=True, type=check_version)
    p.add_argument("--commit", required=True, type=commit_id)
    p.add_argument("--digests", type=Path, required=True)
    p.add_argument("--identity", required=True)
    p.add_argument("--sign-in", type=Path, required=True, help="the folder of the sign-in that may push")
    p.add_argument("--latest", action="store_true")

    p = commands.add_parser("limit")
    p.add_argument("sign_in", type=Path, nargs="+")

    try:
        a = parser.parse_args(argv)
        manifest = load()
        if a.command == "select":
            print(f"projects={json.dumps(select(manifest, a.choice, a.version))}")
        elif a.command == "plan":
            version, jobs = plan(project_of(manifest, a.project), a.source, a.version, a.push)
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
                scanner=a.scanner,
                push=a.push,
                digests=a.digests,
                sign_in=a.sign_in,
            )
        elif a.command == "limit":
            for folder in a.sign_in:
                print(f"{folder}: {pulls_left(folder)[1]}")
        else:
            summary = tag(
                manifest,
                a.project,
                version=a.version,
                commit=a.commit,
                digests=a.digests,
                identity=a.identity,
                sign_in=a.sign_in,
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
