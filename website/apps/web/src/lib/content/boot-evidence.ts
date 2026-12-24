// SPDX-License-Identifier: Apache-2.0
export const bootChapters = [
	{ title: 'Memory isolation', start: 'swift-os M3: enabling MMU', end: 'M4.5 AS: per-process isolation OK', description: 'The kernel enables the MMU and reports per-process address-space isolation before starting userland.', guide: '/docs/architecture' },
	{ title: 'Verified storage', start: '[0] [I] disk: M11b OK:', end: 'D2 OK: data sync path ready', description: 'The base image passes Ed25519 signature verification. A separate writable datafs volume mounts at /data and initializes its flush path.', guide: '/docs/base-image' },
	{ title: 'Network comes up', start: 'net-dhcp OK:', end: 'net-a OK: ICMP echo reply', description: 'DHCP supplies an address, gateway, and DNS server. The stack then receives an ICMP echo reply from the QEMU gateway.', guide: '/docs/networking-guide' },
	{ title: 'Native Swift tools', start: '# id', end: '# date', description: 'The session runs id and ps from disk. Identity includes a principal and capability mask; the process list shows init, SSH, cron, and the shell.', guide: '/docs/user-guide' }
];

export function excerpt(transcript: string, chapter: { start: string; end: string }) {
	const lines = transcript.trimEnd().split('\n');
	const start = lines.findIndex((line) => line.startsWith(chapter.start));
	const end = lines.findIndex((line, i) => i >= start && line.startsWith(chapter.end));
	if (start < 0 || end < start) return [];
	return lines.slice(start, end + 1).map((text, i) => ({ text, number: start + i + 1 }));
}

/* Start of each line shown on the home page, in the order they appear. */
export const homeLog = [
	'Hello from Swift kernel',
	'swift-os M0:',
	'M9 OK:',
	'M3 OK:',
	'M4.5 AS:',
	'[0] [I] smp: S1 CPU online',
	'[0] [I] vfs: base image signature verified',
	'D1 OK:',
	'net-a OK:',
	'swift-os M12c:',
	'swos-init: started sshd',
	'Welcome to swift-os',
	'M12c: shell ready',
	'# id',
	'principal='
];

/** The lines of a transcript that start with each prefix, with their real numbers. */
export function pick(transcript: string, prefixes: string[]) {
	const lines = transcript.trimEnd().split('\n');
	return prefixes.map((prefix) => {
		const i = lines.findIndex((line) => line.startsWith(prefix));
		if (i < 0) throw new Error(`boot.log has no line starting with "${prefix}"`);
		return { text: lines[i], number: i + 1 };
	});
}
