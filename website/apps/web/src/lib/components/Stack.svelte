<!-- SPDX-License-Identifier: Apache-2.0 -->
<script lang="ts">
	/* The three layers of a running system, drawn as stacked plates. */

	// Tiles on the userland plate: x, y, width, height.
	const tiles = [
		[5, 5, 92, 68],
		[107, 5, 54, 68],
		[5, 83, 50, 78],
		[65, 83, 96, 78]
	];
	// Traces around the four sides of the chip.
	const pins = Array.from({ length: 20 }, (_, i) => 34 + i * 6)
		.map((p) => `M${p} 8v22M${p} 153v22M8 ${p}h22M153 ${p}h22`)
		.join('');
	const labels = [
		{ y: 98, title: 'Userland', lines: ['nginx, sshd', 'ps, top, id'] },
		{ y: 205, title: 'Kernel', lines: ['TCP/IP, files', 'scheduler'], accent: true },
		{ y: 312, title: 'Hardware', lines: ['ARM VM', 'or QEMU'] }
	];
</script>

{#snippet plate(y: number, depth: number)}
	<path transform="translate(213 {y})" class="edge" d="M-183 0v{depth}l183 86 183-86V0L0 86ZM0 86v{depth}" />
{/snippet}

<svg viewBox="0 0 616 422" role="img" aria-label="Swift userland at EL0 above the Embedded Swift kernel at EL1 and ARM hardware">
	<defs>
		<pattern id="stack-lines" width="5" height="5" patternUnits="userSpaceOnUse"><path d="M0 0V5" stroke="var(--accent)" stroke-width="1.6" /></pattern>
		<pattern id="stack-hatch" width="4" height="4" patternUnits="userSpaceOnUse"><path d="M0 0H4" stroke="var(--text-dim)" stroke-width="2" /></pattern>
	</defs>
	<g stroke="var(--text-muted)" stroke-linejoin="round" fill="none">
		<path class="guide" d="M30 98V312M396 98V312M213 12V226" />

		{@render plate(312, 14)}
		<g class="face" transform="translate(213 312) matrix(1 .47 -1 .47 0 -86)">
			<rect width="183" height="183" />
			<path d={pins} stroke="var(--text-dim)" />
			<path class="edge" d="M30 30h123v123l-9 9h-123v-123Z" />
			<rect x="21" y="21" width="123" height="123" />
			<path d="M144 144l9 9" />
			<rect x="30" y="30" width="105" height="105" fill="url(#stack-hatch)" />
		</g>

		<g stroke="var(--accent)" stroke-width="1.4">
			{@render plate(205, 11)}
			<g class="face" transform="translate(213 205) matrix(1 .47 -1 .47 0 -86)">
				<rect width="183" height="183" />
				<rect width="183" height="183" fill="var(--accent-tint)" />
				<rect width="183" height="183" fill="url(#stack-lines)" stroke="none" />
			</g>
			<path d="M30 205v11l183 86 183-86v-11l-183 86Z" fill="var(--accent-tint-strong)" />
		</g>

		{@render plate(98, 10)}
		<g class="face" transform="translate(213 98) matrix(1 .47 -1 .47 0 -86)">
			<rect width="183" height="183" />
			{#each tiles as [x, y, w, h] (`${x},${y}`)}
				<path class="edge" d="M{x + 9} {y + 9}h{w}v{h}l-9 9h-{w}v-{h}Z" />
				<rect {x} {y} width={w} height={h} />
				<path d="M{x + w} {y + h}l9 9" />
			{/each}
		</g>
		<path class="guide" d="M213 194V398" />
	</g>
	{#each labels as l (l.title)}
		<g transform="translate(396 {l.y})" fill={l.accent ? 'var(--accent-text)' : 'var(--text)'}>
			<circle r="3.5" />
			<path d="M0 0h48" stroke="currentColor" />
			<text x="60" y="5">{l.title}</text>
			{#each l.lines as line, i (line)}
				<text x="60" y={27 + i * 20} class="detail">{line}</text>
			{/each}
		</g>
	{/each}
</svg>

<style>
	svg { width: 100%; font: 600 17px var(--font-mono); color: var(--text-dim); }
	.face { fill: var(--surface); }
	.edge { fill: var(--surface-3); }
	.guide { stroke: var(--text-dim); stroke-dasharray: 4 5; }
	.detail { font-size: 15px; font-weight: 400; fill: var(--text-muted); }
	@media (max-width: 740px) {
		svg { font-size: 20px; }
		.detail { font-size: 17px; }
	}
</style>
