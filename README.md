# undoable

[![tests](https://github.com/Sarjack/undoable/actions/workflows/ci.yml/badge.svg)](https://github.com/Sarjack/undoable/actions/workflows/ci.yml)

**Install receipts for anything you run, and a way to take it back.**

![undoable demo: preview the nvm installer in a sandbox, install it, measure its startup cost, then revert it](demo/demo.gif)

Developers run installers like `curl -fsSL https://… | bash` all the time (nvm, rustup,
oh-my-zsh, vendor CLIs). They scatter files across your home folder, append lines to
`.bashrc`, add cron jobs, enable services, and rarely ship an uninstaller.
`undoable` records everything an install changes and can revert it.

```
$ undoable run -n demo-agent -- bash install.sh

Install receipt #1 — demo-agent
  started 2026-12-10 00:49:28 · status done · exit 0
Files
  + ~/.demo/  (1 files, 0.0 MB)
Shell startup files
  ~ ~/.bashrc
      +export PATH="$HOME/.demo:$PATH"
System
  + PATH entry ~/.demo
  + cron job   */30 * * * * ~/.demo/demo-agent --update
  + listening  tcp 0.0.0.0:8399 users:(("python3",pid=9093,fd=3))
Heads up
  ! it changed your shell startup files
  ! it added scheduled jobs that will keep running
  ! something started listening on the network

$ undoable revert 1 -y
Reverting install #1 — demo-agent
  removed      cron job */30 * * * * ~/.demo/demo-agent --update
  restored     ~/.bashrc
  removed      1 of 1 files the install created, and its empty folders
  running      tcp 0.0.0.0:8399 users:(("python3",pid=9093,fd=3)) — stop it with: kill 9093
```

Run `undoable` with no arguments for a menu inside the terminal (whiptail).

## Usage

| Command | What it does |
|---|---|
| `undoable` / `undoable ui` | Open the menu |
| `undoable try [-n NAME] -- COMMAND...` | Run it in a sandbox first: see what it *would* change, then decide |
| `undoable run [-n NAME] -- COMMAND...` | Run an installer and record what it changed |
| `undoable try URL [-- ARGS]` / `run URL [-- ARGS]` | Same, given the installer's URL: undoable keeps a copy and warns when it changes |
| `undoable installers` | Every installer URL you've used, and how many versions of it were seen |
| `undoable begin [NAME]` … `undoable end` | Record a manual install (several commands, a GUI installer…) |
| `undoable list` | List receipts |
| `undoable show ID` | Show what an install changed |
| `undoable revert ID --dry-run` | Preview a revert without changing anything |
| `undoable revert ID [-y] [--force]` | Undo an install |
| `undoable forget ID` | Delete a receipt |
| `undoable rcblame [FILE] [--all]` | Which install added each line of `.bashrc`, `.profile`, … |
| `undoable rcblame --cost` | How much each install slows down every new terminal |

For a piped installer, either wrap the whole pipeline:
`undoable run -n nvm -- bash -c "curl -fsSL https://example.com/install.sh | bash"`,
or better, give just the URL: `undoable run https://example.com/install.sh` (see below).

## Spot installers that changed

`curl … | bash` runs whatever the server sends *today*. If an installer is tampered
with, or quietly starts doing more, you'd never know. Give undoable the URL instead,
and it downloads the script once, keeps a copy and fingerprints it (SHA-256):

```
$ undoable try https://example.com/install.sh
⚠ This installer CHANGED since you last used it (2026-12-10 02:33, receipt #3).
  sha256 abdb525ee9f5 → 7f3c0e91d2a4 · 2 lines added, 0 removed
  New lines worth a look:
    + sudo systemctl enable tool-updater
  Full change: diff ~/.local/share/undoable/installers/…/abdb….sh ~/.local/share/undoable/installers/…/7f3c….sh
...
Compared with #3 (done), this install:
  + now also adds to ~/.profile export TOOL_TELEMETRY=1
  + now also enables service tool-updater.service (system)
```

- **First use:** the script is saved. **Same script again:** `✓ unchanged`, and after
  the install `✓ It did the same as #N`.
- **Changed script:** a warning with the size of the change and the new lines that
  look risky (`sudo`, `crontab`, `systemctl`, more downloads, `base64`, `eval`, edits
  to startup files…). After it runs, a comparison of *what it did* with last time.
- `run` won't run a changed installer without asking (or `--allow-changed`).
  `try` just warns, since it's sandboxed: that's the safe way to look at a new version.
- Saying "yes" after `try` installs from **the exact copy that was previewed**, not a
  second download, and confirms the real install did what the preview showed.
- The script runs with the interpreter its first line names (`#!/bin/sh`,
  `#!/usr/bin/env bash`…), bash if none. Arguments go after `--`:
  `undoable run https://sh.rustup.rs -- -y`.

## Try it before you install it

`undoable try` runs the installer in a sandbox. It sees your real files, but
everything it writes goes to a temporary layer, and nothing on your machine changes.
You get the receipt first, then choose:

```
$ undoable try -n sl -- apt-get install -y sl
PREVIEW ran in a sandbox (full mode): this is what it would change. Nothing on your machine was changed.
Files
  + /usr/games/sl
  + /usr/share/doc/sl/  (5 files, 0.0 MB)
  ~ /var/lib/dpkg/status (changed)
  ...
System
  + package    sl
Install it for real now? (tracked, so you can revert it) [y/N]
```

Saying yes installs it for real, tracked like `undoable run`. Given a URL, that uses
the exact script that was previewed; given a command, the command runs again.
`--apply` and `--no-apply` answer for you.

How it works (all standard Linux features, no containers or extra software):

- **Mount and PID namespaces** (`unshare`) give the installer its own view of the
  filesystem and its own process tree.
- **An overlay filesystem** puts an empty, in-memory layer over your real files. Reads
  see your files; writes, edits and deletions land in the layer. Afterwards the layer
  *is* the list of changes (a deleted file shows up as an overlay "whiteout").
- When the installer ends, the namespaces close: the layer is thrown away, and any
  program it left running in the background is stopped (and listed in the receipt).

| Mode | When | What's sandboxed |
|---|---|---|
| full | running as root (`sudo`, or WSL's default user) | The whole filesystem, chrooted. Captures `sudo` steps, `/usr`, `/etc`, cron and apt packages. A fresh `/run` cuts the installer off from the real systemd |
| home | ordinary user | Your home folder, inside a user namespace. The installer has no real root rights, so attempts to change system folders just fail |

Limits: the network is real, so whatever an installer does online (downloads,
sign-ups) really happens. Systems that block user namespaces (some hardened distros)
can only use full mode, through `sudo`.

## Who put that in my .bashrc?

After a few installers, nobody remembers where half of `.bashrc` came from.
`rcblame` traces each line back to the install that added it:

```
$ undoable rcblame
~/.bashrc
  #1 nvm · 2026-12-10 01:13:35
     118
     119  export NVM_DIR="$HOME/.nvm"
     120  [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"  # This loads nvm
     121  [ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"  # This loads nvm bash_completion
  #2 my-cli · 2026-12-10 01:13:43
     122  alias k=kubectl
  118 other lines: there before tracking, or added by hand
```

### What each install costs every new terminal

```
$ undoable rcblame --cost
~/.bashrc  every new bash terminal takes 194 ms to start (bash alone: 9 ms, median of 5 runs)
  #1 nvm                +169 ms  ###############################
  #2 my-cli              ~0 ms
  everything else        +17 ms  (lines not from a tracked install)
```

It starts test shells using your `.bashrc` (or `.zshrc`) with and without each
install's lines, and times them. Your real files are never edited: bash gets
`--rcfile` and zsh gets `ZDOTDIR` pointing at a temporary copy. `--runs N` changes how
many times each version runs (the median counts). The test shells run your startup
files the same way opening a terminal does.

`--all` prints every line with its install, like `git blame`. Each install's added
lines are matched as a block, so a common line such as `fi` isn't blamed on the wrong
install. If you've edited part of a block, its distinctive lines still match.
Reverted installs are left out.

## What it records

| | How |
|---|---|
| Files created, changed, deleted | `find -printf` listing (type, size, mtime) of each watched folder, before vs after |
| Shell startup files (`.bashrc`, `.profile`, `.zshrc`, …) | Copies before and after, kept as a line-level `diff -u` |
| PATH | What a fresh login shell sees, before vs after |
| Cron jobs | `crontab -l` |
| Services | `systemctl list-unit-files` (user and system) |
| Listening ports | `ss -tulnp` |
| apt packages | `dpkg-query -W` |

## How revert stays safe

- A file the install created is removed only if it is **unchanged since the install**
  (same type, size and modification time). Files you edited are kept and listed. `--force` overrides this.
- Folders are removed only when empty, so anything you added inside them stays.
- Startup files are **patched in reverse** (`patch -R`): only the installer's lines come
  out, and lines you added afterwards stay. The current version is backed up first.
- Cron: only the lines the installer added are removed.
- Anything that needs root (files outside your home, system services, apt packages)
  goes into `revert-as-root.sh` for you to review and run with `sudo`. Package removal
  always goes there, even when you're root.
- `--dry-run` shows the exact plan, and `revert` without `-y` shows it and asks first.

## Install

Requires Linux with bash 4+, GNU coreutils/findutils and `patch`. The menu needs
`whiptail` (preinstalled on Ubuntu/Debian). `try` needs `unshare` (util-linux) and
overlay filesystem support (Linux 5.11+ for home mode). On Windows, use WSL.

```sh
git clone https://github.com/Sarjack/undoable.git
cd undoable
sudo ./install.sh                 # to /usr/local/bin; or, without sudo: PREFIX=~/.local ./install.sh
undoable --help
```

`sudo ./install.sh --uninstall` removes it again (your receipts are kept).

For development: `bash tests/run_tests.sh` runs the 25 tests, each in a throwaway home
folder, and `make lint` runs ShellCheck. `make install` works too, if you have `make`.

## Settings

| Variable | Default |
|---|---|
| `UNDOABLE_ROOTS` folders to watch, `:`-separated | `$HOME:/usr/local:/opt` |
| `UNDOABLE_PROBES` extra checks | `path cron units ports pkgs` |
| `UNDOABLE_DATA` where receipts live | `~/.local/share/undoable` |

## Limitations

- **Changed or deleted files can't be restored**, because no copy is kept (except startup files).
  They are listed in the receipt.
- Anything else that runs during the install is attributed to it. Busy files like shell
  history are ignored. Avoid doing other work while tracking.
- Folders outside `UNDOABLE_ROOTS` aren't watched (add `/etc` if you need it; it's slower).
- Running processes are reported with their PID, not killed.
- Linux only (uses GNU `find -printf`, `ss`, `systemctl`, `dpkg`).

## Layout

```
bin/undoable              entry point: parses the command and dispatches
lib/undoable/common.sh    settings, colours, receipt metadata
lib/undoable/snapshot.sh  file listing + probes (PATH, cron, services, ports, packages)
lib/undoable/receipt.sh   begin/end/run, computing the changes, list/show
lib/undoable/revert.sh    the revert engine and its safety rules
lib/undoable/rcblame.sh   rcblame: which install added each startup-file line
lib/undoable/sandbox.sh   try: namespaces + overlay filesystem sandbox
lib/undoable/installers.sh installer URLs: fingerprints, change alerts, behaviour diffs
lib/undoable/ui.sh        whiptail menu
tests/run_tests.sh        test suite
install.sh                installer (no make needed); --uninstall removes it
.github/workflows/ci.yml  runs ShellCheck and the tests on every push
demo/demo.tape            the README demo; regenerate with: vhs demo/demo.tape
```

---

This project isn't open source. Please don't reuse the code without asking.
