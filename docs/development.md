# Development

How the repository is laid out, how to work on it, and how to re-record the
README demos. [CONTRIBUTING.md](../CONTRIBUTING.md) has the rules for code,
comments, tests, commits and pull requests; this page doesn't repeat them.

- [Repository layout](#repository-layout)
- [Workflow](#workflow)
- [Conventions](#conventions)
- [Shared helpers](#shared-helpers)
- [Recording the demos](#recording-the-demos)

See also: [Architecture](architecture.md) · [Operations](operations.md)

## Repository layout

```
dcvm/
├── dcvm                        # CLI entry point: routes commands, holds the version
├── lib/
│   ├── agents.md               # dcvm help agents
│   ├── core/
│   │   ├── access.sh           # info, whoami, protect, share, ttl, reap, user, owner
│   │   ├── connect.sh          # dcvm ssh, exec, cp
│   │   ├── create-vm.sh        # dcvm create (cloud image + cloud-init)
│   │   ├── custom-iso.sh       # dcvm create-iso / create -o file.iso
│   │   ├── delete-vm.sh        # dcvm delete
│   │   └── vm-manager.sh       # list, status, start, stop, restart, console
│   ├── network/
│   │   ├── network-manager.sh  # dcvm network (show, status, vnc, ...)
│   │   ├── port-forward.sh     # dcvm network ports
│   │   └── dhcp.sh             # dcvm network dhcp
│   ├── storage/
│   │   ├── backup.sh           # dcvm backup / restore
│   │   └── storage-manager.sh  # dcvm storage / storage-cleanup (hourly timer)
│   ├── installation/
│   │   ├── install-dcvm.sh     # installer (also the curl | bash entry point)
│   │   ├── self-update.sh      # dcvm self-update
│   │   ├── post-update.sh      # setup after an update; pre-revert.sh before --revert
│   │   └── uninstall-dcvm.sh   # dcvm uninstall
│   ├── server/
│   │   ├── dcvm-server.py      # root side of the socket: identity, policy, quotas, locks
│   │   ├── dcvm-client.py      # what dcvm runs for a user without root
│   │   └── dcvm-agent-shell.py # dcvm agent-shell, the sshd forced command for agents
│   └── utils/
│       ├── common.sh           # shared helpers, sourced by every script
│       ├── mirror-manager.sh   # cloud image mirrors (dcvm template)
│       ├── fix-lock.sh         # dcvm fix-lock
│       ├── doctor.sh           # dcvm doctor (also run by other commands and at boot)
│       ├── dcvm-completion.sh  # bash completion
│       └── test-suite.sh       # repository test suite
├── docs/
│   ├── demo/                   # VHS tapes, the GIFs they produce, their scripts
│   └── examples/
├── .github/workflows/          # lint, format, test, version-bump
├── CHANGELOG.md
└── CONTRIBUTING.md
```

## Workflow

1. **Branch** from `main` (`feature/...`, `fix/...`).
2. **Change** the script under `lib/`. New commands also need a route in
   `dcvm`, a line in `show_usage`, completion in `dcvm-completion.sh`, and
   docs in [usage.md](usage.md).
3. **Run the checks** (the code must work on bash 5.1; on macOS use
   Homebrew's bash):

   ```bash
   bash lib/utils/test-suite.sh --syntax   # bash -n + shellcheck
   bash lib/utils/test-suite.sh --quick    # what CI runs; no root, no VMs
   shfmt -d -i 2 dcvm lib                  # formatting, as in CI
   shellcheck -S error dcvm lib/*/*.sh     # locally too: CI's shellcheck is newer
   sudo bash lib/utils/test-suite.sh --full  # on a KVM host: creates and deletes a VM
   ```

4. **Bump the version** in `dcvm` (`Version: X.Y.Z` in `show_version`) and
   add a [CHANGELOG.md](../CHANGELOG.md) entry. CI rejects a pull request that
   doesn't raise the version.
5. **Test on a real host.** On a machine where dcvm is installed, `./dcvm`
   from a clone runs the *installed* libraries unless you point it at yours:
   `sudo DCVM_LIB_DIR="$PWD/lib" ./dcvm <command>` (see
   [CONTRIBUTING.md](../CONTRIBUTING.md#testing-on-a-host-with-dcvm-installed)).

CI (`.github/workflows/`) runs on pull requests that touch shell files:
`bash -n` and `shellcheck -S error` on every script, `shfmt -i 2`, the quick
test suite on Ubuntu 22.04, the latest Ubuntu and a Debian 12 container, and
the version-bump check.

## Conventions

- Scripts start with `#!/usr/bin/env bash`, find their directory with
  `SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"`, source
  `../utils/common.sh`, answer `--help`, then call `load_dcvm_config`.
- Output goes through the helpers in `common.sh`, so every command looks the
  same: a `ui_title`, one `ui_step` per step (wrap slow commands in `ui_run`),
  then `ui_done` or a `ui_box`, and `ui_next`. Listings are a `ui_title` and
  a `ui_table` (or `ui_kv`), with `ui_section` between parts; help texts go
  through `ui_help`. Colour only on a terminal and
  never without a symbol or word next to it; keep `ui_box` rows ASCII.
  Errors and warnings always print; detail lines go through `print_info`,
  which `ui_quiet` hides unless `DCVM_VERBOSE=1`.
- Validate user input with the `validate_*` helpers before writing anything.
- Two-space indentation, kebab-case file names.
- Anything that runs inside the guest goes into the cloud-init `user-data`;
  passwords go in only as hashes (see [security.md](security.md)).
- `VERBS` in `lib/server/dcvm-agent-shell.py` is the allowlist of
  `dcvm agent-shell`, part of the 1.x contract: it only grows, and a command
  joins it only when no form of it reads or writes a host path the caller
  names (no ISO, export folder, archive or base image), since agent-shell
  accounts must not reach host files. Narrow such a command's options there
  (as `create -o` and `--base` are), and list the change in
  [compatibility.md](compatibility.md#system).

## Shared helpers

`lib/utils/common.sh` is the one place for logic used by more than one
script; the installer sources it too (from the checkout, or fetched from the
same branch when it runs on its own). Reuse these before writing new code.
Image downloads have one module, `lib/utils/mirror-manager.sh`
(`rank_mirrors`, `download_with_mirrors`, `download_image_ui` with its
progress view, `image_label`), sourced by `create`, `backup`, the installer
and `dcvm template`. The Fedora releases share one mirror list
(`FEDORA_MIRRORS`) and differ only in their compose (`FEDORA_COMPOSES`);
`fedora_release` maps a template name to its release.

| Area | Functions |
| :--- | :-------- |
| Output and logs | `print_info`, `print_success`, `print_warning`, `print_error`, `print_status`, `log`, `log_to_file` |
| Errors and JSON | `die <code> <message>`, `print_error <message> <code>`, `error_status` (code to exit status), `json_run` (the `--json` error envelope), `json_str`, `DCVM_API` |
| Screens | `ui_title`, `ui_section` (heading inside a screen), `ui_step` (one line per step), `ui_run` (spinner around a slow command), `ui_kv` (label and value lines), `ui_table` (tab-separated rows), `ui_box` (key result), `ui_done` (result line), `ui_next` (next steps), `ui_help` (colours a help text), `ui_quiet` (hide info/success lines; `DCVM_VERBOSE=1` shows them), `confirm_action` (y/N question) |
| Live output | `ui_live` (can we draw?), `ui_watch` (redraw while a background job runs), `ui_spin` / `ui_spin_clear` (spinner line), `ui_bar` (progress bar) |
| Formatting | `plural` (`3 VMs`), `format_bytes` (`6.9 GB`), `file_bytes` |
| Repository | `fetch_repo_file`, `list_repo_files` (the installer and `self-update` download dcvm with them) |
| Base images | `current_build`, `register_build`, `find_build`, `disk_backing`, `build_image`, `prepare_vm_disk` (pin or move a stopped VM's disk), `rebase_disk` (safe, on a copy), `vm_disk_outdated`, `prune_builds`, `legacy_references`, `write_base_record`, `disk_fits_build` / `legacy_disk_build` (for disks from before 0.9.9) |
| Config and checks | `load_dcvm_config`, `require_root`, `command_exists`, `check_dependencies` |
| Validation | `validate_vm_name`, `validate_vm_name_list`, `validate_username`, `validate_password`, `validate_package_list`, `validate_ip_in_subnet`, `validate_memory_size`, `validate_cpu_count`, `validate_disk_size`, `trim_whitespace` |
| VMs | `list_datacenter_vm_names`, `check_vm_exists`, `get_vm_state`, `get_vm_ip`, `get_vm_mac`, `get_vm_disk_path`, `get_vm_username`, `default_username`, `list_datacenter_vms`, `is_vm_in_network`, `stop_vm_gracefully` |
| Network | `get_port_mappings_file`, `read_port_mappings`, `check_port_forward`, `check_port_connectivity`, `check_ping`, `get_host_ip`, `detect_host_ip`, `save_iptables_rules` |
| DHCP | `leases_table`, `filter_lease_lines`, `cleanup_dhcp_lease` (locked), `cleanup_dhcp_lease_unlocked` |
| Credentials | `read_password` (no echo), `generate_password_hash` (SHA-512 crypt), `generate_random_mac` |
| Prompts | `interactive_prompt_memory_common`, `interactive_prompt_cpus_common`, `interactive_prompt_disk_common`, `interactive_prompt_static_ip_common`, `confirm_action`, `require_confirmation` |

## Website

The site at <https://metharda.github.io/dcvm/> is an [Astro](https://astro.build/)
project in `site/`, with the docs under Starlight.

- `site/src/pages` and `site/src/components` hold the landing page. `site/src/data`
  has the hero session, the recordings (which fill the use-case tabs) and the
  comparison tables as JSON; benchmark results are in `site/bench/results`.
- The docs are copied from `docs/*.md`, `docs/examples/*.md` and `lib/agents.md` into
  `site/src/content/docs/docs` every time you run `dev` or `build`. That
  folder is git-ignored: edit the sources, never the copy. Relative links to
  repo files are rewritten to GitHub URLs, and a link to a file that doesn't
  exist fails the sync.
- `site/scripts` has the sync, the source check and the social card.
  Benchmark code and results are in `site/bench`.

Use the Node version in `site/.nvmrc`. From `site/`:

```bash
npm ci
npm run dev             # syncs the docs and serves the site locally
npm run build           # syncs the docs, builds into dist/ and validates every link
npm run test:unit
npm run test:e2e        # builds a fixture site into dist-fixtures and tests it in Chromium
npm run check:sources   # fetches every source URL in the comparison data and checks its quote
npm run og              # redraws the social card and stamps which hero session it shows
npm run check:release   # fails while a placeholder remains
```

`check:release` fails while the hero session, any recording or the benchmark
results are still placeholders, so the site can't be deployed half-finished.
It also fails when the social card was drawn from an older hero session: run
`npm run og` after changing `src/data/hero-session.json`.

### The benchmark

`site/bench/run.sh` times dcvm, Multipass, Vagrant, virt-install and Docker
on one host and writes `site/bench/results/<date>-<host>.json`. The site
reads the newest file in that folder when it builds, so a new run changes
the charts without any other edit. See
[site/bench/README.md](../site/bench/README.md) for what it measures, how to
run it and what it leaves behind.

### Deploying

[`.github/workflows/pages.yml`](../.github/workflows/pages.yml) tests and
builds the site on every pull request that touches `site/`, `docs/`,
`lib/agents.md`, `dcvm` or the workflow, and deploys from `main`. Pushes to
`main` and manual runs also run `check:sources`; if it fails, the run shows
a warning and still deploys, so a source site that is briefly down can't
block a release. The repository's Pages source must be *GitHub Actions*. A
pull request that only changes `site/**`, `docs/demo/**` or `pages.yml`
skips the version bump check.

## Recording the demos

The GIFs in the README and the videos on the website are recorded from real
sessions with [VHS](https://github.com/charmbracelet/vhs) v0.12.1. Each
`docs/demo/*.tape` types real commands into a real dcvm host; nothing is
mocked. Waits for a VM to boot are hidden, and each recording says so in its
caption or on screen.

They are recorded on a GitHub-hosted runner by
[`.github/workflows/demos.yml`](../.github/workflows/demos.yml): the runner is
a fresh Ubuntu 24.04 VM with KVM, so it serves as the dcvm host and is thrown
away afterwards. Run it from the Actions tab (*Record demos*) or with:

```bash
gh workflow run demos.yml                       # every GIF, site video and the hero session
gh workflow run demos.yml -f tapes="hero backup" # some of them, in the table's order
gh workflow run demos.yml -f tapes=quickstart   # install GIF; installs from main
gh workflow run demos.yml -f tapes=screens      # screenshots of every long screen
gh run download --name demos                    # GIFs, videos and screenshots
```

Put the downloaded `docs/demo/*.gif` and `site/public/demo/*` in the same
folders of the repository, then set `"media": true` for each new video in
`site/src/data/recordings.json`. The commands listed beside a video there
must be typed in its tape, in the same order; `npm run test:unit` in `site/`
checks it.

| Tape | Output | Starting state (set by `docs/demo/prepare.sh`) |
| :--- | :----- | :--------------------------------------------- |
| `hero.tape` | `hero.gif`, site video | dcvm installed from the checkout, Ubuntu 24.04 image downloaded, no VMs |
| `backup.tape` | `backup.gif` (3x playback), site video | `web` from `hero.tape`, booted |
| `daily.tape` | `daily.gif`, site video | `web` and `ctf` (Debian 13) running |
| `agent-loop.tape` | `agent-loop.gif`, site video | User `agent` (added with `dcvm user add`) with the sample project in `~/project`; no `vm1`; `jq` on the host |
| `users.tape` | `users.gif`, site video | Accounts `alice` and `bob`, not yet dcvm users; `/etc/dcvm/limits.conf` with 2 VMs and 4096 MB per user, 1024 MB for bob; no `lab1` or `lab2` |
| `agent-isolation.tape` | `agent-isolation.gif`, site video | Users `agent` and `alice`; alice's `lab` at 10.10.10.60, not shared; agent's `vm1` answering on SSH |
| `agent-ttl.tape` | `agent-ttl.gif`, site video | User `agent` with no `vm1`; `jq` on the host |
| `quickstart.tape` | `quickstart.gif` (4x playback) | A fresh runner; it runs the README one-liner, so it shows `main` |
| `screens.tape` | screenshots | A fresh runner; installs from the checkout |
| `agent-real.tape` | site video | Claude Code on a workstation and dcvm on node4; recorded by hand, see [docs/demo/agent-real.md](demo/agent-real.md) |

`_style.tape` holds the shared look (JetBrains Mono 16, 1200x720, Catppuccin
Mocha, colourful window bar, teal margin) and `_login.tape` the hidden SSH
login to `$LAB_HOST`, which sets a plain `lab# ` prompt and exports
`VM_PASSWORD` from a root-only file, so no password is typed on camera.
`_login-user.tape` logs in the same way and then becomes the user the tape
names with `Env DEMO_USER`, with a `<user>@lab$ ` prompt and `DCVM_PASSWORD`
from that user's `~/.demo-pass` (mode 600). The tapes that switch users do so
off camera, with `su -`. VHS types into a terminal, where `dcvm create` asks
questions, so the users' tapes pass `-f`; an agent without a terminal needs
none.

`prepare.sh` is meant for throwaway hosts, a GitHub runner or a nested test
host: it adds the accounts `agent`, `alice` and `bob`, makes them dcvm users,
and leaves their VMs behind. It deletes a VM only when it belongs to the
tape's own user, and stops (asking you to remove or rename it) when a VM of
that name belongs to someone else, or when the home folder already holds a
different `project` or `capture-hero.sh` (for example after the script changed
in a newer checkout). The `users` tape replaces `/etc/dcvm/limits.conf` with small
quotas; `prepare.sh cleanup` puts back the file that was there (or removes it
if there was none). The workflow runs it after the recording step, even when a
tape failed.

The same tapes work against any dcvm host you can SSH into as root, such as a
nested test host: copy the checkout to `/root/dcvm-src` there (or set
`DCVM_SRC` for `prepare.sh`), write a VM password to `/root/.demo-pass`
(mode 600), run `prepare.sh <tape>` as root before each tape and
`prepare.sh cleanup` after the last, put the key in `./key` and run
`docker run --rm --network host -e LAB_HOST=<host> -v "$PWD":/vhs -w /vhs <vhs image with openssh-client> docs/demo/hero.tape`.

**Check every GIF** before committing it: look at the last frame and a
contact sheet of the whole recording for wrapped lines, leaked setup
commands, empty output or errors.

```bash
ffmpeg -v error -sseof -1 -i docs/demo/hero.gif -update 1 last.png
ffmpeg -v error -i docs/demo/hero.gif -vf "fps=1/2,scale=600:-1,tile=4x4" -frames:v 1 sheet.png
```

The workflow runs `docs/demo/shrink.sh` on each GIF: 20 fps keeps typing and
spinners smooth, and a 64-colour palette built from all pixels keeps the
coloured labels.

Each tape also writes `docs/demo/<name>.mp4` (git-ignored), and
`docs/demo/site-media.sh <name>` makes the website's files from it:
`site/public/demo/<name>.webm` (VP9) and `.mp4` (H.264), each at most 1.5 MB,
and a `.jpg` poster of at most 80 KB, the last frame unless you pass a time
(`site-media.sh users 00:00:20`). It lowers the quality step by step until a
file fits, and fails if none does. It needs ffmpeg; the workflow runs it in
the VHS image. Check the videos as you check the GIFs.

### The hero session

The terminal at the top of the website replays `site/src/data/hero-session.json`,
captured from a real run by `docs/demo/capture-hero.sh`. The workflow's
`hero-session` step captures it into `screens/hero-session.json`. On another
host, run `prepare.sh agent-loop` as root, which also puts the script in
`agent`'s home, then:

```bash
sudo -iu agent bash capture-hero.sh > hero-session.json
```

It runs the agent loop without a terminal, as an agent does (`create` with
`-k make`, as Ubuntu's cloud image has no `make`; `wait`; `cp`; `exec`;
`delete`), keeps each command's output as a terminal shows it, and turns the
longest silence of `create` and `wait` into a line such as
`waiting for SSH (54 s, shortened)`. It stops without printing anything when
a step fails or is missing, or when the VM password (from `DCVM_PASSWORD`,
`~/.demo-pass` or `/root/.demo-pass`) shows anywhere in the raw output. Copy the result to
`site/src/data/hero-session.json` and run `npm run og` in `site/`.
`capture-hero.sh --build <folder>` prints the JSON of a capture already made;
the unit tests use it.
