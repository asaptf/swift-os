<script lang="ts">
	import { afterNavigate } from '$app/navigation';
	import { page } from '$app/state';
	import { toggleTheme } from '$lib/theme';
	import Brand from './Brand.svelte';
	import Icon from './Icon.svelte';

	const links = [
		{ href: '/status', label: 'Status' },
		{ href: '/quickstart', label: 'Quickstart' },
		{ href: '/docs', label: 'Docs' },
		{ href: '/architecture', label: 'Architecture' },
		{ href: '/swiftcube', label: 'SwiftCube' },
		{ href: '/design', label: 'Design' }
	];

	let open = $state(false);
	let toggle: HTMLButtonElement;
	const current = (href: string) =>
		page.url.pathname === href || page.url.pathname.startsWith(href + '/');

	afterNavigate(() => (open = false));

	function onKey(e: KeyboardEvent) {
		if (e.key === 'Escape' && open) {
			open = false;
			toggle.focus();
		}
	}
</script>

<svelte:window onkeydown={onKey} />

<header class="nav">
	<div class="wrap nav-inner">
		<Brand />
		<nav class="nav-links" class:open id="menu" aria-label="Primary">
			{#each links as l (l.href)}
				<a href={l.href} aria-current={current(l.href) ? 'page' : undefined}>{l.label}</a>
			{/each}
		</nav>
		<div class="nav-tools">
			<button data-theme-toggle aria-label="Switch theme" onclick={toggleTheme}>
				<Icon name="sun" /><Icon name="moon" />
			</button>
			<a href="https://github.com/asaptf/swift-os" aria-label="GitHub repository"><Icon name="github" size={21} /></a>
			<a class="more" href="/quickstart">Run locally <Icon name="arrow" /></a>
			<button
				class="nav-toggle"
				bind:this={toggle}
				aria-label="Menu"
				aria-expanded={open}
				aria-controls="menu"
				onclick={() => (open = !open)}
			>
				<Icon name={open ? 'close' : 'menu'} />
			</button>
		</div>
	</div>
</header>
