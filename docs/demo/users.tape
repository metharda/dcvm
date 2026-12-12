# A classroom: root adds two students, each runs dcvm from their own account
# and sees only their own VMs, and a create over bob's quota is refused before
# anything is made. Real time, nothing cut; switching users is hidden.
Output docs/demo/users.gif
Output docs/demo/users.mp4
Source docs/demo/_style.tape
Source docs/demo/_login.tape

Type "sudo dcvm user add alice"
Sleep 400ms
Enter
Wait+Line@1m /lab#\s*$/
Sleep 2s
Type "sudo dcvm user add bob"
Sleep 400ms
Enter
Wait+Line@1m /lab#\s*$/
Sleep 2s
Type "cat /etc/dcvm/limits.conf"
Sleep 400ms
Enter
Sleep 6s

Hide
Type "su - alice"
Enter
Sleep 2s
Type `export PS1="$USER@lab\$ " LANG=${LANG:-C.UTF-8} DCVM_PASSWORD=$(cat ~/.demo-pass); clear`
Enter
Wait+Line /lab\$\s*$/
Show

Type "dcvm create lab1 -f"
Sleep 400ms
Enter
Wait+Line@5m /lab\$\s*$/
Sleep 4s
Type "dcvm list"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 5s

Hide
Type "exit"
Enter
Sleep 1s
Type "su - bob"
Enter
Sleep 2s
Type `export PS1="$USER@lab\$ " LANG=${LANG:-C.UTF-8} DCVM_PASSWORD=$(cat ~/.demo-pass); clear`
Enter
Wait+Line /lab\$\s*$/
Show

Type "dcvm list"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 3s
Type "dcvm create lab2 -f"
Sleep 400ms
Enter
Wait+Line@1m /lab\$\s*$/
Sleep 3s
Type "echo $?"
Sleep 400ms
Enter
Sleep 7s
