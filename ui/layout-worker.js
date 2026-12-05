/* Runs the pattern of one of your log layouts over lines of a log, away from the window's thread.
 * A layout's pattern is untrusted (typed, imported or edited by hand) and a JavaScript regular
 * expression cannot be interrupted once it starts: a pattern such as /^(\w+\s?)*$/ can backtrack
 * for minutes on one line. Here it can only stall this worker, and find.js terminates the worker
 * when it stops sending heartbeats (see runLayoutJob).
 *
 * In:  { source, flags, names, named, lines, mode: 'test' | 'groups', max }
 * Out: { beat: lines done } now and then, then { done: true, hits, start, vals } or { error }.
 *      In 'groups' mode start[i] is -1 when line i doesn't fit, otherwise the index in vals of its
 *      first field (names.length fields in a row). Flat arrays copy back far faster than one object
 *      per line (see runLayoutJob, which turns them back into fields per line).
 */
self.onmessage = (ev) => {
  const { source, flags, names, named, lines, mode, max } = ev.data;
  let re;
  try {
    re = new RegExp(source, String(flags || '').replace(/[gy]/g, ''));
  } catch (e) {
    self.postMessage({ error: String((e && e.message) || e) });
    return;
  }
  const cap = max || 4000;
  const groups = mode === 'groups';
  const start = groups ? new Int32Array(lines.length).fill(-1) : null;
  const vals = [];
  let hits = 0;
  let last = Date.now();
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const m = re.exec(line.length > cap ? line.slice(0, cap) : line);
    if (m) {
      hits++;
      if (groups) {
        start[i] = vals.length;
        if (named) {
          const g = m.groups || {};
          for (const nm of names) vals.push(g[nm] === undefined ? '' : g[nm]);
        } else for (let x = 0; x < names.length; x++) vals.push(m[x + 1] === undefined ? '' : m[x + 1]);
      }
    }
    const now = Date.now();
    if (now - last >= 100) {
      last = now;
      self.postMessage({ beat: i + 1 });
    }
  }
  if (groups) self.postMessage({ done: true, hits, start, vals }, [start.buffer]);
  else self.postMessage({ done: true, hits });
};
