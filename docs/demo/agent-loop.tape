# The agent loop, as the user `agent` without root: a VM with a TTL, the
# project's tests in it, then delete. -f because VHS types into a terminal,
# where dcvm would ask questions; an agent without one needs no -f.
# Real time. The waits for SSH and for first-boot setup (installing make,
# which Ubuntu's cloud image lacks) are cut, and the tape says so on screen.
Output docs/demo/agent-loop.gif
Output docs/demo/agent-loop.mp4
Source docs/demo/_style.tape
Hide
Env DEMO_USER "agent"
Source docs/demo/_login-user.tape

Type "dcvm create vm1 -f -k make --ttl 2h --wait --json | jq"
Sleep 600ms
Enter
Sleep 4s
Hide
Wait+Line@15m /lab\$\s*$/
Show
Sleep 6s
Type "# the wait for SSH on first boot is cut"
Sleep 400ms
Enter
Sleep 1s

Type "dcvm wait vm1"
Sleep 400ms
Enter
Sleep 2s
Hide
Wait+Line@15m /lab\$\s*$/
Show
Sleep 3s
Type "# the wait for first-boot setup (installing make) is cut"
Sleep 400ms
Enter
Sleep 1s

Type "dcvm cp ./project vm1:/home/ubuntu/project"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 1s
Type "dcvm exec vm1 -- 'cd project && make test'"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 3s
Type "echo $?"
Sleep 400ms
Enter
Sleep 2s
Type "dcvm delete vm1 --yes"
Sleep 400ms
Enter
Wait+Line@2m /lab\$\s*$/
Sleep 7s
