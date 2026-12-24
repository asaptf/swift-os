<script lang="ts">
	import Facts from '$lib/components/Facts.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import Icon from '$lib/components/Icon.svelte';
	import Seo from '$lib/components/Seo.svelte';
	import StatusColumns from '$lib/components/StatusColumns.svelte';
	import type { RoadmapItem } from '$lib/content/types';

	let { data } = $props();
	const status = $derived(data.status);
	const labels = (phase: RoadmapItem['phase']) =>
		status.roadmap.filter((r) => r.phase === phase).map((r) => r.label);
</script>

<Seo
	title="System status — swift-os"
	description="What swift-os does today and the command that checks each part, plus the roadmap, limitations and what is out of scope."
/>

<main id="main" class="wrap page">
	<header>
		<h1>{status.heading}</h1>
		<p class="lead">{@html status.lead}</p>
		<nav aria-label="Page contents">
			<a class="link" href="#works">What works</a>
			<a class="link" href="#roadmap">Roadmap</a>
			<a class="link" href="#limits">Limitations</a>
			<a class="link" href="#scope">Out of scope</a>
		</nav>
	</header>

	<section id="works">
		<h2>What works</h2>
		<table class="table">
			<thead>
				<tr><th scope="col">Capability</th><th scope="col">What it does today</th><th scope="col">Check it</th></tr>
			</thead>
			<tbody>
				{#each status.capabilities as c (c.name)}
					<tr>
						<th scope="row"><Icon name="check" size={17} />{c.name}</th>
						<td>{@html c.detail}</td>
						<td><code>{c.command}</code></td>
					</tr>
				{/each}
			</tbody>
		</table>
	</section>

	<section id="roadmap">
		<h2>Roadmap</h2>
		<StatusColumns
			columns={[
				{ title: 'Done', tone: 'ok', items: labels('done') },
				{ title: 'In progress', tone: 'warn', items: labels('active') },
				{ title: 'Planned', tone: 'info', items: labels('planned') }
			]}
		/>
		<a class="more" href="https://github.com/asaptf/swift-os/blob/main/docs/RISK_REMEDIATION_ROADMAP.md">Hardening plan <Icon name="external" /></a>
	</section>

	<section id="limits">
		<h2>Limitations</h2>
		<Facts items={status.limitations} />
	</section>

	<section id="scope">
		<h2>Out of scope</h2>
		<Facts items={status.nonGoals} />
	</section>
</main>

<Footer />

<style>
	nav { display: flex; flex-wrap: wrap; gap: 0.75rem 2rem; margin-top: 1.9rem; font-size: 1rem; }
	tbody th { width: 24%; }
	tbody th :global(svg) { display: inline-block; vertical-align: middle; margin-right: 0.75rem; color: var(--ok); }
	td:last-child { white-space: nowrap; }
	.more { margin-top: 1.75rem; }
	@media (max-width: 740px) {
		nav { display: grid; grid-template-columns: 1fr 1fr; }
		tbody th { width: auto; }
		.table tbody td { padding-left: 1.8rem; font-size: 0.9375rem; }
		td:last-child { white-space: normal; }
	}
</style>
