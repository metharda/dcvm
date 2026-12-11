export const manifest = [
  { src: 'docs/installation.md', slug: 'installation', group: 'Start', order: 1, label: 'Installation' },
  { src: 'docs/usage.md', slug: 'usage', group: 'Start', order: 2, label: 'Usage' },
  { src: 'docs/examples/basic-vm-creation.md', slug: 'examples/basic-vm-creation', group: 'Start', subgroup: 'Examples', order: 3 },
  { src: 'docs/examples/advanced-networking.md', slug: 'examples/advanced-networking', group: 'Start', subgroup: 'Examples', order: 4 },
  { src: 'docs/networking.md', slug: 'networking', group: 'Guides', order: 5, label: 'Networking' },
  { src: 'docs/backups.md', slug: 'backups', group: 'Guides', order: 6, label: 'Backups' },
  { src: 'docs/base-images.md', slug: 'base-images', group: 'Guides', order: 7 },
  { src: 'docs/users.md', slug: 'users', group: 'Guides', order: 8, label: 'Users and agents' },
  { src: 'lib/agents.md', slug: 'agent-guide', group: 'Guides', order: 9, label: 'Agent guide' },
  { src: 'docs/doctor.md', slug: 'doctor', group: 'Guides', order: 10 },
  { src: 'docs/operations.md', slug: 'operations', group: 'Guides', order: 11 },
  { src: 'docs/compatibility.md', slug: 'compatibility', group: 'Reference', order: 12 },
  { src: 'docs/security.md', slug: 'security', group: 'Reference', order: 13 },
  { src: 'docs/architecture.md', slug: 'architecture', group: 'Reference', order: 14 },
  { src: 'docs/non-goals.md', slug: 'non-goals', group: 'Reference', order: 15, label: 'Non-goals' },
  { src: 'docs/development.md', slug: 'development', group: 'Project', order: 16 },
];

export const external = [
  { label: 'Changelog', link: 'https://github.com/metharda/dcvm/blob/main/CHANGELOG.md', group: 'Project' },
  { label: 'Contributing', link: 'https://github.com/metharda/dcvm/blob/main/CONTRIBUTING.md', group: 'Project' },
];
