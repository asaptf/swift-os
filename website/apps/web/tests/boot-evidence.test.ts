// SPDX-License-Identifier: Apache-2.0
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import { bootChapters, excerpt, homeLog, pick } from '../src/lib/content/boot-evidence.ts';

const root = new URL('../../../../', import.meta.url);
const transcript = readFileSync(new URL('docs/assets/boot.log', root), 'utf8');

test('every public milestone points to actual serial evidence and an existing guide', () => {
	for (const chapter of bootChapters) {
		const result = excerpt(transcript, chapter);
		assert.ok(result.length > 1, chapter.title);
		assert.ok(result[0].text.startsWith(chapter.start));
		assert.ok(result.at(-1)!.text.startsWith(chapter.end));
		for (const line of result) assert.equal(line.text, transcript.split('\n')[line.number - 1]);
		const stem = chapter.guide.split('/').at(-1)!.toUpperCase().replaceAll('-', '_');
		assert.ok(existsSync(new URL(`docs/${stem}.md`, root)), chapter.guide);
	}
});

test('missing or reversed markers never substitute unrelated output', () => {
	assert.deepEqual(excerpt('start\nend', { start: 'missing', end: 'end' }), []);
	assert.deepEqual(excerpt('end\nstart', { start: 'start', end: 'end' }), []);
	assert.deepEqual(excerpt('', bootChapters[0]), []);
});

test('the home page log shows real lines in recorded order', () => {
	const lines = pick(transcript, homeLog);
	for (const line of lines) assert.equal(line.text, transcript.split('\n')[line.number - 1]);
	for (let i = 1; i < lines.length; i++) assert.ok(lines[i].number > lines[i - 1].number, lines[i].text);
	assert.throws(() => pick(transcript, ['no such line']));
});
