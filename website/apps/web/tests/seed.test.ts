// SPDX-License-Identifier: Apache-2.0
import assert from 'node:assert/strict';
import test from 'node:test';
import * as site from '../src/lib/content/defaults.ts';
import * as seed from '../../cms/src/seed-data.ts';

const { capabilities, roadmap, ...statusPage } = site.defaultStatus;
const ordered = (rows: object[]) => rows.map((row, i) => ({ ...row, order: i + 1 }));

test('the CMS seed matches the bundled content', () => {
	assert.deepEqual(seed.home, site.defaultHome);
	assert.deepEqual(seed.statusPage, statusPage);
	assert.deepEqual(seed.capabilities, ordered(capabilities));
	assert.deepEqual(seed.roadmapItems, ordered(roadmap));
	assert.deepEqual(seed.quickstartPage, site.defaultQuickstart);
	assert.deepEqual(seed.swiftcubePage, site.defaultSwiftcube);
	assert.deepEqual(seed.glossaryTerms, site.defaultGlossary);
	assert.deepEqual(seed.faqs, ordered(site.defaultFaqs));
	assert.deepEqual(
		seed.articles.map(({ date, body, ...a }) => ({ ...a, publishedAt: date, bodyMarkdown: body })),
		site.defaultArticles
	);
});
