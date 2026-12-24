<script lang="ts">
	import { logHTML, terminalHTML } from '$lib/terminal';
	import Icon from './Icon.svelte';

	/* `lines` shows a numbered excerpt of a longer file; otherwise pass `code`. */
	let {
		title = 'Terminal',
		code = '',
		lines,
		copyable = true,
		nowrap = false
	}: {
		title?: string;
		code?: string;
		lines?: { text: string; number: number }[];
		copyable?: boolean;
		nowrap?: boolean;
	} = $props();

	let pre: HTMLPreElement;
	let label = $state('Copy');

	async function copy() {
		try {
			await navigator.clipboard.writeText(lines ? lines.map((l) => l.text).join('\n') : code.trim());
			label = 'Copied';
		} catch {
			window.getSelection()?.selectAllChildren(pre);
			label = 'Selected';
		}
		setTimeout(() => (label = 'Copy'), 2000);
	}
</script>

<figure class="code">
	<figcaption>
		{title}
		{#if copyable}
			<button class="copy" onclick={copy}><Icon name="copy" /><span aria-live="polite">{label}</span></button>
		{/if}
	</figcaption>
	<pre class:nowrap bind:this={pre}>{#if lines}{#each lines as l (l.number)}<span class="log-line" data-n={l.number}>{@html logHTML(l.text)}</span>{/each}{:else}{@html terminalHTML(code)}{/if}</pre>
</figure>
