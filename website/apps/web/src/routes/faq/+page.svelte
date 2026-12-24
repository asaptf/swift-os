<script lang="ts">
	import Accordion from '$lib/components/Accordion.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import Seo from '$lib/components/Seo.svelte';

	let { data } = $props();

	const groups = $derived.by(() => {
		const map = new Map<string, { q: string; a: string }[]>();
		for (const f of data.faqs) {
			const category = f.category ?? 'General';
			map.set(category, [...(map.get(category) ?? []), { q: f.question, a: f.answerHtml }]);
		}
		return [...map];
	});
</script>

<Seo title="FAQ — swift-os" description="What swift-os is, why it is written in Swift, how to run it, what it keeps across reboots and what it can host." />

<main id="main" class="wrap page">
	<header>
		<h1>Questions and answers</h1>
		<p class="lead">The <a class="link" href="/status">status page</a> has the full list of what works today.</p>
	</header>

	{#each groups as [title, items] (title)}
		<section class="split">
			<h2>{title}</h2>
			<div><Accordion {items} /></div>
		</section>
	{/each}
</main>

<Footer />

<style>
	h2 { font-size: var(--fs-h3); letter-spacing: -0.015em; }
</style>
