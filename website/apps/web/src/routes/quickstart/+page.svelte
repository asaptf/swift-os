<script lang="ts">
	import Callout from '$lib/components/Callout.svelte';
	import CodeBlock from '$lib/components/CodeBlock.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import PrevNext from '$lib/components/PrevNext.svelte';
	import Seo from '$lib/components/Seo.svelte';
	import Tabs from '$lib/components/Tabs.svelte';

	let { data } = $props();
	const qs = $derived(data.quickstart);
</script>

<Seo
	title="Quickstart — run swift-os locally"
	description="Build swift-os from source and boot it in QEMU on macOS or Linux, step by step."
/>

<main id="main" class="wrap page page-narrow">
	<header>
		<h1>{qs.heading}</h1>
		<p class="lead">{@html qs.leadHtml}</p>
	</header>

	<div class="need"><Callout html={qs.needHtml} /></div>

	<Tabs tabs={qs.tracks.map(({ key, label }) => ({ key, label }))} ariaLabel="Choose a setup">
		{#snippet panel(key)}
			{@const track = qs.tracks.find((t) => t.key === key)}
			{#if track?.steps}
				<ol>
					{#each track.steps as step (step.title)}
						<li>
							<h2>{step.title}</h2>
							{#if step.bodyHtml}<p class="muted">{@html step.bodyHtml}</p>{/if}
							{#if step.command}<CodeBlock title={step.commandTitle} code={step.command} />{/if}
							{#if step.expected}
								<p class="muted">You should see something like this:</p>
								<CodeBlock title={step.expectedTitle} code={step.expected} copyable={false} />
							{/if}
							{#if step.callout}<Callout type={step.callout.type} html={step.callout.html} />{/if}
						</li>
					{/each}
				</ol>
				{#if track.footWarnHtml}<Callout type="warn" html={track.footWarnHtml} />{/if}
			{:else if track}
				<div class="simple">
					{#if track.calloutType}
						<Callout type={track.calloutType} html={track.noteHtml ?? ''} />
					{:else if track.noteHtml}
						<p class="muted">{@html track.noteHtml}</p>
					{/if}
					{#if track.command}<CodeBlock title={track.commandTitle} code={track.command} />{/if}
				</div>
			{/if}
		{/snippet}
	</Tabs>

	<PrevNext prev={{ href: '/try', label: 'Try it in your browser' }} next={{ href: '/docs', label: 'Read the documentation' }} />
</main>

<Footer />

<style>
	.need { margin: 2rem 0 2.5rem; }
	ol { padding-left: 2.1rem; }
	li { padding: 2.2rem 0 0.4rem; }
	li::marker { font: 600 1.25rem var(--font-mono); color: var(--accent-text); }
	h2 { font-size: 1.25rem; letter-spacing: -0.01em; }
	li > :global(* + *), .simple > :global(* + *) { margin-top: 1rem; }
	ol + :global(.note) { margin-top: 2.2rem; }
	.simple { padding-top: 1.75rem; }
</style>
