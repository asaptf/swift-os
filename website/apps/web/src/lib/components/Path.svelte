<!-- SPDX-License-Identifier: Apache-2.0 -->
<script lang="ts">
	/* A sequence of steps on one line; `cross` marks where it changes privilege. */
	let { steps }: { steps: { name: string; text: string; cross?: boolean }[] } = $props();
</script>

<ol style="--n:{steps.length}">
	{#each steps as step (step.name)}
		<li class:cross={step.cross}><b>{step.name}</b>{step.text}</li>
	{/each}
</ol>

<style>
	ol { list-style: none; padding: 0; display: grid; grid-template-columns: repeat(var(--n), minmax(0, 1fr)); }
	li { position: relative; border-top: 2px solid var(--text-dim); padding: 1.4rem 1.4rem 0 0; font-size: 1rem; line-height: 1.5; color: var(--text-muted); }
	li::before { content: ''; position: absolute; top: -6px; left: 0; width: 10px; height: 10px; border-radius: 50%; background: var(--text); }
	b { display: block; margin-bottom: 0.4rem; font: 600 1.0625rem var(--font-mono); overflow-wrap: anywhere; }
	.cross { border-color: var(--accent); }
	.cross::before { background: var(--accent); }
	.cross b { color: var(--accent-text); }
	@media (max-width: 740px) {
		ol { display: block; }
		li { border-top: 0; border-left: 2px solid var(--text-dim); padding: 0 0 1.5rem 1.25rem; }
		li:last-child { padding-bottom: 0; }
		li::before { top: 6px; left: -6px; }
	}
</style>
