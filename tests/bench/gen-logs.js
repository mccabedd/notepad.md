#!/usr/bin/env node
// Deterministic log fixtures for the Advanced Find / log-analysis benchmark (BENCHMARK.md).
// Nothing here is committed except this script: the files are generated into a folder you choose,
// byte for byte the same on every run (fixed seed, no clock, no locale).
//
//   node tests/bench/gen-logs.js <out-dir> [--set default|all|<name,...>]
//
// Sizes are decimal megabytes (1 MB = 1,000,000 bytes), so the 100 MB file stays under the app's
// 100 MiB open limit. Each file is cut at the first line end at or past its size.
'use strict';
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

function rng(seed) {
  // mulberry32
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const p2 = (n) => String(n).padStart(2, '0');
const p3 = (n) => String(n).padStart(3, '0');
const MON = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const T0 = Date.UTC(2026, 11, 4, 0, 0, 0); // 2026-12-04 00:00:00 (UTC, written without a zone)

function clock(r) {
  let t = T0;
  return () => {
    t += Math.floor(r() * 900); // 0..0.9 s per entry: ~10 MB spans a few hours
    const d = new Date(t);
    return { y: d.getUTCFullYear(), mo: d.getUTCMonth() + 1, d: d.getUTCDate(), h: d.getUTCHours(), mi: d.getUTCMinutes(), s: d.getUTCSeconds(), ms: d.getUTCMilliseconds() };
  };
}
const pick = (r, a) => a[Math.floor(r() * a.length)];
const WORDS = 'study channel upload scoring device battery signal impedance export report patient queue job retry block session cache index montage epoch event marker sensor buffer sample'.split(' ');
const sentence = (r, n) => Array.from({ length: n }, () => pick(r, WORDS)).join(' ');
function level(r, errRate) {
  const x = r();
  if (x < errRate) return 'error';
  if (x < errRate * 2.5) return 'warning';
  if (x < 0.85) return 'info';
  return 'debug';
}

// Each generator returns { header, line(i) } where line(i) may contain several physical lines.
const GEN = {
  // Recording-device log, read by the "Recording (bench)" custom layout.
  recording(r, o) {
    const now = clock(r);
    const L = { error: 'E', warning: 'W', info: 'I', debug: 'D' };
    return {
      line() {
        const t = now();
        const lv = level(r, o.err);
        let s = '[' + p2(t.d) + '.' + p2(t.mo) + '.' + t.y + ' ' + p2(t.h) + ':' + p2(t.mi) + ':' + p2(t.s) + '] REC-' + (1 + Math.floor(r() * 40)) + ' ' + L[lv] + ': ' + sentence(r, 4 + Math.floor(r() * 8));
        if (o.multi && r() < o.multi) s += '\n  detail: ' + sentence(r, 6) + '\n  detail: ' + sentence(r, 5);
        return s;
      },
    };
  },
  // Java-style application log; multiline variant adds stack traces.
  app(r, o) {
    const now = clock(r);
    const LV = { error: 'ERROR', warning: 'WARN ', info: 'INFO ', debug: 'DEBUG' };
    const cls = ['c.e.scoring.ScoringService', 'c.e.scoring.queue.JobQueue', 'c.e.scoring.io.EdfReader', 'c.e.scoring.config.ConfigLoader', 'c.e.upload.Uploader'];
    return {
      line(i) {
        const t = now();
        const lv = level(r, o.err);
        let s = p2(t.d) + '-' + p2(t.mo) + '-' + t.y + ' ' + p2(t.h) + ':' + p2(t.mi) + ':' + p2(t.s) + '.' + p3(t.ms) + ' [pool-1-thread-' + (1 + Math.floor(r() * 8)) + '] ' + LV[lv] + ' ' + pick(r, cls) + ' - ' + sentence(r, 5 + Math.floor(r() * 10));
        if (o.long && r() < o.long) s += ' ' + 'x'.repeat(20000 + Math.floor(r() * 180000));
        if (o.multi && lv === 'error' && r() < o.multi * 3) {
          s += '\njava.io.IOException: ' + sentence(r, 4);
          for (let k = 0; k < 6 + Math.floor(r() * 10); k++) s += '\n\tat ' + pick(r, cls) + '.m' + Math.floor(r() * 50) + '(' + pick(r, cls).split('.').pop() + '.java:' + Math.floor(r() * 900) + ')';
        }
        return s;
      },
    };
  },
  syslog(r, o) {
    const now = clock(r);
    const procs = ['systemd', 'kernel', 'sshd', 'recorder-agent', 'cron', 'nginx'];
    const PRI = { error: '<3>', warning: '<4>', info: '<6>', debug: '<7>' };
    return {
      line() {
        const t = now();
        if (o.invalid && r() < o.invalid) {
          const k = r();
          if (k < 0.4) return '-- garbage line ' + Math.floor(r() * 1e9).toString(36) + ' ' + sentence(r, 3);
          if (k < 0.7) return 'Foo 99 99:99:99 recsrv01 ' + pick(r, procs) + '[' + Math.floor(r() * 9999) + ']: invalid date ' + sentence(r, 3);
          return '';
        }
        const lv = level(r, o.err);
        const day = String(t.d).padStart(2, ' ');
        return MON[t.mo - 1] + ' ' + day + ' ' + p2(t.h) + ':' + p2(t.mi) + ':' + p2(t.s) + ' recsrv0' + (1 + Math.floor(r() * 4)) + ' ' + pick(r, procs) + '[' + (1000 + Math.floor(r() * 9000)) + ']: ' + PRI[lv] + sentence(r, 4 + Math.floor(r() * 9));
      },
    };
  },
  web(r, o) {
    const now = clock(r);
    const paths = ['/portal/login', '/portal/studies', '/api/v2/studies', '/api/v2/upload', '/static/app.js', '/wp-login.php'];
    return {
      line() {
        const t = now();
        const x = r();
        const status = x < o.err ? 500 + Math.floor(r() * 4) : x < o.err * 2.5 ? pick(r, [404, 403, 429]) : pick(r, [200, 200, 200, 302, 304]);
        const ip = o.distinct ? '10.' + Math.floor(r() * 256) + '.' + Math.floor(r() * 256) + '.' + Math.floor(r() * 256) : '192.0.2.' + (1 + Math.floor(r() * 40));
        const url = o.distinct ? pick(r, paths) + '/' + Math.floor(r() * 1e9).toString(36) + '?q=' + Math.floor(r() * 1e9) : pick(r, paths) + (r() < 0.5 ? '?page=' + Math.floor(r() * 20) : '');
        return ip + ' - ' + (r() < 0.3 ? 'user' + Math.floor(r() * (o.distinct ? 100000 : 30)) : '-') + ' [' + p2(t.d) + '/' + MON[t.mo - 1] + '/' + t.y + ':' + p2(t.h) + ':' + p2(t.mi) + ':' + p2(t.s) + ' +0000] "' + pick(r, ['GET', 'GET', 'POST', 'PUT']) + ' ' + url + ' HTTP/1.1" ' + status + ' ' + Math.floor(r() * 90000) + ' "-" "Mozilla/5.0 (Windows NT 10.0; Win64; x64) bench/' + Math.floor(r() * 9) + '"';
      },
    };
  },
  jsonl(r, o) {
    const now = clock(r);
    const loggers = ['api.server', 'db.pool', 'auth', 'health', 'upload'];
    return {
      line() {
        const t = now();
        const lv = level(r, o.err);
        const e = { ts: t.y + '-' + p2(t.mo) + '-' + p2(t.d) + 'T' + p2(t.h) + ':' + p2(t.mi) + ':' + p2(t.s) + '.' + p3(t.ms) + 'Z', level: lv === 'warning' ? 'warn' : lv, logger: pick(r, loggers), msg: sentence(r, 3 + Math.floor(r() * 6)) };
        if (r() < 0.6) e.request_id = Math.floor(r() * 0xffffffff).toString(16).padStart(8, '0');
        if (r() < 0.4) e.user = 'user' + Math.floor(r() * 5000);
        if (r() < 0.3) e.latency_ms = Math.floor(r() * 6000);
        return JSON.stringify(e);
      },
    };
  },
  iis(r, o) {
    const now = clock(r);
    return {
      header: '#Software: Microsoft Internet Information Services 10.0\n#Version: 1.0\n#Date: 2026-12-04 00:00:00\n#Fields: date time s-ip cs-method cs-uri-stem cs-uri-query s-port cs-username c-ip cs(User-Agent) cs(Referer) sc-status sc-substatus sc-win32-status time-taken',
      line() {
        const t = now();
        const x = r();
        const st = x < o.err ? 500 : x < o.err * 2.5 ? 404 : 200;
        return t.y + '-' + p2(t.mo) + '-' + p2(t.d) + ' ' + p2(t.h) + ':' + p2(t.mi) + ':' + p2(t.s) + ' 10.0.0.5 ' + pick(r, ['GET', 'POST']) + ' /portal/api/' + pick(r, WORDS) + ' ' + (r() < 0.5 ? 'page=' + Math.floor(r() * 9) : '-') + ' 443 ' + (r() < 0.3 ? 'EXAMPLE\\user' + Math.floor(r() * 50) : '-') + ' 192.0.2.' + Math.floor(r() * 250) + ' Mozilla/5.0+(Windows+NT+10.0) - ' + st + ' 0 0 ' + Math.floor(r() * 3000);
      },
    };
  },
  csv(r, o) {
    const now = clock(r);
    const LV = { error: 'Error', warning: 'Warning', info: 'Information', debug: 'Information' };
    return {
      header: 'Level,Date and Time,Source,Event ID,Task Category,Message',
      line() {
        const t = now();
        const lv = level(r, o.err);
        const h12 = t.h % 12 || 12;
        let msg = sentence(r, 4 + Math.floor(r() * 8)) + '.';
        if (r() < 0.05) msg += '\nChannel: ' + pick(r, WORDS) + '\nReason: ' + sentence(r, 5);
        return LV[lv] + ',' + t.mo + '/' + t.d + '/' + t.y + ' ' + h12 + ':' + p2(t.mi) + ':' + p2(t.s) + ' ' + (t.h < 12 ? 'AM' : 'PM') + ',' + pick(r, ['ScoringService', 'Service Control Manager', 'Recorder Upload Agent']) + ',' + (1000 + Math.floor(r() * 50)) + ',None,"' + msg + '"';
      },
    };
  },
  // A user-defined layout unlike the built-in ones: pipe-separated, ISO time with milliseconds.
  custom(r, o) {
    const now = clock(r);
    const L = { error: 'FAIL', warning: 'WARN', info: 'OK', debug: 'TRACE' };
    return {
      line() {
        const t = now();
        return t.y + '-' + p2(t.mo) + '-' + p2(t.d) + 'T' + p2(t.h) + ':' + p2(t.mi) + ':' + p2(t.s) + '.' + p3(t.ms) + '|node-' + Math.floor(r() * 64) + '|' + L[level(r, o.err)] + '|' + sentence(r, 4 + Math.floor(r() * 8));
      },
    };
  },
};

// The fixture set. name -> [generator, megabytes, options]. Error rate is 4% unless stated.
const FORMATS = ['recording', 'app', 'syslog', 'web', 'jsonl', 'iis', 'csv', 'custom'];
const SET = {};
for (const f of FORMATS) for (const mb of [1, 10]) SET[f + '-' + mb + 'mb'] = [f, mb, {}];
for (const f of ['syslog', 'jsonl', 'csv']) for (const mb of [25, 50, 100]) SET[f + '-' + mb + 'mb'] = [f, mb, {}];
SET['app-longlines-10mb'] = ['app', 10, { long: 0.002 }]; // ~1 line in 500 is 20-200 KB long
SET['syslog-errors-10mb'] = ['syslog', 10, { err: 0.3 }]; // 30% errors, 45% warnings
SET['app-multiline-10mb'] = ['app', 10, { err: 0.15, multi: 0.3 }]; // stack traces under most errors
SET['recording-multiline-10mb'] = ['recording', 10, { multi: 0.25 }];
SET['web-distinct-10mb'] = ['web', 10, { distinct: true }]; // every URL / client / user distinct
SET['syslog-invalid-10mb'] = ['syslog', 10, { invalid: 0.2 }]; // 20% garbage, bad dates, blank lines
const EXT = { jsonl: '.jsonl', csv: '.csv.log' };

function generate(name, out) {
  const [g, mb, o] = SET[name];
  const opts = { err: 0.04, ...o };
  const seed = parseInt(crypto.createHash('sha256').update(name).digest('hex').slice(0, 8), 16);
  const gen = GEN[g](rng(seed), opts);
  const target = mb * 1e6;
  const file = path.join(out, 'bench-' + name + (EXT[g] || '.log'));
  const fd = fs.openSync(file, 'w');
  const hash = crypto.createHash('sha256');
  let size = 0;
  let buf = [];
  let bl = 0;
  const flush = () => {
    const b = Buffer.from(buf.join(''), 'utf8');
    fs.writeSync(fd, b);
    hash.update(b);
    buf = [];
    bl = 0;
  };
  if (gen.header) {
    buf.push(gen.header + '\n');
    size += Buffer.byteLength(gen.header) + 1;
  }
  let entries = 0;
  while (size < target) {
    const l = gen.line(entries) + '\n';
    const n = Buffer.byteLength(l);
    if (size + n > target && size > target * 0.999) break;
    buf.push(l);
    size += n;
    bl += n;
    entries++;
    if (bl > 4e6) flush();
  }
  flush();
  fs.closeSync(fd);
  return { file, bytes: size, entries, sha256: hash.digest('hex') };
}

const args = process.argv.slice(2);
const out = args[0];
if (!out) {
  console.error('usage: node gen-logs.js <out-dir> [--set default|all|<name,...>]');
  process.exit(2);
}
const si = args.indexOf('--set');
const want = si > 0 ? args[si + 1] : 'all';
const names = want === 'all' || want === 'default' ? Object.keys(SET) : want.split(',');
for (const n of names) if (!SET[n]) throw new Error('unknown fixture ' + n + '; known: ' + Object.keys(SET).join(', '));
fs.mkdirSync(out, { recursive: true });
const manifest = [];
for (const n of names) {
  const m = generate(n, out);
  manifest.push({ name: n, ...m, file: path.basename(m.file) });
  console.log(n.padEnd(28), String(m.bytes).padStart(10), String(m.entries).padStart(9), m.sha256.slice(0, 16));
}
fs.writeFileSync(path.join(out, 'manifest.json'), JSON.stringify(manifest, null, 1));
