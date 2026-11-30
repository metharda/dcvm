# Roadmap to 1.0.0

dcvm 1.0 is a promise: scripts and agents built on dcvm keep working through
1.x. The work below makes that contract explicit and versioned, adds the two
lifecycle features agents need, closes the boundary between users on the shared
network, and tests every supported host. Progress is tracked in the
[v1.0.0 milestone](https://github.com/metharda/dcvm/milestone/1).

## 1. The contract

What 1.x will not break, and how a client knows which contract it's talking to.

- [#202](https://github.com/metharda/dcvm/issues/202) The compatibility promise: commands, flags, `--json` fields, exit codes, config keys, on-disk layout, socket protocol
- [#203](https://github.com/metharda/dcvm/issues/203) `"api": 1` in every JSON output, `dcvm version --json`
- [#204](https://github.com/metharda/dcvm/issues/204) Socket protocol handshake and fixed JSON error codes
- [#205](https://github.com/metharda/dcvm/issues/205) What dcvm will not become

## 2. Lifecycle for scripts and agents

- [#206](https://github.com/metharda/dcvm/issues/206) `dcvm ttl <vm> <duration>` renews a VM's TTL
- [#207](https://github.com/metharda/dcvm/issues/207) Retrying `create` or `delete` is safe

## 3. Isolation between users

- [#208](https://github.com/metharda/dcvm/issues/208) VMs of different users can't reach or spoof each other on the shared bridge

## 4. Known gaps

- [#209](https://github.com/metharda/dcvm/issues/209) Admin `backup import` without a new name takes no per-VM lock
- [#210](https://github.com/metharda/dcvm/issues/210) A staged ISO's quota charge is dropped on a later restore
- [#211](https://github.com/metharda/dcvm/issues/211) The cloud-init seed stays readable if SSH never answers
- [#212](https://github.com/metharda/dcvm/issues/212) Two concurrent creates can claim the same new `--ip`

## 5. Before the tag

- [#213](https://github.com/metharda/dcvm/issues/213) Upgrade from 0.9.10-0.9.13, and revert, tested live
- [#214](https://github.com/metharda/dcvm/issues/214) Every supported host distro tested live: Ubuntu 20.04/22.04/24.04, Debian 11/12/13, Arch Linux, Fedora
- [#215](https://github.com/metharda/dcvm/issues/215) Audit and live swarm test of the release candidate
- [#216](https://github.com/metharda/dcvm/issues/216) Contributing rules, docs pass, branch cleanup

## After 1.0

Planned for 1.x, additive only: an ownership-checked SSH relay, host keys
known before first boot (`dcvm known-hosts`), an MCP server for agents,
`dcvm wait --ready`, per-VM resource limits and egress control. See the
research notes in `reports/` for the reasoning.
