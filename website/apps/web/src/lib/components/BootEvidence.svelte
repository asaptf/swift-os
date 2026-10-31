<!-- SPDX-License-Identifier: Apache-2.0 -->
<script lang="ts">
	import transcript from '../../../../../../docs/assets/boot.log?raw';
	import { bootChapters, excerpt } from '$lib/content/boot-evidence';

	let selected = $state(0);
	let query = $state('');
	let fullLog = $state(false);
	const lines = transcript.trimEnd().split('\n');
	const chapter = $derived(bootChapters[selected]);
	const visible = $derived((fullLog ? lines.map((text, i) => ({ text, number: i + 1 })) : excerpt(transcript, chapter))
		.filter((line) => line.text.toLowerCase().includes(query.trim().toLowerCase())));
</script>

<section class="evidence" aria-labelledby="evidence-title">
	<div class="intro">
		<div>
			<span class="eyebrow">Inside a real boot</span>
			<h2 id="evidence-title">Follow the evidence.</h2>
			<p class="muted">Explore the actual serial capture behind our README demo. Pick a milestone to see what the kernel reported, with original line numbers.</p>
		</div>
		<span class="capture">Recorded capture · 13 Aug 2026<br />QEMU virt · AArch64 · 1 CPU</span>
	</div>
	<div class="explorer">
		<nav aria-label="Boot milestones">
			{#each bootChapters as item, i}
				<button class:active={selected === i} aria-pressed={selected === i} onclick={() => { selected = i; fullLog = false; query = ''; }}>
					<span class="chapter-number">0{i + 1}</span><span>{item.title}<small>{item.subtitle}</small></span><span aria-hidden="true">↗</span>
				</button>
			{/each}
		</nav>
		<div class="detail">
			<span class="eyebrow">{fullLog ? 'Complete capture' : chapter.subtitle}</span>
			<h3>{chapter.title}</h3>
			<p>{chapter.description}</p>
			<div class="controls">
				<label>Filter output <input type="search" bind:value={query} placeholder="e.g. MMU, ed25519, DHCP" /></label>
				<label class="toggle"><input type="checkbox" bind:checked={fullLog} /> Full log ({lines.length} lines)</label>
			</div>
			<p class="result" role="status">{visible.length} matching lines</p>
			<!-- svelte-ignore a11y_no_noninteractive_tabindex (Keyboard users need to scroll the serial capture.) -->
			<div class="output" tabindex="0" role="region" aria-label="Recorded serial output">
				{#each visible as line}
					<div class="log-line"><span class="line-number" aria-hidden="true">{line.number}</span><code>{line.text || ' '}</code></div>
				{:else}
					<p class="empty">No matching lines. Clear the filter or select the full log.</p>
				{/each}
			</div>
			<div class="detail-footer"><a href={chapter.guide}>Read the guide →</a><a href="https://github.com/asaptf/swift-os/blob/main/docs/assets/boot.log">View source log ↗</a></div>
		</div>
	</div>
	<p class="scope">This is a saved boot, not live telemetry or a benchmark. It reports one CPU and skips boot self-tests; it does not demonstrate multi-core scaling, TLS, or LLM inference.</p>
</section>

<style>
	.evidence { margin-block: var(--sp-8); }
	.intro { display:flex; align-items:start; justify-content:space-between; gap:2rem; margin-bottom:1.5rem; }
	.intro h2 { margin-block:.6rem 1rem; }
	.intro p { max-width:42rem; }
	.capture { flex-shrink:0; color:var(--text-dim); font-family:var(--font-mono); font-size:.75rem; line-height:1.8; border-left:2px solid var(--accent); padding-left:1rem; }
	.explorer { display:grid; grid-template-columns: minmax(230px, .8fr) minmax(0, 2fr); border:1px solid var(--border); border-radius:12px; overflow:hidden; }
	nav { padding:.7rem; border-right:1px solid var(--border); }
	nav button { display:flex; align-items:center; gap:1rem; width:100%; text-align:left; padding:1.2rem .8rem; border:1px solid transparent; border-radius:6px; background:transparent; color:var(--text); cursor:pointer; font:inherit; }
	nav button.active { border-color:var(--accent); background:color-mix(in srgb, var(--accent) 8%, transparent); }
	nav button > span:last-child { margin-left:auto; color:var(--accent); }
	.chapter-number { color:var(--accent); font-family:var(--font-mono); font-size:.75rem; }
	small { display:block; color:var(--text-dim); font-size:.75rem; margin-top:.4rem; }
	.detail { padding:1.5rem; min-width:0; }
	.detail h3 { margin-block:.6rem; }
	.detail > p { color:var(--text-dim); font-size:.875rem; }
	.controls { display:flex; align-items:end; flex-wrap:wrap; gap:1rem; margin-top:1.5rem; font-size:.75rem; }
	.controls label:first-child { flex:1; min-width:160px; }
	input[type='search'] { display:block; width:100%; margin-top:.5rem; padding:.65rem; background:var(--bg); color:var(--text); border:1px solid var(--border); border-radius:5px; font:inherit; }
	.toggle { display:flex; align-items:center; gap:.5rem; padding-bottom:.65rem; }
	.result { margin-block:.75rem; }
	.output { background:#0d0f12; color:#e8eaed; padding:1rem; border-radius:6px; overflow:auto; max-height:24rem; min-height:12rem; }
	.log-line { display:flex; gap:1.2rem; white-space:pre; font-size:.75rem; line-height:1.9; }
	.log-line code { background:none; padding:0; color:inherit; }
	.line-number { color:#7b828d; min-width:2rem; text-align:right; user-select:none; }
	.empty { font-size:.875rem; }
	.detail-footer { display:flex; justify-content:space-between; flex-wrap:wrap; gap:1rem; margin-top:1rem; font-size:.8rem; }
	.scope { margin-top:1rem; max-width:60rem; color:var(--text-dim); font-size:.8rem; }
	@media(max-width:760px) { .intro { flex-direction:column; gap:1rem; } .explorer { grid-template-columns:1fr; } nav { border-right:0; border-bottom:1px solid var(--border); } nav button { padding:.8rem; } .detail { padding:1rem; } }
</style>
