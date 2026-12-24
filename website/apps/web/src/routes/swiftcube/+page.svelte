<script lang="ts">
	import Callout from '$lib/components/Callout.svelte';
	import CodeBlock from '$lib/components/CodeBlock.svelte';
	import Facts from '$lib/components/Facts.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import PrevNext from '$lib/components/PrevNext.svelte';
	import Seo from '$lib/components/Seo.svelte';

	let { data } = $props();
	const sc = $derived(data.swiftcube);
</script>

<Seo
	title="SwiftCube — a cluster orchestrator for swift-os"
	description="SwiftCube places applications on machines that run swift-os. It is partly built: the control plane is tested on the host and does not start applications on swift-os yet."
/>

<main id="main" class="wrap page">
	<header>
		<h1>{sc.title}</h1>
		<p class="lead">{@html sc.leadHtml}</p>
		<div class="state"><Callout type="warn" html={sc.stateHtml} /></div>
	</header>

	<section class="split">
		<div>
			<h2>{sc.coreHeading}</h2>
			<p>{@html sc.coreProseHtml}</p>
		</div>
		<Facts items={sc.cellParts} />
	</section>

	<section class="split">
		<div>
			<h2>{sc.archHeading}</h2>
			<p>{@html sc.archSubHtml}</p>
		</div>
		<div>
			<Facts items={sc.lifecycle} />
			<p class="after">{@html sc.lifecycleFootHtml}</p>
		</div>
	</section>

	<section>
		<h2>{sc.componentsHeading}</h2>
		<table class="table">
			<thead><tr><th scope="col">Name</th><th scope="col">What it is</th><th scope="col">In Kubernetes</th></tr></thead>
			<tbody>
				{#each sc.components as c (c.name)}
					<tr><th scope="row"><code>{c.name}</code></th><td>{@html c.what}</td><td data-label="In Kubernetes">{c.k8s}</td></tr>
				{/each}
			</tbody>
		</table>
	</section>

	<section>
		<h2>{sc.manifestHeading}</h2>
		<p class="muted">{@html sc.manifestLead}</p>
		<CodeBlock title="edge-api.yaml" code={sc.manifestYaml} nowrap />
		<div class="commands">
			<CodeBlock title="Apply it" code={`${sc.applyCmd}\n${sc.applyOut}`} copyable={false} />
			<CodeBlock title="Read the state" code={`${sc.readCmd}\n${sc.readOut}`} copyable={false} nowrap />
		</div>
	</section>

	<section class="split">
		<h2>{sc.featuresHeading}</h2>
		<Facts items={sc.features} />
	</section>

	<section class="split">
		<div>
			<h2>{sc.milestonesHeading}</h2>
			<p>{sc.milestonesLead}</p>
		</div>
		<ol>
			{#each sc.milestones as m (m.id)}<li><code>{m.id}</code>{m.text}</li>{/each}
		</ol>
	</section>

	<PrevNext prev={{ href: '/architecture', label: 'swift-os architecture' }} next={{ href: '/docs/swiftcube-design', label: 'SwiftCube design note' }} />
</main>

<Footer />

<style>
	.state { margin-top: 2.2rem; max-width: 62ch; }
	tbody th { width: 20%; }
	.after { margin-top: 1.1rem; }
	.commands { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 2rem; margin-top: 2rem; }
	ol { list-style: none; padding: 0; }
	li { display: grid; grid-template-columns: 4rem minmax(0, 1fr); padding: 0.7rem 0; border-bottom: 1px solid var(--border); font-size: 1rem; color: var(--text-muted); }
	li:first-child { padding-top: 0; }
	@media (max-width: 740px) {
		tbody th { width: auto; }
		.commands { grid-template-columns: minmax(0, 1fr); }
	}
</style>
