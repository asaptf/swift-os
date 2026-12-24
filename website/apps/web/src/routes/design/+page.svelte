<script lang="ts">
	import Accordion from '$lib/components/Accordion.svelte';
	import Callout from '$lib/components/Callout.svelte';
	import CodeBlock from '$lib/components/CodeBlock.svelte';
	import Footer from '$lib/components/Footer.svelte';
	import Icon from '$lib/components/Icon.svelte';
	import Path from '$lib/components/Path.svelte';
	import Seo from '$lib/components/Seo.svelte';
	import StatusColumns from '$lib/components/StatusColumns.svelte';
	import Tabs from '$lib/components/Tabs.svelte';
	import { gloss } from '$lib/glossary';

	const colors = [
		{
			title: 'Surfaces and text',
			items: [
				['--bg', 'Page'],
				['--bg-sunken', 'Footer'],
				['--surface', 'Code blocks'],
				['--surface-3', 'Diagram edges'],
				['--text', 'Headings and terms'],
				['--text-muted', 'Body text'],
				['--border-strong', 'Lines between sections']
			]
		},
		{
			title: 'Accent',
			items: [
				['--accent', 'Main button, current page'],
				['--accent-hover', 'Button on hover'],
				['--accent-text', 'Orange text and links on hover']
			]
		},
		{
			title: 'State',
			items: [
				['--ok', 'Works, done'],
				['--warn', 'In progress, caution'],
				['--info', 'Planned, note']
			]
		}
	];
	const sizes = [
		['Heading 1', '--fs-h1', 'System status'],
		['Heading 2', '--fs-h2', 'What works'],
		['Heading 3', '--fs-h3', 'Get started'],
		['Lead', '--fs-lead', 'Where files live and what a process can do'],
		['Body', '--fs-body', 'Files in /data survive a reboot.']
	];
	const hosts = [
		{ key: 'mac', label: 'macOS', text: 'Apple Silicon is the main development platform.' },
		{ key: 'linux', label: 'Linux', text: 'CI builds and tests swift-os on Linux.' }
	];
</script>

<Seo title="Design system — swift-os" description="Colours, type and components used on swiftos.tech, in the dark and light themes." />

<main id="main" class="wrap page">
	<header>
		<h1>Design system</h1>
		<p class="lead">
			The colours, type and components of this site. Lines and tables carry the structure, and orange marks the one thing
			to notice. Switch the theme in the header to see both versions.
		</p>
	</header>

	<section>
		<h2>Colour</h2>
		<div class="cols">
			{#each colors as group (group.title)}
				<div>
					<h3>{group.title}</h3>
					<ul>
						{#each group.items as [token, use] (token)}
							<li><span class="swatch" style="background:var({token})"></span><span><code>{token}</code><br />{use}</span></li>
						{/each}
					</ul>
				</div>
			{/each}
		</div>
	</section>

	<section>
		<h2>Type</h2>
		<p class="muted">Hanken Grotesk is used for text, and JetBrains Mono for code, commands and file names.</p>
		<dl class="dl">
			{#each sizes as [name, token, sample] (name)}
				<div><dt>{name}</dt><dd class="sample" class:heading={name.startsWith('Heading')} style="font-size:var({token})">{sample}</dd></div>
			{/each}
			<div><dt>Code</dt><dd><code>make build && make run</code></dd></div>
		</dl>
	</section>

	<section>
		<h2>Links and buttons</h2>
		<p class="muted">A page has one filled button at most.</p>
		<div class="row">
			<a class="btn" href="/quickstart">Run locally <Icon name="arrow" /></a>
			<a class="more" href="/status">Full status <Icon name="arrow" /></a>
			<a class="link" href="/docs">Documentation</a>
		</div>
	</section>

	<section class="split">
		<div>
			<h2>Code</h2>
			<p>A title says where the command runs. The text can be copied without the prompt.</p>
		</div>
		<CodeBlock title="From the repository root" code="make build && make run" />
	</section>

	<section class="split">
		<div>
			<h2>Notes</h2>
			<p>The colour of the top line shows the kind of note.</p>
		</div>
		<div class="notes">
			<Callout html="<strong>Before you start</strong>swift-os runs on 64-bit ARM only." />
			<Callout type="tip" html="<strong>First sign-in</strong>Use <code>root</code> and <code>swordfish</code>." />
			<Callout type="warn" html="<strong>Temporary files</strong>Files in <code>/tmp</code> are lost on reboot." />
		</div>
	</section>

	<section>
		<h2>Sequence</h2>
		<p class="muted">Orange marks the step that crosses from the kernel to a user process.</p>
		<Path
			steps={[
				{ name: 'TCP/IP', text: 'The kernel rebuilds the stream.' },
				{ name: 'syscall', text: 'The process reads from its socket.', cross: true },
				{ name: 'nginx', text: 'The server answers the request.' }
			]}
		/>
	</section>

	<section>
		<h2>State columns</h2>
		<StatusColumns
			columns={[
				{ title: 'Works', tone: 'ok', items: ['Signed updates'] },
				{ title: 'In progress', tone: 'warn', items: ['Drivers in userland'] },
				{ title: 'Planned', tone: 'info', items: ['JVM hosting'] }
			]}
		/>
	</section>

	<section class="split">
		<h2>Tabs</h2>
		<Tabs tabs={hosts} ariaLabel="Host">
			{#snippet panel(key)}<p class="panel">{hosts.find((h) => h.key === key)?.text}</p>{/snippet}
		</Tabs>
	</section>

	<section class="split">
		<h2>Questions</h2>
		<div>
			<Accordion items={[{ q: 'Is this a Linux distribution?', a: 'No. swift-os has its own kernel and system calls.' }]} />
		</div>
	</section>

	<section class="split">
		<h2>Definitions</h2>
		<p>
			A dashed line marks a term with a short definition, such as
			<span class="gloss" data-gloss="el1" use:gloss>EL1</span> or <span class="gloss" data-gloss="mmu" use:gloss>MMU</span>.
			Point at it or focus it to read the text.
		</p>
	</section>
</main>

<Footer />

<style>
	.cols li { display: flex; gap: 0.9rem; align-items: center; }
	.swatch { flex: none; width: 2.6rem; height: 2.6rem; border: 1px solid var(--border-strong); }
	.sample { color: var(--text); line-height: 1.2; overflow-wrap: anywhere; }
	.sample.heading { font-weight: 600; letter-spacing: var(--tracking-tight); }
	.row { display: flex; flex-wrap: wrap; align-items: center; gap: 1.25rem 2rem; }
	.notes > :global(* + *) { margin-top: 1.25rem; }
	.panel { margin-top: 1rem; }
</style>
