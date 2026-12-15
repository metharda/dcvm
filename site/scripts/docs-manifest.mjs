export const manifest = [
  {
    src: 'docs/installation.md',
    slug: 'installation',
    group: 'Start',
    order: 1,
    label: 'Installation',
    seoTitle: 'Install dcvm on Linux (Ubuntu, Debian, Fedora, Arch) | dcvm',
    description:
      'Install dcvm on Ubuntu, Debian, Fedora, Arch, or Kali Linux with KVM, libvirt, and QEMU. Review-first setup, prerequisites, and post-install checks.',
  },
  {
    src: 'docs/usage.md',
    slug: 'usage',
    group: 'Start',
    order: 2,
    label: 'Usage',
    seoTitle: 'CLI Usage & Command Reference for Linux VMs | dcvm',
    description:
      'Complete dcvm CLI reference: create, list, ssh, exec, cp, wait, share, TTL auto-cleanup, static IPs, custom ISOs, and JSON output for Linux KVM VMs.',
  },
  {
    src: 'docs/examples/basic-vm-creation.md',
    slug: 'examples/basic-vm-creation',
    group: 'Start',
    subgroup: 'Examples',
    order: 3,
    seoTitle: 'Basic KVM VM Creation Examples with cloud-init | dcvm',
    description:
      'Step-by-step dcvm create examples: Ubuntu, Debian, Arch, Fedora, and Kali VMs with static IPs, SSH keys, packages, TTLs, and headless force mode.',
  },
  {
    src: 'docs/examples/advanced-networking.md',
    slug: 'examples/advanced-networking',
    group: 'Start',
    subgroup: 'Examples',
    order: 4,
    seoTitle: 'Advanced Networking & Port Forwarding Examples | dcvm',
    description:
      'Practical dcvm networking examples: host port forwarding for SSH and HTTP, multi-VM labs, shared services, egress limits, and DHCP lease management.',
  },
  {
    src: 'docs/networking.md',
    slug: 'networking',
    group: 'Guides',
    order: 5,
    label: 'Networking',
    seoTitle: 'KVM Networking, Port Forwarding & VM Isolation | dcvm',
    description:
      'Configure dcvm libvirt NAT networking, static IPs, SSH/HTTP port forwards, nwfilter VM isolation, lan/nfs rules, IPv4 egress filtering, and VNC.',
  },
  {
    src: 'docs/backups.md',
    slug: 'backups',
    group: 'Guides',
    order: 6,
    label: 'Backups',
    seoTitle: 'VM Backup, Restore & Portable qcow2 Export | dcvm',
    description:
      'Back up, restore, and export KVM/libvirt VMs in dcvm with qcow2 overlays, automatic SSH key scrubbing, safe untrusted archive validation, and cloning.',
  },
  {
    src: 'docs/base-images.md',
    slug: 'base-images',
    group: 'Guides',
    order: 7,
    seoTitle: 'Linux Cloud Base Images & qcow2 Overlays | dcvm',
    description:
      'How dcvm downloads, verifies, and caches official cloud images for Ubuntu, Debian, Arch, Fedora, and Kali, and backs VM disks with qcow2 overlays.',
  },
  {
    src: 'docs/users.md',
    slug: 'users',
    group: 'Guides',
    order: 8,
    label: 'Users and agents',
    seoTitle: 'Multi-User & AI Agent Linux VMs Without Root | dcvm',
    description:
      'Give developers and AI agents Linux KVM VMs without sudo: rootless dcvm group permissions, per-user quotas, ownership isolation, and limits.conf.',
  },
  {
    src: 'lib/agents.md',
    slug: 'agent-guide',
    group: 'Guides',
    order: 9,
    label: 'Agent guide',
    seoTitle: 'AI Agent Guide: Sandboxed Linux VMs via CLI & JSON | dcvm',
    description:
      'Run sandboxed KVM Linux VMs for AI coding agents without root: idempotent create --ttl --wait --json, dcvm exec, dcvm cp, and stable 1.x exit codes.',
  },
  {
    src: 'docs/doctor.md',
    slug: 'doctor',
    group: 'Guides',
    order: 10,
    seoTitle: 'dcvm doctor: Health Checks & Auto-Repair | dcvm',
    description:
      'Diagnose and repair KVM, libvirt, dnsmasq, nftables, firewall, and disk permission issues on a dcvm host using dcvm doctor and dcvm doctor --fix.',
  },
  {
    src: 'docs/operations.md',
    slug: 'operations',
    group: 'Guides',
    order: 11,
    seoTitle: 'Host Operations, Updates & Troubleshooting | dcvm',
    description:
      'Operate a dcvm KVM host day to day: self-update with rollback, host config, systemd boot services, TTL reaper, log locations, and troubleshooting.',
  },
  {
    src: 'docs/compatibility.md',
    slug: 'compatibility',
    group: 'Reference',
    order: 12,
    seoTitle: '1.x Stability, JSON Schemas & Exit Codes | dcvm',
    description:
      'The dcvm 1.x stability contract for scripts and agents: guaranteed CLI flags, --json response schemas, idempotent retries, and documented exit codes.',
  },
  {
    src: 'docs/security.md',
    slug: 'security',
    group: 'Reference',
    order: 13,
    seoTitle: 'Security Model & Multi-User VM Isolation | dcvm',
    description:
      'dcvm security architecture: threat model, hashed cloud-init passwords, non-root isolation, libvirt nwfilter bridge isolation, egress limits, and hardening.',
  },
  {
    src: 'docs/architecture.md',
    slug: 'architecture',
    group: 'Reference',
    order: 14,
    seoTitle: 'Architecture: How dcvm Drives KVM & libvirt | dcvm',
    description:
      'Inside dcvm: daemonless Bash architecture over KVM/QEMU and libvirt, cloud-init seed scrubbing, qcow2 overlays, Unix socket auth, and nftables filters.',
  },
  {
    src: 'site/content/compare.md',
    slug: 'compare',
    group: 'Reference',
    order: 15,
    label: 'Compare tools',
    seoTitle: 'dcvm vs Multipass, Vagrant, virt-install & Docker | dcvm',
    description:
      'Measured KVM VM benchmarks and feature comparison: dcvm vs Multipass, Vagrant (vagrant-libvirt), virt-install, Docker containers, and Firecracker.',
  },
  {
    src: 'docs/non-goals.md',
    slug: 'non-goals',
    group: 'Reference',
    order: 16,
    label: 'Non-goals',
    seoTitle: 'Scope & Non-Goals: What dcvm Will Not Become | dcvm',
    description:
      'What dcvm intentionally leaves out of 1.x—clustering, GUIs, OAuth APIs, and custom network stacks—to stay a small, secure single-host KVM VM manager.',
  },
  {
    src: 'docs/development.md',
    slug: 'development',
    group: 'Project',
    order: 17,
    seoTitle: 'Development, Testing & Benchmark Suite | dcvm',
    description:
      'Contribute to dcvm: repository layout, running the test suite, updating the Astro documentation site, re-recording demos, and running VM benchmarks.',
  },
];

export const external = [
  { label: 'Changelog', link: 'https://github.com/metharda/dcvm/blob/main/CHANGELOG.md', group: 'Project' },
  { label: 'Contributing', link: 'https://github.com/metharda/dcvm/blob/main/CONTRIBUTING.md', group: 'Project' },
];
