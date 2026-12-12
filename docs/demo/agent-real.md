# Recording `agent-real`

`agent-real.tape` records a real coding agent using dcvm: Claude Code on a
workstation (Linux or macOS) gets a plain task, "Run this project's tests in
a fresh Debian VM on node4 with dcvm, then clean up. Run dcvm there as ssh
agent@node4 dcvm <args>, without quotes around the dcvm part.", and drives
dcvm on node4 over SSH as the user `agent`, the "agent on another machine"
path in [users.md](../users.md#agents). Nothing past the task is scripted, so
each take differs; keep one clean run.

It can't run in CI: it needs the workstation's logged-in `claude`, so VHS runs
on the workstation, not in Docker.

## Once, on node4

Ask the owner first: node4 runs other VMs, and each step changes the host.

1. dcvm 1.0 or later: `dcvm version`.
2. A user `agent` in the `dcvm` group, with the workstation's public key:

   ```bash
   sudo useradd -m -s /bin/bash agent
   sudo dcvm user add agent
   sudo install -d -m 700 -o agent -g agent ~agent/.ssh
   sudo tee -a ~agent/.ssh/authorized_keys < workstation-key.pub
   sudo chown agent: ~agent/.ssh/authorized_keys
   ```

3. From the workstation: `ssh agent@node4 dcvm whoami` says `user`, and
   `ssh agent@node4 dcvm list --json` prints `[]`.

## Once, on the workstation

```bash
brew install vhs                          # macOS: brings ttyd and ffmpeg
brew install --cask font-jetbrains-mono   # the font in _style.tape
```

On Linux, put VHS v0.12.1, ttyd 1.7.7 and ffmpeg on `PATH` (the release
binaries work; VHS finds an installed Chrome) and JetBrains Mono's TTF files in
`~/.local/share/fonts`. Where AppArmor keeps Chrome's sandbox from starting
(Ubuntu 23.10 and later), set `VHS_NO_SANDBOX=true`; Chrome then loads only
VHS's own terminal page. VHS keeps every frame in `$TMPDIR` until the end, and
a long take fills a small `/tmp`: point `TMPDIR` at a folder on disk.

Claude Code must be logged in. The project the agent works on is
`agent-real-project/`: a Makefile whose `test` target runs `test.sh`, and
`.claude/settings.json`, which allows only `Bash(ssh agent@node4 dcvm:*)`,
`Bash(scp:*)` and `Read`. It is copied to `/tmp`, so no home folder or user
name shows in Claude Code's header:

```bash
rm -rf /tmp/agent-real-project
cp -R docs/demo/agent-real-project /tmp/agent-real-project
```

The tape starts Claude Code with a clean profile:

| Flag | Why |
| :--- | :-- |
| `--safe-mode` | No CLAUDE.md or memory, skills, plugins, hooks, MCP servers, custom commands, agents or output styles |
| `--setting-sources project` | Only the project's `.claude/settings.json`; no user or local settings |
| `--strict-mcp-config` | No MCP servers, as none is given with `--mcp-config` |
| `--permission-mode dontAsk` | Anything outside the allow list is refused at once instead of asking, so the unattended recording can't stop at a prompt |

Before the first take, start it once by hand in `/tmp/agent-real-project`
with the same flags, off camera: accept the folder trust question, check that
`/permissions` lists the three rules (if `--safe-mode` drops them, record
without it and keep the other flags), and look at what the header shows.
Then quit.

## Record

From the repository root, with node4 free of `agent`'s VMs:

```bash
vhs docs/demo/agent-real.tape     # writes docs/demo/agent-real-raw.mp4
ssh agent@node4 dcvm list --json  # [] afterwards; else: ssh agent@node4 dcvm delete <vm> --yes
```

The tape types the task, waits up to 45 minutes for the word "deleted" on
screen, and keeps 5 minutes after it; the edit trims the tail. The match is
broad because Claude Code folds long command output, so dcvm's own delete line
may never be visible, and a wait that runs out loses the whole take. If the
word came from the agent's prose before the delete ran, the take ends too
early: record it again. A take where the agent didn't run the tests in a VM,
didn't clean up, or a denied command left it stuck, is discarded.

The allow rule `Bash(ssh agent@node4 dcvm:*)` matches only the unquoted form
`ssh agent@node4 dcvm ...`. If the agent quotes the remote command
(`ssh agent@node4 "dcvm ..."`), `dontAsk` refuses every such command and the
take stalls: the task text asks for the unquoted form for this reason.

## Edit

Speed up long thinking and waits, and say so on screen. For example, keep
0-40 s, play 40-400 s 8 times faster with a label, keep the rest:

```bash
ffmpeg -i docs/demo/agent-real-raw.mp4 -filter_complex "
  [0:v]trim=0:40,setpts=PTS-STARTPTS[a];
  [0:v]trim=40:400,setpts=(PTS-STARTPTS)/8,drawtext=text='sped up 8x':x=w-tw-48:y=48:fontsize=26:fontcolor=white:box=1:boxcolor=0x0E7490:boxborderw=10[b];
  [0:v]trim=400,setpts=PTS-STARTPTS[c];
  [a][b][c]concat=n=3:v=1:a=0[v]" -map "[v]" -an docs/demo/agent-real.mp4
```

If the header shows an account email, organisation or plan, cover it for the
whole clip with `drawbox=x=...:y=...:w=...:h=...:color=0x1E1E2E:t=fill` in
the same filter. Then check every frame, at 1 frame per second, for names,
emails, organisations, host addresses, keys and tokens:

```bash
ffmpeg -v error -i docs/demo/agent-real.mp4 -vf "fps=1,scale=600:-1,tile=6x6" sheet-%02d.png
```

## Site media

```bash
bash docs/demo/site-media.sh agent-real
```

writes `site/public/demo/agent-real.{webm,mp4,jpg}`. In
`site/src/data/recordings.json`, replace `agent-real`'s commands with up to
five the agent really ran (as it typed them), mention the speed-up factor in
the caption, and set `"media": true`.
