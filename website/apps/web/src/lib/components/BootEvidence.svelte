<!-- SPDX-License-Identifier: Apache-2.0 -->
<script lang="ts">
	import transcript from '../../../../../../docs/assets/boot.log?raw';
	import { bootChapters, excerpt } from '$lib/content/boot-evidence';
	import { logHTML } from '$lib/terminal';
	import Icon from './Icon.svelte';
	import Tabs from './Tabs.svelte';

	let query = $state('');
	const all = transcript.trimEnd().split('\n').map((text, i) => ({ text, number: i + 1 }));
	const matches = (lines: typeof all) =>
		lines.filter((line) => line.text.toLowerCase().includes(query.trim().toLowerCase()));

	const tabs = [
		...bootChapters.map((c, i) => ({ key: `boot-${i}`, label: c.title })),
		{ key: 'boot-all', label: `Full log (${all.length} lines)` }
	];
</script>

<section>
	<div class="split-head">
		<h2>A recorded boot</h2>
		<p>
			The serial output of swift-os starting in QEMU with one CPU, captured on 13 August 2026. Pick a part of the boot
			or filter the lines. The numbers match the source file.
		</p>
	</div>

	<label>Filter lines <input type="search" bind:value={query} placeholder="MMU, ed25519, DHCP" /></label>

	<Tabs {tabs} ariaLabel="Parts of the boot">
		{#snippet panel(key)}
			{@const chapter = bootChapters[tabs.findIndex((t) => t.key === key)]}
			{@const lines = matches(chapter ? excerpt(transcript, chapter) : all)}
			{#if chapter}
				<p class="about">{chapter.description} <a class="link" href={chapter.guide}>Read the guide</a></p>
			{/if}
			<p class="about" role="status">{lines.length} {lines.length === 1 ? 'line' : 'lines'}</p>
			<div class="code">
				<!-- svelte-ignore a11y_no_noninteractive_tabindex (Keyboard users need to scroll the log.) -->
				<pre tabindex="0" role="region" aria-label="Recorded serial output">{#each lines as line (line.number)}<span class="log-line" data-n={line.number}>{@html logHTML(line.text) || ' '}</span>{:else}No matching lines.{/each}</pre>
			</div>
		{/snippet}
	</Tabs>

	<a class="more" href="https://github.com/asaptf/swift-os/blob/main/docs/assets/boot.log">Source file <Icon name="external" /></a>
</section>

<style>
	label { display: block; margin: 2.2rem 0 1.4rem; font-size: 0.9375rem; font-weight: 500; }
	input { display: block; width: min(100%, 24rem); margin-top: 0.4rem; padding: 0.6rem 0.75rem; font: inherit; font-weight: 400; color: var(--text); background: var(--surface); border: 1px solid var(--border-strong); border-radius: var(--r-sm); }
	.about { margin-top: 1rem; font-size: 1rem; color: var(--text-muted); max-width: 72ch; }
	.about + .about { margin-top: 0.4rem; }
	.code { margin-top: 1rem; }
	pre { max-height: 26rem; overflow-y: auto; }
	.more { margin-top: 1.5rem; }
</style>
