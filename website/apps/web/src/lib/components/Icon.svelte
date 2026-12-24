<script lang="ts" module>
	/* Line icons, 24×24 grid. */
	const paths = {
		arrow: 'M4 12h16m-7-7 7 7-7 7',
		external: 'M6 18 18 6M6 6h12v12',
		check: 'M4 12l5 5L20 6',
		copy: 'M9 9h11v12H9zM5 15H3V3h11v2',
		sun: 'M17 12a5 5 0 1 1-10 0 5 5 0 1 1 10 0M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5',
		moon: 'M21 13A9 9 0 1 1 11 3a8 8 0 0 0 10 10Z',
		menu: 'M3 6h18M3 12h18M3 18h18',
		close: 'M5 5l14 14M5 19 19 5'
	};
	const github =
		'M12 1.5A10.5 10.5 0 0 0 8.68 22c.55.1.75-.24.75-.53v-1.86c-2.92.63-3.54-1.4-3.54-1.4-.48-1.21-1.17-1.54-1.17-1.54-.95-.65.07-.64.07-.64 1.06.08 1.61 1.09 1.61 1.09.94 1.6 2.46 1.14 3.06.87.1-.68.37-1.14.67-1.4-2.33-.27-4.78-1.17-4.78-5.18 0-1.15.41-2.08 1.08-2.82-.11-.27-.47-1.34.1-2.79 0 0 .88-.28 2.88 1.07a10 10 0 0 1 5.24 0c2-1.35 2.88-1.07 2.88-1.07.57 1.45.21 2.52.1 2.79.67.74 1.08 1.67 1.08 2.82 0 4.02-2.45 4.9-4.79 5.16.38.33.72.97.72 1.96v2.9c0 .28.19.63.75.52A10.5 10.5 0 0 0 12 1.5Z';

	export type IconName = keyof typeof paths | 'github';
</script>

<script lang="ts">
	let { name, size = 20 }: { name: IconName; size?: number } = $props();
</script>

{#if name === 'github'}
	<svg viewBox="0 0 24 24" width={size} height={size} fill="currentColor" aria-hidden="true"><path d={github} /></svg>
{:else}
	<svg class="icon-{name}" viewBox="0 0 24 24" width={size} height={size} fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d={paths[name]} /></svg>
{/if}
