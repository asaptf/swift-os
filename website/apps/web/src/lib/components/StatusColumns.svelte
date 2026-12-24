<!-- SPDX-License-Identifier: Apache-2.0 -->
<script lang="ts">
	/* Short items grouped by state, each group under its status colour. */
	let { columns }: { columns: { title: string; tone?: 'ok' | 'warn' | 'info'; items: string[] }[] } = $props();
</script>

<div class="cols">
	{#each columns as c (c.title)}
		<div class={c.tone}>
			<h3>{c.title}</h3>
			<ul>
				{#each c.items as item (item)}<li>{@html item}</li>{/each}
			</ul>
		</div>
	{/each}
</div>
