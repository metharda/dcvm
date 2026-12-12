#!/usr/bin/env bash
dcvm create t1 --ttl 1h --wait --json
dcvm exec t1 -- uname -a
status=$?
dcvm delete t1 --yes --json
exit "$status"
