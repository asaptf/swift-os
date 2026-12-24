import { getSingle, getCollection } from './strapi';
import {
	defaultHome,
	defaultStatus,
	defaultQuickstart,
	defaultGlossary,
	defaultArticles,
	defaultFaqs,
	defaultSwiftcube
} from '$lib/content/defaults';
import type {
	Home,
	StatusPage,
	QuickstartPage,
	GlossaryTerm,
	Article,
	Capability,
	RoadmapItem,
	Faq,
	SwiftcubePage
} from '$lib/content/types';
import { withDefaults } from '$lib/content/merge';

type Fetch = typeof fetch;

const has = (a: unknown[] | null | undefined): a is unknown[] => Array.isArray(a) && a.length > 0;

/* Each loader tries Strapi, then falls back to the bundled defaults field by
 * field, so partial CMS content still renders a complete page. */

export async function getHome(fetchFn: Fetch): Promise<Home> {
	return withDefaults(defaultHome, await getSingle<Partial<Home>>('home', fetchFn));
}

export async function getStatus(fetchFn: Fetch): Promise<StatusPage> {
	const [page, caps, road] = await Promise.all([
		getSingle<Partial<StatusPage>>('status-page', fetchFn),
		getCollection<Capability>('capabilities', fetchFn, { sort: 'order:asc' }),
		getCollection<RoadmapItem>('roadmap-items', fetchFn, { sort: 'order:asc' })
	]);
	return withDefaults(defaultStatus, {
		...page,
		capabilities: caps ?? undefined,
		roadmap: road ?? undefined
	});
}

export async function getQuickstart(fetchFn: Fetch): Promise<QuickstartPage> {
	return withDefaults(defaultQuickstart, await getSingle<Partial<QuickstartPage>>('quickstart-page', fetchFn));
}

export async function getGlossary(fetchFn: Fetch): Promise<Record<string, string>> {
	const terms = await getCollection<GlossaryTerm>('glossary-terms', fetchFn);
	const list = has(terms) ? (terms as GlossaryTerm[]) : defaultGlossary;
	const map: Record<string, string> = {};
	for (const t of list) if (t.key) map[t.key.toLowerCase()] = t.definition;
	return map;
}

// Strapi stores the article body as `body` (markdown) and date as `date`;
// normalize to the Article shape the pages expect.
type RawArticle = Partial<Article> & { body?: string; date?: string };
function mapArticle(a: RawArticle): Article {
	return {
		slug: a.slug ?? '',
		title: a.title ?? '',
		excerpt: a.excerpt ?? '',
		readingMinutes: a.readingMinutes,
		publishedAt: a.date ?? a.publishedAt, // Strapi sets its own publishedAt on every entry
		bodyMarkdown: a.bodyMarkdown ?? a.body,
		bodyHtml: a.bodyHtml
	};
}

export async function getArticles(fetchFn: Fetch): Promise<Article[]> {
	const arts = await getCollection<RawArticle>('articles', fetchFn, { sort: 'date:desc' });
	const list = has(arts) ? (arts as RawArticle[]).map(mapArticle) : defaultArticles;
	return [...list].sort((a, b) => (b.publishedAt ?? '').localeCompare(a.publishedAt ?? ''));
}

export async function getArticle(slug: string, fetchFn: Fetch): Promise<Article | null> {
	const arts = await getCollection<RawArticle>('articles', fetchFn, { 'filters[slug][$eq]': slug });
	if (has(arts)) return mapArticle((arts as RawArticle[])[0]);
	return defaultArticles.find((a) => a.slug === slug) ?? null;
}

export async function getFaqs(fetchFn: Fetch): Promise<Faq[]> {
	const faqs = await getCollection<Faq>('faqs', fetchFn, { sort: 'order:asc' });
	return has(faqs) ? (faqs as Faq[]) : defaultFaqs;
}

export async function getSwiftcube(fetchFn: Fetch): Promise<SwiftcubePage> {
	return withDefaults(defaultSwiftcube, await getSingle<Partial<SwiftcubePage>>('swiftcube-page', fetchFn));
}
