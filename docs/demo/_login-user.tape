# Hidden: log in to the recording host as root and become $DEMO_USER (set with
# Env in the tape), with a `<user>@lab$ ` prompt. The user's VM password comes
# from ~/.demo-pass (mode 600, written by prepare.sh) into DCVM_PASSWORD.
# $DEMO_USER is expanded here, before ssh: the host's shell doesn't have it.
Hide
Type "ssh -q -t -i /vhs/key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@$LAB_HOST su - $DEMO_USER"
Enter
Sleep 3s
Type `export PS1="$USER@lab\$ " LANG=${LANG:-C.UTF-8} DCVM_PASSWORD=$(cat ~/.demo-pass); clear`
Enter
Sleep 1s
Show
