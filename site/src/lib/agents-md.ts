export type ExitCode = { status: number; meaning: string; codes: string[] };

export function parseExitCodes(md: string): ExitCode[] {
  const section = md.split(/^## /m).find((part) => part.startsWith('Exit codes\n'));
  const rows: { status: number; text: string }[] = [];
  for (const line of (section ?? '').split('\n')) {
    const start = line.match(/^ {4}(\d+)\s+(\S.*)$/);
    const more = line.match(/^ {5,}(\S.*)$/);
    if (start) rows.push({ status: Number(start[1]), text: start[2] });
    else if (more && rows.length) rows[rows.length - 1].text += ` ${more[1]}`;
    else if (line.trim() && rows.length) break;
  }
  if (!rows.length) throw new Error('no indented table under "## Exit codes"');
  return rows.map(({ status, text }) => ({
    status,
    meaning: text.replace(/\s*\[[^\]]*\]/g, '').replace(/\s+/g, ' ').trim(),
    codes: [...text.matchAll(/\[([^\]]*)\]/g)].flatMap((m) => m[1].split(',').map((c) => c.trim())),
  }));
}
