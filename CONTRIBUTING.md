# Contributing

Marmennill is maintained by Olle Marmenlind. This guide was drafted by his AI assistant.

## Reporting bugs

Search open and closed issues first. When filing a bug report, include:

- `marmennill --version` and `crystal --version`.
- Relevant output from `marmennill --doctor .` in the affected workspace.
- Your OS, editor, and minimal reproduction steps.

If you attach `--log-file` output, review it first because debug logs can include source code.

## AI usage

Marmennill is built with heavy AI assistance, so AI-assisted pull requests are welcome:

- **Disclose it:** State the tool you used and roughly what part it wrote.
- **Understand the change:** Be able to explain what your code does and how it handles edge cases without pasting agent reasoning into review threads.
- **Trim generated text:** Edit AI-written issues and pull request descriptions down to the point instead of submitting walls of boilerplate.

## Local development and pull requests

Read [docs/ARCHITECTURE.md](./docs/ARCHITECTURE.md) before making structural changes, and open an issue before starting large features. Fill in the pull request template (`Why`, `What`, and `Changelog`):

- Do not edit `CHANGELOG.md` in pull requests; release entries are collected from PR `### Changelog` sections at release time.
- Put reviewer-only notes, test output, screenshots, and AI tool disclosure in a PR comment so the squash commit message stays focused.

Keep pull requests focused. For day-to-day changes, build the analysis worker without `-O2`, run targeted specs for the areas you changed, and check formatting (excluding line-numbered `spec/fixtures/`):

```sh
shards install --ignore-crystal-version
mkdir -p bin
crystal build src/marmennill.cr -o bin/marmennill --no-debug
bash scripts/spec-batches.sh spec/lightweight/references_spec.cr
crystal tool format --check src spec/*.cr spec/lightweight
```

Use `-O2` only for release or benchmark builds. On Windows, invoke `crystal spec --no-debug <spec files>` directly with `MARMENNILL_WORKER_BIN` set to `bin\marmennill.exe`.

For broad or cross-cutting changes and release verification, run the full 5-batch suite (`.github/workflows/specs.yml` is triggered manually via `workflow_dispatch`, not automatically on pull requests):

```sh
bash scripts/spec-batches.sh
```

If you change `editors/vscode/`, also run:

```sh
cd editors/vscode
npm ci
npm test
npm run build
```

If you change `editors/neovim/`, run:

```sh
nvim --headless -u NONE -l editors/neovim/test/headless.lua
```

If you change `benchmarks/`, run:

```sh
python3 -m unittest discover -s benchmarks -v
```
