#!/bin/sh
. ./slug.sh
pass=0 fail=0
check() {
  got=$(slug "$2")
  if [ "$got" = "$3" ]; then
    pass=$((pass + 1))
    echo "ok   $1"
  else
    fail=$((fail + 1))
    echo "FAIL $1: got '$got', want '$3'"
  fi
}
check "lowercases" "Hello World" "hello-world"
check "drops punctuation" "dcvm 1.0: out now!" "dcvm-1-0-out-now"
check "trims dashes" "  -- spaced --  " "spaced"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
