/* The recorded boot, played into an xterm.js terminal when the in-browser VM
 * cannot run. The text is docs/assets/boot.log up to the first shell command;
 * only the timing is invented. */

import type { Terminal } from '@xterm/xterm';
import transcript from '../../../../../../docs/assets/boot.log?raw';

const log = transcript.trimEnd().split('\n');
const firstCommand = log.findIndex((line) => line.startsWith('# '));

const LINE_DELAY_MS = 45;

/** What a command printed in the recorded session, or null if it was not run. */
export function recordedOutput(command: string): string[] | null {
	const start = log.indexOf(`# ${command}`);
	if (start < 0) return null;
	const length = log.slice(start + 1).findIndex((line) => line.startsWith('#'));
	return log
		.slice(start + 1, length < 0 ? undefined : start + 1 + length)
		.filter((line) => !line.startsWith('M11d: exec'));
}

/** Commands typed in the recorded session, in order. */
export const recordedCommands = log
	.filter((line) => line.startsWith('# '))
	.map((line) => line.slice(2).trim())
	.filter(Boolean);

/** Play the boot into a terminal. Resolves at the shell prompt or when aborted. */
export async function playRecording(term: Terminal, signal: { aborted: boolean }): Promise<void> {
	for (const line of log.slice(0, firstCommand)) {
		if (signal.aborted) return;
		term.write(line + '\r\n');
		await new Promise((r) => setTimeout(r, LINE_DELAY_MS));
	}
	if (!signal.aborted) term.write('# ');
}
