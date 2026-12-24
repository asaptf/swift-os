<script lang="ts">
	/* `html` may open with a <strong> title; it is set on its own line. */
	let { type = 'note', html }: { type?: 'note' | 'tip' | 'warn'; html: string } = $props();
</script>

<div class="note note-{type}">{@html html}</div>
