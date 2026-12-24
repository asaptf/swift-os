// SPDX-License-Identifier: Apache-2.0
import assert from 'node:assert/strict';
import test from 'node:test';
import { defaultStatus, defaultSwiftcube } from '../src/lib/content/defaults.ts';
import { withDefaults } from '../src/lib/content/merge.ts';

test('rows in the old CMS shape never reach a page', () => {
	const status = withDefaults(defaultStatus, {
		capabilities: [{ name: 'Linux ABI', status: 'non-goal', variant: 'muted', detail: 'Not planned', command: null }]
	} as never);
	assert.deepEqual(status.capabilities, defaultStatus.capabilities);

	const cube = withDefaults(defaultSwiftcube, {
		cellParts: [{ name: 'rootfs', desc: 'old' }],
		lifecycle: ['sctl apply']
	} as never);
	assert.deepEqual(cube, defaultSwiftcube);
});

test('CMS content replaces the defaults, empty values do not', () => {
	const row = { name: 'Boot', detail: 'Edited', command: 'make test' };
	const status = withDefaults(defaultStatus, { heading: 'Edited', lead: '', capabilities: [row] });
	assert.equal(status.heading, 'Edited');
	assert.equal(status.lead, defaultStatus.lead);
	assert.deepEqual(status.capabilities, [row]);
	assert.deepEqual(status.roadmap, defaultStatus.roadmap);
});
