<!-- SPDX-License-Identifier: Apache-2.0 -->
<script lang="ts">
	import type { Fact } from '$lib/content/types';

	let { items }: { items: Fact[] } = $props();
</script>

<dl class="dl">
	{#each items as item (item.title)}
		<div><dt>{item.title}</dt><dd>{@html item.bodyHtml}</dd></div>
	{/each}
</dl>
