"""Shared checkout, entry point and probe provenance for the Crystal benchmarks."""
import json
import os
import re
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path

from probe import HERE, SUITE_VERSION, fixture

SEED = 20261217
CORPORA = Path(os.environ.get("BENCHMARK_CORPORA", HERE / "corpora"))
DRIVERS = {"kemal": "kemal_example.cr", "crystal-db": "db_example.cr"}
# Keep the setup commands as the single source of repository names and pins.
PINS = {repo.split("/")[-1]: (repo, sha) for repo, sha in re.findall(
    r"^checkout (\S+) ([a-f0-9]{40})$", (HERE / "setup_corpora.sh").read_text(encoding="utf-8"), re.M)}
PROJECTS = tuple(PINS)


def manifest(root):
    """Read the name and targets from shard.yml's block mappings, in file order."""
    name, targets, parents = root.name, {}, []
    for line in (root / "shard.yml").read_text(encoding="utf-8").splitlines():
        match = re.fullmatch(r"""( *)(["']?[\w.-]+["']?):(?:\s+(.*))?""", line.rstrip())
        if not match:
            continue
        indent, key, value = match.groups()
        while parents and parents[-1][0] >= len(indent):
            parents.pop()
        key = key.strip("\"'")
        path = [k for _, k in parents] + [key]
        parents.append((len(indent), key))
        value = re.split(r"(?:^|\s+)#", value or "", maxsplit=1)[0].strip().strip("\"'")
        if path == ["name"] and value:
            name = value
        elif len(path) == 3 and path[0] == "targets" and key == "main":
            targets[path[1]] = value
        elif len(path) == 2 and path[0] == "targets" and value.startswith("{"):
            inline = re.search(r"""[{,]\s*["']?main["']?\s*:\s*([^,}]+)""", value)
            if inline:
                targets[key] = inline[1].strip().strip("\"'")
    return name, targets


def discover_main(root, main=None):
    if main is not None:
        candidates = [main]
    else:
        name, targets = manifest(root)
        candidates = [targets.get(name), *targets.values(), f"src/{name}.cr"]
    for path in candidates:
        if not path or Path(path).is_absolute():
            continue
        if (root / path).is_file() and (root / path).resolve().is_relative_to(root.resolve()):
            return Path(path).as_posix()
    raise ValueError(f"No entry point in {root}. Use --main with an existing repository-relative file.")


def git(root, *args):
    try:
        return subprocess.check_output(["git", "-C", root, *args], text=True, stderr=subprocess.DEVNULL).strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return ""


def workspace(source, dest):
    return shutil.copytree(source, dest, symlinks=True, ignore=shutil.ignore_patterns(".git"))


@dataclass(frozen=True)
class Project:
    name: str
    source: Path
    probes: Path
    main: str
    repo: str
    commit: str
    pinned: bool

    def compiler_workspace(self, dest):
        root = workspace(self.source, dest)
        if self.pinned and self.name in DRIVERS:
            shutil.copy(HERE / self.main, root)
        return root

    def server_workspace(self, dest):
        root = workspace(self.source, dest)
        if not self.pinned:
            # Give the server and CLI the compiler's entry point in this copy only.
            settings = root / ".marmennill.yml"
            settings.unlink(missing_ok=True)
            settings.write_text(f"main: {json.dumps(self.main)}\n")
        return root

    def envelope(self, seed, probes):
        version = subprocess.check_output(["crystal", "--version"], text=True).splitlines()[0]
        match = re.match(r"Crystal (\S+)(?: \[([^\]]+)\])?", version)
        return dict(suite_version=SUITE_VERSION, seed=seed, crystal_version=match[1],
                    crystal_commit=match[2] or "unknown", project=self.name, repo=self.repo,
                    repo_commit=self.commit, probe_count=len(probes), probes=probes)


def project_arguments(parser, sampling=False):
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--project", choices=PROJECTS)
    group.add_argument("--repo", type=Path, help="directory containing shard.yml")
    parser.add_argument("--main", metavar="REL_PATH", help="override the entry point of --repo")
    if sampling:
        parser.add_argument("--output", type=Path, help="fixture to write or check for --repo")
    else:
        parser.add_argument("--probes", type=Path, help="fixture for --repo")


def projects(parser, args, sampling=False):
    path = args.output if sampling else args.probes
    option = "--output" if sampling else "--probes"
    if args.repo:
        root = args.repo.resolve()
        if not path or path.suffix != ".json":
            parser.error(f"--repo requires {option} FILE.json")
        if not (root / "shard.yml").is_file():
            parser.error(f"Missing {root / 'shard.yml'}")
        try:
            main = discover_main(root, args.main)
        except ValueError as exc:
            parser.error(str(exc))
        name, _ = manifest(root)
        origin = git(root, "remote", "get-url", "origin").removesuffix(".git")
        match = re.search(r"github\.com[:/]([\w.-]+/[\w.-]+)$", origin)
        yield Project(name, root, path, main, match[1] if match else name,
                      git(root, "rev-parse", "--verify", "HEAD") or "uncommitted", False)
        return
    if path or args.main:
        parser.error(f"{option} and --main require --repo")
    for name in PROJECTS:
        if args.project and args.project != name:
            continue
        root = getattr(args, name.replace("-", "_") + "_dir", CORPORA / name).resolve()
        if not (root / "shard.yml").is_file():
            parser.error(f"Missing {name}. Run benchmarks/setup_corpora.sh.")
        repo, sha = PINS[name]
        if git(root, "rev-parse", "--verify", "HEAD") != sha:
            parser.error(f"Expected {repo} at {sha} in {root}")
        yield Project(name, root, fixture(name), DRIVERS.get(name, f"src/{name}.cr"), repo, sha, True)
