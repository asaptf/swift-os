/* Terminal text → HTML. Editors write plain text; prompts, comments and
 * "OK:" markers get their colours here. */

function esc(s: string): string {
	return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function highlightLine(raw: string): string {
	const line = esc(raw);

	// shell prompt: "$ cmd"
	let m = line.match(/^(\s*)(\$)(\s)(.*)$/);
	if (m) return `${m[1]}<span class="t-prompt">${m[2]}</span>${m[3]}${m[4]}`;

	// comments, on their own line or after a gap
	m = line.match(/^(\s*|.*\s{2,})(#.*)$/);
	if (m) return `${m[1]}<span class="t-comment">${m[2]}</span>`;

	return line;
}

/** One line of a recorded kernel log, with its "OK:" marker coloured. */
export function logHTML(text: string): string {
	return esc(text).replace(/\bOK(?=:)/, '<span class="t-ok">OK</span>');
}

/** Commands and their output. */
export function terminalHTML(text: string): string {
	return text.replace(/\r\n/g, '\n').replace(/\n+$/, '').split('\n').map(highlightLine).join('\n');
}
