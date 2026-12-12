# Leases, retries and errors, as the user `agent`: a VM with a 5-minute TTL,
# a retried create that makes nothing, a create that asks for something else
# (an error JSON), and the reaper deleting the VM once its TTL has ended. -f
# because VHS types into a terminal. Real time; the wait for the TTL to end
# and the reaper to run is cut, and the tape says on screen how long it was.
Output docs/demo/agent-ttl.gif
Output docs/demo/agent-ttl.mp4
Source docs/demo/_style.tape
Hide
Env DEMO_USER "agent"
Source docs/demo/_login-user.tape

Type "dcvm create vm1 -f --ttl 5m --json | jq"
Sleep 400ms
Enter
Wait+Line@5m /lab\$\s*$/
Sleep 6s
Type "dcvm ttl vm1 --json"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 3s
Type "dcvm create vm1 -f --ttl 5m --json | jq .created"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 4s
Type "dcvm create vm1 -f --ttl 10m --json | jq"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 6s

Hide
Type `t0=$SECONDS; until dcvm info vm1 --json 2>/dev/null | grep -q '"not-found"'; do sleep 10; done; clear; echo "($(( (SECONDS - t0 + 30) / 60 )) min later: vm1's TTL has ended and the reaper has deleted it; the wait is cut)"`
Enter
Wait+Line@20m /lab\$\s*$/
Show

Sleep 2s
Type "dcvm info vm1 --json | jq"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 8s
