"""dcvm agent-shell: an sshd forced command that runs only dcvm's user commands."""

import base64
import grp
import hashlib
import ipaddress
import json
import os
import pwd
import re
import shlex
import sys
import syslog

API = 1
EXIT = {"invalid-argument": 2, "denied": 77, "internal": 70}
ADMIN_GROUP = "dcvm-admin"
MAX_COMMAND = 64 * 1024
LABEL = re.compile(r"[A-Za-z0-9._@-]{1,64}\Z")
# None of these takes a host path; the list only grows in 1.x (docs/compatibility.md).
VERBS = {"help", "-h", "--help", "version", "-v", "--version", "whoami", "list", "status", "info", "ttl", "start",
         "stop", "restart", "delete", "protect", "unprotect", "share", "unshare", "fix-lock", "exec", "ssh",
         "create", "backup", "restore", "network", "template", "relay", "known-hosts", "wait", "egress"}
SUBS = {"backup": {"create", "list", "delete", "restore"}, "template": {"list", "status"}}
SECRET_OPTS = {"-p": "DCVM_PASSWORD", "--password": "DCVM_PASSWORD", "-r": "DCVM_ROOT_PASSWORD",
               "--root-password": "DCVM_ROOT_PASSWORD", "--tailscale-authkey": "DCVM_TAILSCALE_AUTHKEY"}
USAGE = """dcvm agent-shell - run only dcvm's user commands sent over SSH

Usage: dcvm agent-shell [--name <label>]

An sshd forced command (ForceCommand, or command= in authorized_keys) for an
account in the dcvm group. It runs the dcvm command the client sent, such as
ssh <host> dcvm list --json, when that command is on its allowlist; nothing is
run through a shell. Root and dcvm admins are refused.

  --name <label>    Names the key or account in the log (letters, digits, . _ @ -)

Setup: https://github.com/metharda/dcvm/blob/main/docs/users.md#remote-agents-over-ssh"""


class Refused(Exception):
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code


def shown(msg):
    return re.sub("[\x00-\x1f\x7f]", "?", msg)


def fail(code, msg, json_out):
    print("error: %s" % shown(msg), file=sys.stderr, flush=True)
    if json_out:
        print(json.dumps({"api": API, "error": {"code": code, "message": shown(msg)}}, separators=(",", ":")), flush=True)
    sys.exit(EXIT[code])


def own_args(argv):
    label, i = "-", 0
    while i < len(argv):
        opt, eq, val = argv[i].partition("=")
        if argv[i] in ("-h", "--help"):
            print(USAGE)
            sys.exit(0)
        if opt != "--name":
            fail("invalid-argument", "Usage: dcvm agent-shell [--name <label>]", False)
        if not eq:
            i += 1
            val = argv[i] if i < len(argv) else ""
        if not LABEL.match(val):
            fail("invalid-argument", "--name takes 1-64 letters, digits, '.', '_', '@' or '-'", False)
        label = val
        i += 1
    return label


def privileged(pw):
    if os.getuid() == 0 or os.geteuid() == 0:
        return True
    names = set()
    for g in os.getgrouplist(pw.pw_name, pw.pw_gid):
        try:
            names.add(grp.getgrgid(g).gr_name)
        except KeyError:
            pass
    return ADMIN_GROUP in names


def words_of(raw):
    if raw is None or not raw.strip():
        raise Refused("invalid-argument", "no command: send a dcvm command, e.g. ssh <host> dcvm list")
    if len(raw) > MAX_COMMAND:
        raise Refused("invalid-argument", "the command is over 64 KiB; send long scripts on stdin: dcvm exec <vm> -- bash -s")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Refused("invalid-argument", "the command is not valid UTF-8")
    try:
        # posix=True with no punctuation_chars: quotes group words; $(...), ;, |, ~ and globs stay plain text.
        words = shlex.split(text, comments=False, posix=True)
    except ValueError:
        raise Refused("invalid-argument", "unbalanced quote in the command")
    if not words or words[0] != "dcvm":
        raise Refused("invalid-argument", "only dcvm commands run here, e.g. dcvm list (no paths, no shell)")
    return words[1:]


def not_here(what):
    raise Refused("denied", "%s is not available over agent-shell" % what)


def checked(args):
    if not args:
        return args, {}
    verb = args[0]
    before = args[:args.index("--")] if "--" in args else args
    if verb not in VERBS:
        not_here("dcvm %s" % verb)
    plain = [a for a in before[1:] if a not in ("--json", "-n", "--dry-run", "-h", "--help")]
    # A bare group with --help only shows its help.
    bare_help = not plain and any(a in ("-h", "--help") for a in before)
    if verb in SUBS and not bare_help and (plain[0] if plain else "") not in SUBS[verb]:
        not_here(" ".join(["dcvm", verb] + plain[:1]))
    if verb == "network" and not bare_help and (plain[:1] != ["ports"] or plain[1:2] not in (["add"], ["remove"], ["show"])):
        not_here(" ".join(["dcvm", verb] + plain[:2]))
    if verb in ("backup", "restore") and any(a.partition("=")[0] == "--base" for a in before):
        not_here("--base")
    secrets = {}
    if verb != "create":
        return args, secrets
    out, i = [], 1
    while i < len(args):
        a = args[i]
        opt, eq, val = a.partition("=")
        if opt in ("-o", "--os") or (a.startswith("-o") and not a.startswith("--")):
            v = val if eq else (args[i + 1] if i + 1 < len(args) else "")
            # An ISO path would be a host file opened for the VM; only the numbered cloud images.
            if opt not in ("-o", "--os") or not re.match(r"[1-9]\Z", v):
                not_here("create -o with an ISO")
        if opt not in SECRET_OPTS and a[:2] in ("-p", "-r") and len(a) > 2 and not a.startswith("--"):
            raise Refused("invalid-argument", "write %s VALUE or %s=VALUE" % (a[:2], a[:2]))
        if opt in SECRET_OPTS:
            if not eq:
                if i + 1 >= len(args) or args[i + 1].startswith("-"):
                    raise Refused("invalid-argument", "%s needs a value (or use %s=VALUE)" % (opt, opt))
                i += 1
                val = args[i]
            # In the environment, the secret stays out of every command line that ps shows.
            secrets[SECRET_OPTS[opt]] = val
        else:
            out.append(a)
        i += 1
    return [verb] + out, secrets


def client_address():
    conn = os.environ.get("SSH_CONNECTION", "").split()
    try:
        return str(ipaddress.ip_address(conn[0]))
    except (IndexError, ValueError):
        return "-"


def key_fingerprint():
    path = os.environ.get("SSH_USER_AUTH")
    if not path:
        return "-"
    try:
        with open(path, "rb") as f:
            lines = f.read(MAX_COMMAND).decode("ascii", "replace").splitlines()
    except OSError:
        return "-"
    for line in lines:
        method = line.split()
        if len(method) >= 3 and method[0] == "publickey":
            try:
                blob = base64.b64decode(method[2], validate=True)
            except ValueError:
                return "-"
            return "SHA256:" + base64.b64encode(hashlib.sha256(blob).digest()).decode().rstrip("=")
    return "-"


def log(line):
    syslog.openlog("dcvm-agent-shell", syslog.LOG_PID, syslog.LOG_AUTHPRIV)
    syslog.syslog(syslog.LOG_INFO, line)


def entry():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "dcvm")
    # Installed, ../../dcvm is the library directory itself; the command sits in /usr/local/bin.
    return path if os.path.isfile(path) else "/usr/local/bin/dcvm"


def main(argv):
    label = own_args(argv)
    raw = os.environb.get(b"SSH_ORIGINAL_COMMAND")
    json_out = raw is not None and b"--json" in raw.split()
    try:
        pw = pwd.getpwuid(os.getuid())
    except KeyError:
        fail("denied", "this account has no passwd entry", json_out)
    head = "user=%s name=%s from=%s key=%s bytes=%d" % (pw.pw_name, label, client_address(), key_fingerprint(),
                                                         len(raw or b""))
    try:
        if privileged(pw):
            raise Refused("denied", "agent-shell is for dcvm users; root and dcvm admins are refused")
        args = words_of(raw)
        before = args[:args.index("--")] if "--" in args else args
        json_out = "--json" in before
        args, secrets = checked(args)
    except Refused as e:
        log("%s decision=refused code=%s reason=%s" % (head, e.code, json.dumps(str(e))))
        fail(e.code, str(e), json_out)
    # The remote command of ssh and exec (and anything after --) stays out of the log.
    logged = args[:2] if args[:1] in (["ssh"], ["exec"]) else (args[:args.index("--")] if "--" in args else args)
    log("%s decision=allowed cmd=%s" % (head, json.dumps(" ".join(["dcvm"] + logged)[:1024])))
    env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": pw.pw_dir, "USER": pw.pw_name, "LOGNAME": pw.pw_name,
           "SHELL": pw.pw_shell or "/bin/sh", "LANG": "C.UTF-8", "TERM": "dumb", "NO_COLOR": "1",
           "DCVM_ORIGIN": "agent", "DCVM_AGENT_SHELL": "1"}
    env.update(secrets)
    path = entry()
    try:
        # execve keeps this PID, so the journal's _PID here is the pid in the dcvm audit log.
        os.execve(path, [os.fsencode(path)] + [a.encode() for a in args],
                  {k.encode(): v.encode() for k, v in env.items()})
    except OSError as e:
        fail("internal", "cannot run %s: %s" % (path, e.strerror), json_out)


if __name__ == "__main__":
    main(sys.argv[1:])
