#!/usr/bin/env bash
multipass launch 24.04 --name t1
multipass exec t1 -- uname -a
status=$?
multipass delete --purge t1
exit "$status"
