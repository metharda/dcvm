#!/usr/bin/env bash
cd /var/lib/libvirt/images || exit
qemu-img create -f qcow2 -F qcow2 -b noble-server-cloudimg-amd64.img t1.qcow2
printf '#cloud-config\nssh_authorized_keys: ["%s"]\n' "$(cat ~/.ssh/id_ed25519.pub)" >user-data
printf 'instance-id: t1\n' >meta-data
genisoimage -output t1-seed.iso -volid cidata -joliet -rock user-data meta-data
virt-install --name t1 --memory 2048 --vcpus 2 --import --disk t1.qcow2 --disk t1-seed.iso,device=cdrom --os-variant ubuntu24.04 --network network=default --graphics none --noautoconsole
until ip=$(virsh domifaddr t1 --source lease | awk '/ipv4/ {sub("/.*", "", $4); print $4}') && [ -n "$ip" ] && ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "ubuntu@$ip" true; do sleep 1; done
ssh "ubuntu@$ip" uname -a
status=$?
virsh destroy t1
virsh undefine t1 --nvram
rm -f t1.qcow2 t1-seed.iso user-data meta-data
exit "$status"
