/* A small simulated shell for the recorded boot on /try. It repeats what a few
 * commands printed in the recorded session, so it is not a running system; the
 * page says so. The real in-browser VM (boot.ts) talks to the guest instead. */

import type { Terminal } from '@xterm/xterm';
import { recordedCommands, recordedOutput } from './recording';

const PROMPT = '# ';
const NL = '\r\n';

const HELP = [
	'This is a recording. It can repeat these commands:',
	...recordedCommands.map((c) => `  ${c}`),
	'  echo TEXT, clear, help'
].join(NL);

/** Returns command output (CRLF-joined), '' for a bare prompt, or the sentinel
 *  '\x0c' to clear the screen. */
function run(input: string): string {
	const line = input.trim().replace(/\s+/g, ' ');
	if (!line) return '';
	if (line === 'help') return HELP;
	if (line === 'clear') return '\x0c';
	if (line === 'echo' || line.startsWith('echo ')) return line.slice(5);
	return recordedOutput(line)?.join(NL) ?? `${line}: not in this recording (try help)`;
}

/** Attach the simulated shell to the terminal. Returns a disposer. */
export function attachDemoShell(term: Terminal): () => void {
	let line = '';
	const history: string[] = [];
	let hist = 0;

	const redraw = (next: string) => {
		// clear current line, reprint prompt + buffer
		term.write('\r\x1b[K' + PROMPT + next);
		line = next;
	};

	// The recorded boot leaves a fresh prompt on screen; say what can be typed.
	term.write(`help${NL}${HELP}${NL}${PROMPT}`);
	term.focus();

	const sub = term.onData((data: string) => {
		// history navigation (whole escape sequences)
		if (data === '\x1b[A') {
			if (history.length && hist > 0) redraw(history[--hist]);
			return;
		}
		if (data === '\x1b[B') {
			if (hist < history.length - 1) redraw(history[++hist]);
			else {
				hist = history.length;
				redraw('');
			}
			return;
		}
		if (data === '\x1b[C' || data === '\x1b[D') return; // ignore left/right
		// Swallow any other escape sequence (Insert/Home/PageUp/F-keys, bracketed
		// paste, …) so its bytes never leak into the line buffer.
		if (data.charCodeAt(0) === 27) return;

		for (const ch of data) {
			const code = ch.charCodeAt(0);
			if (ch === '\r' || ch === '\n') {
				term.write(NL);
				const out = run(line);
				if (out === '\x0c') {
					term.clear();
				} else if (out) {
					term.write(out + NL);
				}
				if (line.trim()) history.push(line.trim());
				hist = history.length;
				line = '';
				term.write(PROMPT);
			} else if (code === 127 || ch === '\b') {
				if (line.length) {
					line = line.slice(0, -1);
					term.write('\b \b');
				}
			} else if (code === 3) {
				term.write('^C' + NL + PROMPT);
				line = '';
			} else if (code === 12) {
				term.clear();
				term.write(PROMPT + line);
			} else if (code >= 32) {
				line += ch;
				term.write(ch);
			}
		}
	});

	return () => sub.dispose();
}
