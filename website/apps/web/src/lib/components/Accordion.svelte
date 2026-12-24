<script lang="ts">
	interface Item {
		q: string;
		a: string; // html
	}
	let { items }: { items: Item[] } = $props();
</script>

{#each items as item (item.q)}
	<details class="qa">
		<summary>{item.q}</summary>
		<div>{@html item.a}</div>
	</details>
{/each}
