<!-- SPDX-License-Identifier: Apache-2.0 -->
<script lang="ts">
	import Icon from './Icon.svelte';

	interface Target {
		href: string;
		label: string;
	}
	let { prev, next }: { prev?: Target | null; next?: Target | null } = $props();
</script>

<nav class="prevnext" aria-label="Related pages">
	{#if prev}<a class="more back" href={prev.href}><Icon name="arrow" /> {prev.label}</a>{/if}
	{#if next}<a class="more next" href={next.href}>{next.label} <Icon name="arrow" /></a>{/if}
</nav>
