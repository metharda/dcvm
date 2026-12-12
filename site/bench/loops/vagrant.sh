#!/usr/bin/env bash
cd "$(mktemp -d)" || exit
vagrant init --minimal cloud-image/ubuntu-24.04
vagrant up --provider=libvirt
vagrant ssh -c 'uname -a'
status=$?
vagrant destroy -f
exit "$status"
