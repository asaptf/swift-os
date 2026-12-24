<script lang="ts">
	import Footer from '$lib/components/Footer.svelte';
	import Seo from '$lib/components/Seo.svelte';
	import { formatDate } from '$lib/date';

	let { data } = $props();
</script>

<Seo title="Articles — swift-os" description="Why swift-os is written in Swift, how it boots, and how it serves web pages and a small language model." />

<main id="main" class="wrap page">
	<header>
		<h1>Articles</h1>
		<p class="lead">Longer reads on why swift-os exists and how its parts work.</p>
	</header>

	<ul>
		{#each data.articles as a (a.slug)}
			<li>
				<p class="crumb">
					{formatDate(a.publishedAt)}{#if a.readingMinutes}<br />{a.readingMinutes} min read{/if}
				</p>
				<div>
					<h2><a href="/articles/{a.slug}">{a.title}</a></h2>
					<p class="muted">{a.excerpt}</p>
				</div>
			</li>
		{/each}
	</ul>
</main>

<Footer />

<style>
	ul { list-style: none; padding: 0; margin-top: 3rem; border-top: 1px solid var(--border-strong); }
	li { display: grid; grid-template-columns: 26% minmax(0, 1fr); gap: 1.1rem; padding: 1.9rem 0; border-bottom: 1px solid var(--border); }
	h2 { font-size: var(--fs-h3); }
	.muted { margin-top: 0.6rem; max-width: 62ch; }
	@media (max-width: 740px) { li { display: block; } .crumb { margin-bottom: 0.6rem; } }
</style>
