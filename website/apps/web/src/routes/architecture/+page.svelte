<script lang="ts">
	import Footer from '$lib/components/Footer.svelte';
	import Icon from '$lib/components/Icon.svelte';
	import Path from '$lib/components/Path.svelte';
	import PrevNext from '$lib/components/PrevNext.svelte';
	import Seo from '$lib/components/Seo.svelte';
	import Stack from '$lib/components/Stack.svelte';
	import { gloss } from '$lib/glossary';

	const boot = [
		{ name: 'Firmware', text: 'UEFI finds the boot partition on the disk.' },
		{ name: 'BOOTAA64.EFI', text: 'The loader checks the selected kernel and starts it.' },
		{ name: 'Kernel', text: 'Memory, CPUs, drivers and the signed system image come up.' },
		{ name: 'swos-init', text: 'The first user process starts the services.', cross: true },
		{ name: 'Shell', text: 'You sign in on the serial console or over SSH.' }
	];
	const network = [
		{ name: 'virtio-net', text: 'The driver receives a frame from the device.' },
		{ name: 'TCP/IP', text: 'The kernel puts the segments back in order.' },
		{ name: 'syscall', text: 'The process reads from its socket.', cross: true },
		{ name: 'nginx', text: 'The server answers the request the same way back.' }
	];
	const packages = [
		{ name: 'Repository', text: 'A static web server holds the packages and a signed catalog.' },
		{ name: 'pkg update', text: 'swift-os downloads the catalog and checks its signature.' },
		{ name: 'pkg install', text: 'The package is downloaded and its SHA-256 is compared.' },
		{ name: '/usr', text: 'The contents are mounted read-only.' }
	];
</script>

<Seo
	title="Architecture — swift-os"
	description="How swift-os works: the boot sequence, the split between user programs and the kernel, storage, networking, access rights and packages."
/>

<main id="main" class="wrap page">
	<header>
		<h1>Architecture</h1>
		<p class="lead">
			How swift-os starts, where the kernel ends and programs begin, and what a program is allowed to do. Terms with a
			<span class="gloss" data-gloss="kernel" use:gloss>dashed line</span> have a short definition.
		</p>
	</header>

	<section>
		<h2>Boot</h2>
		<p class="muted">
			This is the path from a disk. For development, QEMU can also load the kernel directly. If the signature of the
			system image does not match, the kernel refuses to use it.
		</p>
		<Path steps={boot} />
	</section>

	<section class="split">
		<div>
			<h2>User programs and the kernel</h2>
			<p>
				Programs run at <span class="gloss" data-gloss="el0" use:gloss>EL0</span> and the kernel at
				<span class="gloss" data-gloss="el1" use:gloss>EL1</span>. The
				<span class="gloss" data-gloss="mmu" use:gloss>MMU</span> gives each process its own address space.
			</p>
			<p>
				A program cannot reach hardware or another process by itself. It makes a
				<span class="gloss" data-gloss="syscall" use:gloss>system call</span>, and the kernel decides.
			</p>
		</div>
		<Stack />
	</section>

	<section>
		<h2>Storage</h2>
		<table class="table">
			<thead><tr><th scope="col">Where</th><th scope="col">What it holds</th><th scope="col">After a reboot</th></tr></thead>
			<tbody>
				<tr><th scope="row"><code>/</code></th><td>The system image with programs and configuration. Signed and read-only.</td><td data-label="After a reboot">The same</td></tr>
				<tr><th scope="row"><code>/tmp</code></th><td>Scratch files in memory</td><td data-label="After a reboot">Empty</td></tr>
				<tr><th scope="row"><code>/data</code></th><td>Databases, websites and other files that must last. Kept on its own disk or partition.</td><td data-label="After a reboot">Kept</td></tr>
			</tbody>
		</table>
		<p class="after muted">
			<code>/data</code> has no journal. A program calls <code>fsync</code> when its data must be on disk, as SQLite does.
		</p>
	</section>

	<section>
		<h2>Networking</h2>
		<p class="muted">The TCP/IP stack is part of the kernel today. Moving it into a separate user process is in progress.</p>
		<Path steps={network} />
	</section>

	<section>
		<h2>Access rights</h2>
		<p class="muted">
			swift-os has no user ID that bypasses the checks. What a process can do depends on three things.
		</p>
		<table class="table">
			<thead><tr><th scope="col">Part</th><th scope="col">What it answers</th><th scope="col">Example</th></tr></thead>
			<tbody>
				<tr><th scope="row">Principal</th><td>Who the process acts for</td><td data-label="Example"><code>root</code></td></tr>
				<tr><th scope="row">Capability mask</th><td>Which kinds of operation it may ask for</td><td data-label="Example"><code>capNet</code> to open sockets</td></tr>
				<tr><th scope="row">Handle rights</th><td>What it may do with one open object</td><td data-label="Example">Read a file but not write to it</td></tr>
			</tbody>
		</table>
		<a class="more" href="/docs/capabilities">Capabilities in detail <Icon name="arrow" /></a>
	</section>

	<section>
		<h2>Packages</h2>
		<p class="muted">Packages are built on another machine. Installing one adds a read-only layer and leaves the system image alone.</p>
		<Path steps={packages} />
	</section>

	<PrevNext prev={{ href: '/quickstart', label: 'Run it locally' }} next={{ href: '/docs/architecture', label: 'Full architecture document' }} />
</main>

<Footer />

<style>
	tbody th { width: 24%; }
	.after { margin-top: 1.1rem; }
	section > .more { margin-top: 1.75rem; }
	@media (max-width: 740px) { tbody th { width: auto; } }
</style>
