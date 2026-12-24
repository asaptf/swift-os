<script lang="ts">
	import { scrollspy } from '$lib/actions/scrollspy';
	import DocsNav from '$lib/components/DocsNav.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import PrevNext from '$lib/components/PrevNext.svelte';
	import Seo from '$lib/components/Seo.svelte';

	let { data } = $props();
	const doc = $derived(data.doc);
</script>

<Seo title={`${doc.title} — swift-os docs`} description={`swift-os documentation: ${doc.title} (${doc.section}).`} />

{#snippet contents()}
	{#each doc.toc as t (t.id)}
		<a href="#{t.id}" class:sub={t.depth === 3}>{t.text}</a>
	{/each}
{/snippet}

{#key doc.slug}
	<div class="wrap reader">
		<nav class="reader-side" aria-label="Documentation"><DocsNav nav={data.nav} current={doc.slug} /></nav>

		<div class="reader-compact">
			<details>
				<summary>Documentation</summary>
				<nav aria-label="Documentation"><DocsNav nav={data.nav} current={doc.slug} /></nav>
			</details>
			{#if doc.toc.length}
				<details>
					<summary>On this page</summary>
					<nav aria-label="On this page">{@render contents()}</nav>
				</details>
			{/if}
		</div>

		<main id="main" class="prose">
			<div class="crumb"><a href="/docs">Docs</a> / {doc.section}</div>
			{@html doc.html}

			<PrevNext
				prev={doc.prev && { href: `/docs/${doc.prev.slug}`, label: doc.prev.title }}
				next={doc.next && { href: `/docs/${doc.next.slug}`, label: doc.next.title }}
			/>
			<p class="edit"><a href={doc.githubUrl}>Edit this page on GitHub</a></p>
		</main>

		{#if doc.toc.length}
			<nav class="reader-toc" use:scrollspy aria-label="On this page">
				<h2>On this page</h2>
				{@render contents()}
			</nav>
		{/if}
	</div>
{/key}

<Footer />

<style>
	.edit { font-size: 0.875rem; }
</style>
