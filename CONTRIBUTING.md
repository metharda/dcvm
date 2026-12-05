# Contributing to dcvm

Read [Architecture](docs/architecture.md) for how dcvm works and
[Development](docs/development.md) for the repository layout, the workflow
and the shared helpers. This page holds the rules a change has to follow.
[Compatibility](docs/compatibility.md) lists what 1.x must not break, and
[Non-goals](docs/non-goals.md) what dcvm won't take on.

## Code

- **Match the surrounding code**: naming, idiom, the way the module parses
  its arguments, the output helpers (`ui_*`, `print_*`). No new abstraction
  for a single use.
- **Shared helpers go in `lib/utils/common.sh`.** Look there before writing
  a function; a helper used by more than one script belongs there, not in a
  copy in each script.
- **Errors.** Fail with `die <code> <message>`, or with
  `print_error <message> <code>` and a return, using the error codes in
  [Compatibility](docs/compatibility.md#error-codes); the code decides the
  exit status and the `--json` error envelope. Add a code only when none
  fits, and then list it in compatibility.md, in the status tables of
  `common.sh`, `dcvm-server.py` and `dcvm-client.py`, and in the test.
- **Stable surfaces only grow.** Command names, flags, `--json` fields, exit
  statuses, error codes, config keys, the on-disk layout and the socket
  protocol may gain things in 1.x, never lose or change them. Human output is
  not stable.
- **Untrusted input.** Everything a guest or a non-root caller controls (VM
  names, guest-reported addresses, archive contents, paths) is validated at
  the boundary with the `validate_*` helpers; root never follows a path a
  user can swap.
- **virsh options go before `--`.** After `--` virsh takes every word as
  data, so `virsh domifaddr -- "$vm" --source lease` silently ignores
  `--source`. Write `virsh domifaddr --source lease -- "$vm"`.
- **Bash 5.1.** Code must parse and run on bash 5.1 (Ubuntu 22.04, Debian
  12). For example, a one-line `case ... esac` inside `$( )` doesn't parse
  there.

A new script under `lib/` starts like the others:

```bash
#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"
```

and its `main` answers `--help` (`wants_help`, `ui_help`) before it calls
`load_dcvm_config` or changes anything. A new command also needs a route and
a line in `show_usage` in `dcvm`, and bash completion in
`lib/utils/dcvm-completion.sh`.

## Comments

Only a one-line comment, and only for a "why" the code can't show: a
security reason, a tool or libvirt quirk, an ordering constraint.

```bash
# dcvm ssh/exec/cp connect to this address; a guest agent could name another VM's.
ip=$(get_vm_ip_trusted "$vm")
```

No function descriptions that restate the name, no file headers, no section
banners, no narration of what the next line does, and no comment longer than
one line. If it needs a paragraph, it belongs in a doc or the commit message.

## Checks

Run these before you push. CI runs the same, but GitHub's shellcheck is newer
than most distributions' and flags things a local one doesn't, and the other
way round, so run the local one too:

```bash
shfmt -i 2 -d dcvm $(git ls-files -- '*.sh')
shellcheck -S error dcvm $(git ls-files -- '*.sh')
python3 -m py_compile lib/server/*.py
bash lib/utils/test-suite.sh --quick      # no root, no VMs; what CI runs
```

`shfmt -i 2 -w` rewrites files in place. Note that shfmt 3.8 drops a
leading `(` from case patterns.

## Tests

Every new behaviour or fix comes with a test in `lib/utils/test-suite.sh`,
in its existing style: stub `virsh`, `iptables` and the like, one
`log_test PASS`/`FAIL` per behaviour, registered next to similar tests. A
test must fail when the change is reverted, and must pass as a non-root user
on a machine without `/etc/dcvm-install.conf` (CI runs it that way). For
changes the suite can't cover (libvirt, the network, real VMs), say in the
pull request how you tested them on a host.

## Testing on a host with dcvm installed

On a host with `/etc/dcvm-install.conf`, `./dcvm` from a clone loads the
*installed* libraries in `/usr/local/lib/dcvm`, not your `lib/`. Point it at
the clone:

```bash
sudo DCVM_LIB_DIR="$PWD/lib" ./dcvm <command>
```

Run it as root: a non-root `dcvm` hands the command to the installed
socket service, which always runs the installed code. To test the service
itself, install your branch (`DCVM_REPO_SLUG` / `DCVM_REPO_BRANCH`, see
[Installation](docs/installation.md#quick-installation)).

## Docs and changelog

A user-visible change updates the command's `--help`,
[docs/usage.md](docs/usage.md) and the topic doc (networking, backups, users,
security, compatibility for stable surfaces), and adds a line to
[CHANGELOG.md](CHANGELOG.md) under `## [Unreleased]` in `### Added`,
`### Changed`, `### Fixed` or `### Security`, in plain user-facing words,
ending with the issue number. Don't paste long output samples into docs:
human output changes.

## Commits

- **Fixes and docs in separate commits**: code, tests and the changelog in
  one, `docs/` changes in another.
- **Stage only the files of that change** (`git add <paths>`, not `git add
  -A`).
- Message: a short imperative sentence naming the behaviour and the issue,
  e.g. `dcvm ttl renews a VM's lease (#206)`.

## Pull requests

- **Version bump.** CI (`version-bump.yaml`) rejects a pull request whose
  `Version: X.Y.Z` in `show_version()` in `dcvm` isn't higher than on `main`,
  docs-only ones included: `dcvm self-update` compares that string, so an
  unbumped change never reaches installed hosts. If another PR takes the
  same version first, rebase and bump again.
- CI also runs `bash -n`, `shellcheck -S error`, `shfmt -i 2 -d` and the
  quick test suite on Ubuntu 22.04, the latest Ubuntu and Debian 12.
- A release PR moves `[Unreleased]` to `[X.Y.Z]` with its compare link;
  tag `vX.Y.Z` on the merge commit right after the merge.

By contributing you agree that your contributions are licensed under the
project's [Apache-2.0 license](LICENSE).
