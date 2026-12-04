# m0t client

The code that runs on your computer when you use [m0t](https://m0t.dev): the installers, the helpers and the updater. It is open source under the Apache License 2.0.

Say it: m zero t.

You do not need this repository to use m0t. Install it from https://m0t.dev. This repository is public so that you, and any security tool, can read what runs on your computer.

The service that delivers the rulebook is run by the author and is not published.

## What is here

| Folder or file | What it is |
|---|---|
| `installers/install.sh` | The installer for macOS and Linux. |
| `installers/install.ps1` | The installer for Windows (PowerShell 5.1 or 7). |
| `installers/payload/hook.sh`, `hook.ps1` | The helpers. They run inside your coding tool's hooks. |
| `installers/payload/update.sh`, `update.ps1` | The updater. |
| `installers/tidy/check.sh`, `check.ps1` | A read-only check that your agent runs when you ask it to tidy a project. It lists files; it never moves or deletes anything. |

The service fills a few placeholders into these files when it serves them: its own address (`__BASE_URL__`), the product name (`__PRODUCT__`), the setup version, the public key for update signatures, and, inside the installers, a copy of the updater. The files here show the placeholders as they are. Everything else is the file you run.

## What the installer does

- It needs no administrator rights. It does not use `sudo`.
- It asks for your email address and a code the service sends you, or an install code from your account page. It sends the service your email address and your machine name.
- It finds the coding tools on your computer (Claude Code, Gemini CLI, Codex CLI, Cursor, Windsurf, VS Code with Copilot) and connects each one to m0t. It writes the device key for this machine into each tool's own settings, because the tool needs it. It prints no key.
- It adds one marked block to each agent's global instruction file, and one marked entry to each tool's settings file. Text outside the markers is not touched.
- With your consent, and only if git is installed, it adds `_to_be_deleted/` to your global git ignore file, inside a marked block.
- It keeps its own files in one folder: `$XDG_CONFIG_HOME/m0t`, or `~/.config/m0t` on macOS and Linux, and the matching folder on Windows.
- Running it again repairs the setup. It adds tools installed since and keeps the same device key.
- `--no-hooks` (`-NoHooks` on Windows) connects the tools but adds no helpers.

It changes nothing else. `install.sh --print` prints the script without running it.

## What the helpers do

A helper reads a local index of rule titles and keywords, compares it with your words on your computer, and tells your agent which rules apply. It never reads rule text from the index. Nothing you type leaves your computer.

In Claude Code, the helper also looks at the end of each turn. It reads the session record on your computer to see whether a code file was changed and nothing was tested after it. If so, it asks the agent once to check its work. It keeps and sends nothing from the record.

If anything fails, the helper ends quietly and your tool works as before.

Each time the updater checks, it reports to the service: the setup version, the helper version, the result of the last update, which tools have helpers, and daily counts (prompts, prompts with rules added, rules added, summaries). It never sends prompt text or rule addresses.

## How updates work

- The updater runs when a session starts, at most once per check interval (6 hours by default, set by the service in the signed manifest). There is no background program.
- It asks the service which helper release your machine should have. It downloads the release into a new folder.
- It refuses a manifest that is not signed by the key the installer stored on your computer (ECDSA P-256 with SHA-256). It refuses any file whose SHA-256 does not match the manifest.
- It runs the new release's self-test, and only then switches one pointer. The previous release stays on your computer. A failed check changes nothing and is reported.
- After a switch, and at most once a day, it runs the installer in repair mode. That touches nothing outside m0t's own markers and entries.
- Your choice, auto or ask, is yours. Auto is the default.
- A release that the author marks as a security fix applies in both modes, with a note that says what was fixed.
- Every release is listed in `RELEASES.md` in this repository, with its file hashes, before it rolls out.
- Every release is signed, and the updater refuses a file whose hash does not match the signed list. Today one signing key signs every release. The updater also supports two levels of keys (a root key that is never on the server signs the list of release keys, and a release key signs each release), so a key can be replaced without anyone reinstalling; the move to two levels is being prepared, and this file will say when it is done.

## How to check the files on your computer

The files of the current release are in the `payload` folder inside the m0t folder, in a folder named by version (the file `payload/current` names it). Run `sha256sum` (Linux), `shasum -a 256` (macOS) or `Get-FileHash` (Windows) on each file and compare with the entry for that version in `RELEASES.md`. The list holds the hashes of the files as served, with the placeholders filled in. A command that does this check for you is planned.

## How to remove it

One command removes everything m0t added:

```
curl -fsSL https://m0t.dev/install.sh | bash -s -- --uninstall
```

On Windows:

```
& ([scriptblock]::Create((irm https://m0t.dev/install.ps1))) -Uninstall
```

It removes the connections, the marked blocks and entries, the hooks, the launcher, the helper files and the m0t folder, and it deletes this machine's device on the service.

## Licence

Apache License 2.0. The full text is in [`LICENSE`](LICENSE). [`NOTICE`](NOTICE) names the product and the copyright holder.

The installers, the helpers and the updater are published here with their placeholders, as described above. `RELEASES.md` holds the hashes of the files as served, which are the files on your computer. Each of these files carries two comment lines at the top: the copyright line and `SPDX-License-Identifier: Apache-2.0`. `LICENSE` and `NOTICE` cover every file in this repository.

## Security

See [`SECURITY.md`](SECURITY.md). Do not open a public issue for a security problem.

## Credit

m0t, by Toluwalase Mebaanne. https://m0t.dev

Copyright 2026 Toluwalase Mebaanne.
