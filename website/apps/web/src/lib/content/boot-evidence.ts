// SPDX-License-Identifier: Apache-2.0
export const bootChapters = [
	{ title: 'Memory isolation', subtitle: 'A kernel of its own', start: 'swift-os M3: enabling MMU', end: 'M4.5 AS: per-process isolation OK', description: 'The kernel enables the MMU and reports per-process address-space isolation before starting userland.', guide: '/docs/architecture' },
	{ title: 'Verified storage', subtitle: 'Trust before execution', start: '[0] [I] disk: M11b OK:', end: 'D2 OK: data sync path ready', description: 'The base image passes Ed25519 signature verification. A separate writable datafs volume mounts at /data and initializes its flush path.', guide: '/docs/base-image' },
	{ title: 'Network comes up', subtitle: 'From a NIC to an IP', start: 'net-dhcp OK:', end: 'net-a OK: ICMP echo reply', description: 'DHCP supplies an address, gateway, and DNS server. The stack then receives an ICMP echo reply from the QEMU gateway.', guide: '/docs/networking-guide' },
	{ title: 'Native Swift tools', subtitle: 'From boot to userland', start: '# id', end: '# date', description: 'The session runs id and ps from disk. Identity includes a principal and capability mask; the process list shows init, SSH, cron, and the shell.', guide: '/docs/user-guide' }
];

export function excerpt(transcript: string, chapter: { start: string; end: string }) {
	const lines = transcript.trimEnd().split('\n');
	const start = lines.findIndex((line) => line.startsWith(chapter.start));
	const end = lines.findIndex((line, i) => i >= start && line.startsWith(chapter.end));
	if (start < 0 || end < start) return [];
	return lines.slice(start, end + 1).map((text, i) => ({ text, number: start + i + 1 }));
}
