# A real coding agent: Claude Code on a Mac gets a plain task and drives dcvm
# on node4 over SSH as the user `agent`. Not scripted past the task; recorded
# on the Mac with Homebrew's VHS, never in CI. How to record and edit it:
# docs/demo/agent-real.md. Run from the repository root.
Output docs/demo/agent-real-raw.mp4
Source docs/demo/_style.tape
Hide
Type "cd /tmp/agent-real-project && export PS1='mac$ ' && clear"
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
# dcvm's own delete output (text or --json), not the agent's prose.
Wait+Screen@45m /(✓|\+) [A-Za-z0-9_-]+ deleted|"deleted": ?true/
Sleep 2m
