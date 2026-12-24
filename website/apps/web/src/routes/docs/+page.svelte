<script lang="ts">
	import Callout from '$lib/components/Callout.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import Seo from '$lib/components/Seo.svelte';

	let { data } = $props();
</script>

<Seo
	title="Documentation — swift-os"
	description="The swift-os documentation, rendered from the repository: concepts, guides, reference, packages and internals."
/>

<main id="main" class="wrap page">
	<header>
		<h1>Documentation</h1>
		<p class="lead">
			These pages come straight from the repository. New here? Begin with
			<a class="link" href="/docs/getting-started">Getting started</a> or
			<a class="link" href="/docs/concepts">Core concepts</a>.
		</p>
	</header>

	{#each data.nav as group (group.title)}
		<section class="split">
			<h2>{group.title}</h2>
			<ul>
				{#each group.items as item (item.slug)}
					<li><a href="/docs/{item.slug}">{item.title}</a></li>
				{/each}
			</ul>
		</section>
	{:else}
		<section>
			<Callout
				type="warn"
				html="<strong>No docs found</strong>This page reads Markdown from the repository's <code>docs/</code> folder. Set <code>DOCS_DIR</code> if it is somewhere else."
			/>
		</section>
	{/each}
</main>

<Footer />

<style>
	h2 { font-size: var(--fs-h3); letter-spacing: -0.015em; padding-top: 0.6rem; }
	ul { list-style: none; padding: 0; columns: 2; column-gap: 2.5rem; }
	li { break-inside: avoid; border-bottom: 1px solid var(--border); }
	li a { display: block; padding: 0.7rem 0; }
	@media (max-width: 740px) {
		section.split ul { margin-top: 0.6rem; }
	}
	@media (max-width: 480px) { ul { columns: 1; } }
</style>
