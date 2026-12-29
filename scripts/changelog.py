#!/usr/bin/env python3
import argparse
import pathlib
import re
import subprocess
import sys

SECTIONS = ("Added", "Changed", "Removed", "Fixed")
REPO_URL = "https://github.com/marmenlind/marmennill"
PR_SUFFIX_RE = re.compile(r"\(#(\d+)\)\s*$")
CHANGELOG_HEADER_RE = re.compile(r"^###\s+Changelog\s*$", re.IGNORECASE)
SECTION_HEADER_RE = re.compile(r"^#{1,6}\s+")
ENTRY_PREFIX_RE = re.compile(r"^(?:[-*]\s+)?(Added|Changed|Removed|Fixed)\s*:\s*(.+)$", re.IGNORECASE)
VERSION_HEADER_RE = re.compile(r"^##\s+\[([^\]]+)\]")


def extract_version_section(changelog_path: pathlib.Path, version_or_tag: str) -> str:
    version = version_or_tag.lstrip("v")
    lines = changelog_path.read_text(encoding="utf-8").splitlines()
    collecting = False
    collected: list[str] = []
    for line in lines:
        match = VERSION_HEADER_RE.match(line)
        if match:
            if collecting:
                break
            if match.group(1) == version:
                collecting = True
            continue
        if collecting:
            if line.startswith("[") and "]: http" in line:
                break
            collected.append(line)
    return "\n".join(collected).strip()


def parse_commit_changelog(body: str) -> list[tuple[str, str]] | None:
    lines = body.splitlines()
    in_section = False
    section_lines: list[str] = []
    for line in lines:
        if CHANGELOG_HEADER_RE.match(line.strip()):
            in_section = True
            continue
        if in_section:
            if SECTION_HEADER_RE.match(line):
                break
            section_lines.append(line)
    if not in_section:
        return None
    stripped = re.sub(r"<!--.*?-->", "", "\n".join(section_lines), flags=re.DOTALL)
    cleaned = [line.strip() for line in stripped.splitlines() if line.strip()]
    if not cleaned:
        return None
    if len(cleaned) == 1 and cleaned[0].lower().rstrip(".") in ("none", "n/a"):
        return []
    entries: list[tuple[str, str]] = []
    for line in cleaned:
        match = ENTRY_PREFIX_RE.match(line)
        if match:
            entries.append((match.group(1).capitalize(), match.group(2).strip()))
    return entries


def latest_tag() -> str:
    return subprocess.check_output(
        ["git", "describe", "--tags", "--abbrev=0"],
        text=True,
        encoding="utf-8",
    ).strip()


def draft_changelog(base_ref: str | None, repo_url: str) -> str:
    rev_range = f"{base_ref or latest_tag()}..HEAD"
    raw = subprocess.check_output(
        ["git", "log", "--reverse", "--format=%H%x1f%s%x1f%b%x1e", rev_range],
        text=True,
        encoding="utf-8",
    )
    grouped: dict[str, list[str]] = {section: [] for section in SECTIONS}
    missing: list[str] = []
    for record in raw.split("\x1e"):
        record = record.strip()
        if not record:
            continue
        parts = record.split("\x1f", 2)
        sha, subject = parts[0][:8], parts[1].strip()
        body = parts[2] if len(parts) > 2 else ""
        parsed = parse_commit_changelog(body)
        if parsed is None:
            missing.append(f"- {sha} {subject}")
            continue
        pr_match = PR_SUFFIX_RE.search(subject)
        pr_link = f" ([#{pr_match.group(1)}]({repo_url}/pull/{pr_match.group(1)}))" if pr_match else ""
        for section, text in parsed:
            suffix = "" if (pr_match and f"#{pr_match.group(1)}" in text) else pr_link
            grouped[section].append(f"- {text.rstrip('.')}{suffix}.")
    output: list[str] = []
    for section in SECTIONS:
        if grouped[section]:
            output.append(f"### {section}")
            output.append("")
            output.extend(grouped[section])
            output.append("")
    if missing:
        output.append("<!-- Commits without a ### Changelog section:")
        output.extend(missing)
        output.append("-->")
    return "\n".join(output).strip()


def main() -> int:
    parser = argparse.ArgumentParser(prog="changelog.py")
    sub = parser.add_subparsers(dest="command", required=True)

    extract_cmd = sub.add_parser("extract")
    extract_cmd.add_argument("version")
    extract_cmd.add_argument("--file", default="CHANGELOG.md")

    draft_cmd = sub.add_parser("draft")
    draft_cmd.add_argument("base_ref", nargs="?")
    draft_cmd.add_argument("--repo-url", default=REPO_URL)

    args = parser.parse_args()
    if args.command == "extract":
        text = extract_version_section(pathlib.Path(args.file), args.version)
        if text:
            print(text)
        return 0
    if args.command == "draft":
        text = draft_changelog(args.base_ref, args.repo_url)
        if text:
            print(text)
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
