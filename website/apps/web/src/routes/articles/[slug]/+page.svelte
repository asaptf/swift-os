<script lang="ts">
	import Footer from '$lib/components/Footer.svelte';
	import PrevNext from '$lib/components/PrevNext.svelte';
	import Seo from '$lib/components/Seo.svelte';
	import { formatDate } from '$lib/date';

	let { data } = $props();
	const a = $derived(data.article);

	const jsonLd = $derived({
		'@context': 'https://schema.org',
		'@type': 'TechArticle',
		headline: a.title,
		description: a.excerpt,
		...(a.publishedAt ? { datePublished: a.publishedAt } : {}),
		author: { '@type': 'Organization', name: 'swift-os' },
		about: 'swift-os — an operating system in Embedded Swift'
	});
</script>

<Seo title={`${a.title} — swift-os`} description={a.excerpt} type="article" {jsonLd} />

<main id="main" class="wrap page page-narrow">
	<header>
		<p class="crumb">
			<a href="/articles">Articles</a>
			{#if a.publishedAt}/ {formatDate(a.publishedAt)}{/if}
			{#if a.readingMinutes}/ {a.readingMinutes} min read{/if}
		</p>
		<h1>{a.title}</h1>
		<p class="lead">{a.excerpt}</p>
	</header>

	<article class="prose">{@html a.bodyHtml}</article>

	<PrevNext prev={{ href: '/articles', label: 'All articles' }} next={{ href: '/docs', label: 'Documentation' }} />
</main>

<Footer />

<style>
	article { margin-top: 2.5rem; padding-top: 2.5rem; border-top: 1px solid var(--border-strong); }
</style>
