# A real coding agent: Claude Code on a workstation gets a plain task and drives dcvm
# on node4 over SSH as the user `agent`. Not scripted past the task; recorded
# on the workstation with a local VHS, never in CI. How to record and edit it:
# docs/demo/agent-real.md. Run from the repository root.
Output docs/demo/agent-real-raw.mp4
Source docs/demo/_style.tape
Hide
Type "cd /tmp/agent-real-project && export PS1='dev$ ' && clear"
Enter
Sleep 1s
Show

Type "claude --safe-mode --setting-sources project --strict-mcp-config --permission-mode dontAsk"
Sleep 600ms
Enter
Sleep 8s
Type "Run this project's tests in a fresh Debian VM on node4 with dcvm, then clean up. Run dcvm there as ssh agent@node4 dcvm <args>, without quotes around the dcvm part."
Sleep 800ms
Enter
# Broad on purpose: a missed trigger loses the whole take, an early one only needs a longer tail.
Wait+Screen@45m /deleted/
Sleep 5m
