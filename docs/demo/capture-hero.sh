#!/usr/bin/env bash
# Captures the landing page's hero session from a real run. Run it as the
# user `agent` on the recording host after `prepare.sh agent-loop` (as root):
# it runs the agent loop without a terminal, as an agent does, records each
# command's output (stdout and stderr, as a terminal shows them) and timing,
# and prints site/src/data/hero-session.json on stdout. The longest silence
# of create and wait becomes a "waiting for ... (<n> s, shortened)" line.
# Nothing is printed unless every step ran and passed, and the VM password
# (DCVM_PASSWORD, ~/.demo-pass or /root/.demo-pass) is nowhere in the capture.
#   capture-hero.sh > hero-session.json
#   capture-hero.sh --build <folder>   print the JSON of a capture already made
set -euo pipefail

steps=(
  "dcvm create vm1 -k make --ttl 2h --wait --json | jq"
  "dcvm wait vm1"
  "dcvm cp ./project vm1:/home/ubuntu/project"
  "dcvm exec vm1 -- 'cd project && make test'"
  'echo $?'
  "dcvm delete vm1 --yes"
)

usec() { echo "${EPOCHREALTIME/[.,]/}"; }

stamp() {
  local start=$1 line
  while IFS= read -r line || [ -n "$line" ]; do
    printf '%s\t%s\n' "$(($(usec) - start))" "$line"
  done
}

build() {
  python3 -I - "$1" "${steps[@]}" <<'EOF'
import json, os, re, sys

folder, expected = sys.argv[1], sys.argv[2:]
labels = {"dcvm create ": "waiting for SSH", "dcvm wait ": "waiting for first-boot setup"}
escape = re.compile(r"\x1b(\[[0-?]*[ -/]*[@-~]|\][^\x07]*\x07|[@-_])")


def read(name):
    with open(os.path.join(folder, name), encoding="utf-8", newline="") as f:
        return f.read()


def clean(text):
    return escape.sub("", text).rstrip("\r").split("\r")[-1].rstrip()


passwords = {os.environ.get("DCVM_PASSWORD", "").strip()}
for path in (os.path.expanduser("~/.demo-pass"), "/root/.demo-pass"):
    try:
        with open(path, encoding="utf-8") as f:
            passwords.add(f.read().strip())
    except OSError:
        pass
passwords.discard("")
if not passwords:
    sys.exit("capture-hero.sh: no VM password to check the capture against; set DCVM_PASSWORD")
for name in sorted(os.listdir(folder)):
    with open(os.path.join(folder, name), "rb") as f:
        raw = f.read()
    if any(p.encode() in raw for p in passwords):
        sys.exit("capture-hero.sh: the VM password shows in the capture (%s); nothing printed" % name)

user = read("user").strip()
cmds = []
while os.path.exists(os.path.join(folder, "%d.cmd" % len(cmds))):
    cmds.append(read("%d.cmd" % len(cmds)).rstrip("\n"))
if cmds != expected:
    sys.exit("capture-hero.sh: the capture has steps %s, not %s; nothing printed" % (cmds, expected))
steps, i = [], 0
while os.path.exists(os.path.join(folder, "%d.cmd" % i)):
    cmd = read("%d.cmd" % i).rstrip("\n")
    rc = read("%d.rc" % i).strip()
    if rc != "0":
        sys.exit("capture-hero.sh: step %d (%s) exited %s; nothing printed" % (i, cmd, rc))
    rows = [line.split("\t", 1) for line in read("%d.out" % i).split("\n") if line]
    times = [int(t) / 1e6 for t, _ in rows]
    out = [clean(text) for _, text in rows]
    marks = [0.0] + times + [int(read("%d.end" % i)) / 1e6]
    gap, at = max((marks[k + 1] - marks[k], k) for k in range(len(marks) - 1))
    label = next((v for k, v in labels.items() if cmd.startswith(k)), None)
    if label and gap >= 5:
        steps.append({"cmd": cmd, "out": out[:at]})
        steps.append({"wait": "%s (%d s, shortened)" % (label, round(gap)), "out": out[at:]})
    else:
        steps.append({"cmd": cmd, "out": out})
    i += 1
session = {"placeholder": False, "title": user + "@lab", "prompt": user + "@lab$ ", "steps": steps}
text = json.dumps(session, indent=2, ensure_ascii=False)
if any(p in text for p in passwords):
    sys.exit("capture-hero.sh: the VM password shows in the session; nothing printed")
print(text)
EOF
}

if [ "${1:-}" = --build ]; then
  build "${2:?usage: capture-hero.sh --build <folder>}"
  exit
fi

cd ~
[ -d project ] || {
  echo "capture-hero.sh: no ~/project; run prepare.sh agent-loop as root first" >&2
  exit 1
}
command -v jq >/dev/null || {
  echo "capture-hero.sh: jq not found; prepare.sh agent-loop installs it" >&2
  exit 1
}
if dcvm info vm1 >/dev/null 2>&1; then
  echo "capture-hero.sh: vm1 exists; delete it first (dcvm delete vm1 --yes)" >&2
  exit 1
fi
export DCVM_PASSWORD=${DCVM_PASSWORD:-$(cat ~/.demo-pass)}
dir=$(mktemp -d)
id -un >"$dir/user"

rc=0
for i in "${!steps[@]}"; do
  cmd=${steps[i]}
  echo "capture-hero.sh: $cmd" >&2
  printf '%s\n' "$cmd" >"$dir/$i.cmd"
  start=$(usec)
  if [ "$cmd" = 'echo $?' ]; then
    # The shell's own answer: the status of the step before.
    printf '0\t%s\n' "$rc" >"$dir/$i.out"
    echo 0 >"$dir/$i.rc"
  else
    { bash -o pipefail -c "$cmd" </dev/null 2>&1 && echo 0 >"$dir/$i.rc" || echo "$?" >"$dir/$i.rc"; } | stamp "$start" >"$dir/$i.out"
  fi
  echo "$(($(usec) - start))" >"$dir/$i.end"
  rc=$(cat "$dir/$i.rc")
  [ "$rc" = 0 ] || {
    echo "capture-hero.sh: '$cmd' exited $rc; the capture is in $dir (vm1 may be left: dcvm delete vm1 --yes)" >&2
    exit 1
  }
done
build "$dir" || {
  echo "capture-hero.sh: the capture is in $dir" >&2
  exit 1
}
rm -rf "$dir"
