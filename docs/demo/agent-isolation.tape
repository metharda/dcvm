# Isolation between owners: agent's VM can't reach alice's VM, not even by
# ping, until alice shares it. Real time, nothing cut; the prompt shows who
# runs each command, and switching users is hidden.
Output docs/demo/agent-isolation.gif
Output docs/demo/agent-isolation.mp4
Source docs/demo/_style.tape
Hide
Env DEMO_USER "agent"
Source docs/demo/_login-user.tape

Type "dcvm list"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 3s
Type "dcvm exec vm1 -- ping -c 2 10.10.10.60"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 5s

Hide
Type "exit"
Enter
Sleep 1s
Type "ssh -q -t -i /vhs/key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@$LAB_HOST su - alice"
Enter
Sleep 3s
Type `export PS1="$USER@lab\$ " LANG=${LANG:-C.UTF-8}; clear`
Enter
Wait+Line /lab\$\s*$/
Show

Type "dcvm list"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 3s
Type "dcvm share lab"
Sleep 400ms
Enter
Wait+Line@15m /lab\$\s*$/
Sleep 5s

Hide
Type "exit"
Enter
Sleep 1s
Type "ssh -q -t -i /vhs/key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@$LAB_HOST su - agent"
Enter
Sleep 3s
Type `export PS1="$USER@lab\$ " LANG=${LANG:-C.UTF-8}; clear`
Enter
Wait+Line /lab\$\s*$/
Show

Type "dcvm exec vm1 -- ping -c 2 10.10.10.60"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 7s
