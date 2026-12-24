<script lang="ts">
	import { onMount, onDestroy } from 'svelte';
	import type { Terminal } from '@xterm/xterm';
	import type { FitAddon } from '@xterm/addon-fit';
	import { liveVmConfigured, browserCanRunVm, WASM_SIZE_MB } from '$lib/qemu/config';
	import { playRecording } from '$lib/qemu/recording';
	import { attachDemoShell } from '$lib/qemu/shell';
	import type { BootHandle } from '$lib/qemu/boot';

	type Mode = 'idle' | 'loading' | 'live' | 'recording' | 'demo' | 'error';

	let container: HTMLDivElement;
	let term: Terminal | undefined;
	let fit: FitAddon | undefined;
	let mode = $state<Mode>('idle');
	let status = $state('');
	// Seeded from build-time env so SSR renders the same branch the client will:
	// the gate must not promise a live VM the published bundle can't deliver.
	let canLive = $state(liveVmConfigured());
	let reason = $state('The version that runs in the browser is not published yet. You can play a recorded boot here.');
	let failed = $state(false);
	let bootHandle: BootHandle | null = null;
	let shellDispose: (() => void) | null = null;
	let recAbort = { aborted: false };
	let onResize: (() => void) | undefined;

	const TERM_THEME = {
		background: '#0a0b0d',
		foreground: '#e8eaed',
		cursor: '#ff6a4d',
		selectionBackground: 'rgba(240,81,56,0.32)',
		black: '#0a0b0d',
		green: '#4ec77f',
		yellow: '#ecb45a',
		red: '#f06a5e',
		blue: '#6ea8fe',
		brightBlack: '#7b828d'
	};

	onMount(async () => {
		const [{ Terminal }, { FitAddon }] = await Promise.all([
			import('@xterm/xterm'),
			import('@xterm/addon-fit')
		]);
		await import('@xterm/xterm/css/xterm.css');

		term = new Terminal({
			fontFamily: "'JetBrains Mono', ui-monospace, 'SF Mono', Menlo, monospace",
			fontSize: 13,
			lineHeight: 1.35,
			cursorBlink: true,
			convertEol: false,
			theme: TERM_THEME,
			rows: 22
		});
		fit = new FitAddon();
		term.loadAddon(fit);
		term.open(container);
		try {
			fit.fit();
		} catch {
			/* container not measured yet */
		}

		canLive = liveVmConfigured() && browserCanRunVm();
		if (liveVmConfigured() && !canLive) {
			reason = 'This browser cannot run the live version. You can play a recorded boot here.';
		}

		onResize = () => {
			try {
				fit?.fit();
			} catch {
				/* ignore */
			}
		};
		window.addEventListener('resize', onResize);
	});

	onDestroy(() => {
		recAbort.aborted = true;
		shellDispose?.();
		bootHandle?.dispose();
		if (onResize) window.removeEventListener('resize', onResize);
		term?.dispose();
	});

	async function startLive() {
		if (!term) return;
		mode = 'loading';
		status = 'Downloading the emulator';
		try {
			const { bootLiveVm } = await import('$lib/qemu/boot');
			bootHandle = await bootLiveVm(term, (s) => (status = s));
			mode = 'live';
			term.focus(); // keyboard goes straight to the guest PTY
		} catch (e) {
			console.error('[try] live VM failed', e);
			failed = true;
			await startRecording();
		}
	}

	async function startRecording() {
		if (!term) return;
		recAbort.aborted = true;
		shellDispose?.();
		shellDispose = null;
		recAbort = { aborted: false };
		mode = 'recording';
		term.reset();
		await playRecording(term, recAbort);
		if (recAbort.aborted || !term) return;
		// Hand off to a simulated interactive shell so the keyboard works now.
		mode = 'demo';
		shellDispose = attachDemoShell(term);
	}
</script>

{#if failed}
	<p class="failed" role="status">swift-os could not start in this browser, so the recording is playing instead.</p>
{/if}
<div class="emu">
	<div class="bar">
		{#if mode === 'live'}
			swift-os in QEMU
		{:else if mode === 'demo'}
			Simulated shell
		{:else if mode === 'recording'}
			Recorded boot
		{:else}
			Terminal
		{/if}
		{#if mode === 'recording' || mode === 'demo'}
			<button onclick={startRecording}>Replay</button>
		{/if}
	</div>
	<div class="screen">
		<div class="term" bind:this={container}></div>

		{#if mode === 'loading'}
			<div class="gate"><p role="status">{status}</p></div>
		{:else if mode === 'idle'}
			<div class="gate">
				{#if canLive}
					<p>
						Boot swift-os in this tab. The first run downloads {WASM_SIZE_MB}&nbsp;MB. Sign in with
						<code>root</code> and <code>swordfish</code>.
					</p>
					<button class="btn" onclick={startLive}>Start swift-os</button>
					<button class="link" onclick={startRecording}>Play a recording</button>
				{:else}
					<p>{reason}</p>
					<button class="btn" onclick={startRecording}>Play the recorded boot</button>
				{/if}
			</div>
		{/if}
	</div>
</div>

<style>
	.failed { margin-bottom: 1rem; }
	/* The terminal keeps its dark palette in both themes, like the console it shows. */
	.emu { color: #f3f5f7; background: #0a0b0d; border-block: 1px solid var(--border-strong); }
	.bar { display: flex; justify-content: space-between; align-items: center; min-height: 46px; padding: 0.3rem 1.35rem; border-bottom: 1px solid rgba(255, 255, 255, 0.16); font: 0.875rem var(--font-mono); }
	.bar button:hover { color: var(--orange-400); }
	.screen { position: relative; }
	.term { min-height: 440px; padding: 0.9rem 1.35rem; overflow: hidden; }
	.gate { position: absolute; inset: 0; display: flex; flex-direction: column; align-items: flex-start; justify-content: center; gap: 1.4rem; padding: 1.35rem; background: #0a0b0d; }
	.gate p { max-width: 34rem; }
	.gate code, .gate .link { color: inherit; }
</style>
