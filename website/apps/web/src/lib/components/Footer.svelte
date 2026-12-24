<script lang="ts">
	import Brand from './Brand.svelte';
</script>

<footer class="footer">
	<div class="wrap footer-grid">
		<div>
			<Brand />
			<p>An operating system written in Embedded Swift for 64-bit ARM.</p>
		</div>
		<nav aria-label="Learn">
			<h2>Learn</h2>
			<a href="/quickstart">Quickstart</a>
			<a href="/try">Try in your browser</a>
			<a href="/docs">Documentation</a>
			<a href="/architecture">Architecture</a>
		</nav>
		<nav aria-label="Project">
			<h2>Project</h2>
			<a href="https://github.com/asaptf/swift-os">GitHub</a>
			<a href="/status">Status</a>
			<a href="/status#roadmap">Roadmap</a>
			<a href="/design">Design system</a>
		</nav>
		<nav aria-label="More">
			<h2>More</h2>
			<a href="/faq">FAQ</a>
			<a href="/articles">Articles</a>
			<a href="https://github.com/asaptf/swift-os/blob/main/CONTRIBUTING.md">Contribute</a>
		</nav>
		<p class="legal">Apache-2.0. Not affiliated with Apple Inc.</p>
	</div>
</footer>
