<script lang="ts">
	import CodeBlock from '$lib/components/CodeBlock.svelte';
	import Facts from '$lib/components/Facts.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import Icon from '$lib/components/Icon.svelte';
	import Path from '$lib/components/Path.svelte';
	import Seo from '$lib/components/Seo.svelte';
	import Stack from '$lib/components/Stack.svelte';
	import StatusColumns from '$lib/components/StatusColumns.svelte';
	import type { StatusItem } from '$lib/content/types';

	let { data } = $props();
	const home = $derived(data.home);

	const path = [
		{ name: 'virtio-net', text: 'The network driver receives your packets.' },
		{ name: 'TCP/IP', text: 'The kernel’s Swift network stack rebuilds the stream.' },
		{ name: 'syscall', text: 'Data crosses from the kernel to a user process.', cross: true },
		{ name: 'nginx', text: 'An unprivileged process handles TLS and HTTP.' },
		{ name: '/data/www', text: 'The page is read from the persistent disk.' }
	];

	const labels = (state: StatusItem['state']) =>
		home.statusItems.filter((i) => i.state === state).map((i) => i.label);
</script>

<Seo
	title="swift-os — an operating system written in Swift"
	description="swift-os is an operating system for 64-bit ARM. Its kernel, TCP/IP stack and command-line tools are written in Embedded Swift, and it serves this site."
/>

<main id="main" class="wrap home">
	<section class="hero">
		<div>
			<h1>{home.title}</h1>
			<p class="lead">{@html home.leadHtml}</p>
			<div class="actions">
				<a class="btn" href="/quickstart">Run locally <Icon name="arrow" /></a>
				<a class="try" href="/try">Try it in your browser</a>
			</div>
		</div>
		<a class="diagram" href="/architecture" aria-label="Explore the architecture"><Stack /></a>
	</section>

	<section>
		<div class="split-head">
			<h2>{home.hostedHeading}</h2>
			<p>{home.hostedLead}</p>
		</div>
		<div class="path"><Path steps={path} /></div>
	</section>

	<section class="split">
		<div>
			<h2>From boot to shell</h2>
			<p>
				Selected lines from a QEMU serial recording. The kernel sets up memory, mounts the signed base image and
				starts user services.
			</p>
			<p>This boot reached the shell in about 11 seconds.</p>
			<a class="more" href="https://github.com/asaptf/swift-os/blob/main/docs/assets/boot.log">Full boot log <Icon name="external" /></a>
		</div>
		<CodeBlock title="boot.log" lines={data.log} />
	</section>

	<section class="split">
		<div>
			<h2>{home.featuresHeading}</h2>
			<p>{home.featuresLead}</p>
			<a class="more" href="/docs/concepts">Read the concepts <Icon name="arrow" /></a>
		</div>
		<Facts items={home.features} />
	</section>

	<section>
		<div class="split-head">
			<h2>{home.statusHeading}</h2>
			<p>{home.statusLead}</p>
		</div>
		<div class="stand">
			<StatusColumns
				columns={[
					{ title: 'Works', tone: 'ok', items: labels('works') },
					{ title: 'In progress', tone: 'warn', items: labels('active') },
					{ title: 'Out of scope', items: labels('out') }
				]}
			/>
		</div>
		<a class="more" href="/status">Full status and roadmap <Icon name="arrow" /></a>
	</section>

	<section class="split">
		<div>
			<h2>First boot</h2>
			<p>Build from source on Apple Silicon or Linux. The quickstart covers the toolchain and QEMU setup.</p>
			<a class="more" href="/quickstart">Open quickstart <Icon name="arrow" /></a>
		</div>
		<div>
			<CodeBlock title="From the repository root" code={'make newlib && make busybox\nmake build && make run'} />
			<p>
				Sign in with <code>root</code> and <code>swordfish</code>. Press <kbd>Ctrl-A</kbd> then <kbd>X</kbd> to exit
				QEMU.
			</p>
		</div>
	</section>
</main>

<Footer />

<style>
	section { padding-block: clamp(2.6rem, 6vw, 4.75rem); }
	section + section { border-top: 1px solid var(--border-strong); }

	.hero { display: grid; grid-template-columns: 52% 46%; gap: 2%; align-items: center; }
	h1 { font-size: var(--fs-display); line-height: var(--lh-tight); letter-spacing: -0.032em; }
	.hero .lead { max-width: 45ch; margin: 1.6rem 0 2rem; }
	.actions { display: flex; flex-wrap: wrap; align-items: center; gap: 1rem 1.6rem; }
	.try { font-weight: 600; text-decoration: underline 1px var(--border-strong); text-underline-offset: 6px; }

	.path { margin-top: 2.75rem; }
	.stand { margin: 2.5rem 0 1.9rem; }

	@media (max-width: 740px) {
		.hero { display: block; padding-block: 2.75rem 1.9rem; }
		h1 { font-size: clamp(2.25rem, 9.95vw, 3.5rem); max-width: 16ch; }
		.hero .lead { margin: 1.25rem 0 1.5rem; }
		.diagram { display: block; max-width: 440px; margin: 1.9rem auto 0; }
		.path { margin-top: 1.75rem; }
	}
</style>
