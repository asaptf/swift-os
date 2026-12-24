<!-- SPDX-License-Identifier: Apache-2.0 -->
<script lang="ts">
	import type { DocSection } from '$lib/server/docs';

	let { nav, current = '' }: { nav: DocSection[]; current?: string } = $props();
</script>

{#each nav as group (group.title)}
	<h2>{group.title}</h2>
	{#each group.items as item (item.slug)}
		<a href="/docs/{item.slug}" aria-current={current === item.slug ? 'page' : undefined}>{item.title}</a>
	{/each}
{/each}
