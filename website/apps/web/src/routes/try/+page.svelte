<script lang="ts">
	import BootEvidence from '$lib/components/BootEvidence.svelte';
	import Emulator from '$lib/components/Emulator.svelte';
	import Facts from '$lib/components/Facts.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import PrevNext from '$lib/components/PrevNext.svelte';
	import Seo from '$lib/components/Seo.svelte';
	import { liveVmConfigured } from '$lib/qemu/config';

	// Until a pinned WASM bundle is published, this page plays a recorded boot,
	// and the copy has to say so rather than promise a live VM.
	const live = liveVmConfigured();
</script>

<Seo
	title="Try swift-os in your browser"
	description={live
		? 'Boot swift-os in a browser tab with QEMU compiled to WebAssembly, or read a recorded boot line by line.'
		: 'Watch a recorded swift-os boot in your browser and read its log line by line.'}
/>

<main id="main" class="wrap page">
	<header>
		<h1>Try it in your browser</h1>
		{#if live}
			<p class="lead">
				QEMU, compiled to WebAssembly, boots swift-os in this tab. Nothing is sent to a server, and changes are lost
				when you close the page.
			</p>
		{:else}
			<p class="lead">
				For now this page plays a recorded boot, followed by a simulated shell that repeats a few recorded commands. To
				use the real system, <a class="link" href="/quickstart">run it locally</a>.
			</p>
		{/if}
	</header>

	<div class="screen"><Emulator /></div>

	<BootEvidence />

	{#if live}
		<section class="split">
			<h2>How it works</h2>
			<Facts
				items={[
					{ title: 'Same system', bodyHtml: 'The kernel and the signed system image are the ones you get from <code>make build</code>.' },
					{ title: 'Emulator', bodyHtml: '<code>qemu-system-aarch64</code> is built with Emscripten. It is slower than QEMU on your own machine.' },
					{ title: 'Terminal', bodyHtml: 'What you type goes to the serial console of the virtual machine.' }
				]}
			/>
		</section>
	{/if}

	<PrevNext prev={{ href: '/quickstart', label: 'Run it locally' }} next={{ href: '/architecture', label: 'How swift-os works' }} />
</main>

<Footer />

<style>
	.screen { margin-top: 2.5rem; }
</style>
