import { spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { chmodSync, existsSync, lstatSync, mkdirSync, readFileSync, renameSync, realpathSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const home = homedir();
const source = process.env.CODEX_HOME || join(home, '.codex');
const config = join(home, '.config/server-monitor/infrastructure-agent.json');
const root = join(home, 'Library/Application Support/ServerMonitor/Ideas');
const jobId = 'agent-ideas';
const limit = 2000;
const clean = value => value.replace(/[\p{Cc}\p{Cf}]/gu, ' ').replace(/\s+/g, ' ').trim();
const hash = value => createHash('sha256').update(value).digest('hex');

export function advice(text) {
  if (typeof text !== 'string') return;
  text = text.replaceAll("\r\n", "\n");
  const signal = /^AGENT_SIGNAL: status=(?:complete|blocked|needs-input); action=[^\r\n]+; next=[^\r\n]+; blocker=[^\r\n]+; proactive=([^;\r\n]+)$/m;
  const match = signal.exec(text);
  if (!match || !/^(?:\s*|\s*<oai-mem-citation>[\s\S]*<\/oai-mem-citation>\s*)$/.test(text.trimEnd().slice(match.index + match[0].length))) return;
  const title = clean(match[1]).slice(0, 240);
  if (!title || /^none[.!]?$/i.test(title)) return;
  const before = text.slice(0, match.index).trimEnd();
  const paragraph = before.split(/\n\s*\n/).slice(-2).join('\n');
  const detail = paragraph.match(/^(?:#+ +)?\**Proactive Advice:\**\s*([\s\S]+)$/im)?.[1] || '';
  return { title, detail: clean(detail).slice(0, 640) };
}

function atomic(path, contents) {
  const tmp = path + '.' + randomUUID();
  writeFileSync(tmp, contents, { flag: 'wx', mode: 0o600 });
  renameSync(tmp, path);
}

function schedule(enabled) {
  if (lstatSync(config).isSymbolicLink()) throw Error('Use the real supervisor configuration');
  const raw = readFileSync(config, 'utf8');
  const settings = JSON.parse(raw);
  if (![1, 2].includes(settings.schema) || !Array.isArray(settings.scheduledJobs)) throw Error('Unsupported supervisor configuration');
  const stable = "/opt/homebrew/bin/node";
  const node = existsSync(stable) && realpathSync(stable) === process.execPath ? stable : process.execPath;
  const command = ['/usr/bin/nice', '-n', '19', node,
    resolve(dirname(fileURLToPath(import.meta.url)), '../ideas-collect.js')];
  const prior = settings.scheduledJobs.find(j => j.id === jobId);
  if (prior && JSON.stringify(prior.command) !== JSON.stringify(command)) throw Error('Job ID already owned by another command');
  if (enabled === Boolean(prior)) return;
  if (enabled) settings.scheduledJobs.push({ id: jobId, command, intervalSeconds: 900,
    timeoutSeconds: 20, cpuLimitSeconds: 5, runAtStart: true, completionScope: 'local-process-group' });
  else settings.scheduledJobs = settings.scheduledJobs.filter(j => j.id !== jobId);
  if (raw !== readFileSync(config, 'utf8')) throw Error('Concurrent supervisor update');
  atomic(config, JSON.stringify(settings, null, 2) + '\n');
}

function collect(db, DatabaseSync) {
  const history = new DatabaseSync(join(source, 'thread_history_1.sqlite'), { readOnly: true });
  const state = new DatabaseSync(join(source, 'state_5.sqlite'), { readOnly: true });
  try {
    history.exec('PRAGMA query_only=ON; PRAGMA cache_size=-1024; BEGIN');
    state.exec('PRAGMA query_only=ON; PRAGMA cache_size=-512');
    const end = history.prepare('SELECT coalesce(max(rowid),0) AS n FROM thread_items').get().n;
    const cursor = db.prepare('SELECT n, anchor FROM cursor').get();
    const anchor = n => history.prepare('SELECT item_id FROM thread_items WHERE rowid=?').get(n)?.item_id;
    const valid = cursor && end >= cursor.n && cursor.anchor === anchor(cursor.n);
    const last = valid ? cursor.n : Math.max(0, end - 4096);
    const upper = Math.min(end, last + 4096);
    const project = state.prepare('SELECT cwd FROM threads WHERE id=?');
    const save = db.prepare('INSERT OR IGNORE INTO ideas VALUES(?,?,?,?,?,?,?,?)');
    // Overlap covers messages finalized in place. Read no tool output or user content.
    const rows = history.prepare(`SELECT rowid AS n,thread_id,item_id,created_at_ms,item_json
      FROM thread_items WHERE rowid>? AND rowid<=? AND item_type='agentMessage'
      AND completed_at_ms IS NOT NULL AND length(cast(item_json AS blob))<=131072
      AND instr(item_json,'proactive=')>0 ORDER BY rowid`);
    let added = 0;
    for (const row of rows.iterate(Math.max(0, last - 64), upper)) {
      const message = JSON.parse(row.item_json);
      if (message.phase !== 'final_answer' || message.type !== 'agentMessage') continue;
      const idea = advice(message.text);
      if (!idea) continue;
      const folder = project.get(row.thread_id)?.cwd;
      const label = folder && folder !== home ? clean(basename(folder)).slice(0, 80) : 'General';
      const key = hash(row.thread_id + '\n' + row.item_id);
      const group = hash(idea.title.toLowerCase().replace(/[.!?]+$/, ''));
      added += save.run(key, group, row.created_at_ms, label, row.thread_id, row.item_id, idea.title, idea.detail).changes;
    }
    if (upper !== cursor?.n || !valid) {
      db.exec('DELETE FROM cursor');
      db.prepare('INSERT INTO cursor VALUES(?,?)').run(upper, anchor(upper) ?? null);
    }
    if (added) db.exec(`DELETE FROM ideas WHERE key IN (SELECT key FROM ideas ORDER BY at DESC,key LIMIT -1 OFFSET ${limit});
      DELETE FROM decisions WHERE topic NOT IN (SELECT topic FROM ideas)`);
    console.log(JSON.stringify({ added, advanced: upper-last, pending: end-upper }));
  } finally { history.close(); state.close(); }
}

export async function ideasCommand(action = 'list', query = '', options = {}) {
  process.umask(0o077);
  if (action === 'disable') return schedule(false);
  const { DatabaseSync } = await import('node:sqlite');
  mkdirSync(root, { recursive: true, mode: 0o700 });
  if (!lstatSync(root).isDirectory()) throw Error('Unsafe inbox path');
  chmodSync(root, 0o700);
  const path = join(root, 'inbox.sqlite');
  if (existsSync(path) && !lstatSync(path).isFile()) throw Error('Unsafe inbox database');
  const db = new DatabaseSync(path);
  try {
    db.exec(`PRAGMA busy_timeout=1000; PRAGMA trusted_schema=OFF; BEGIN IMMEDIATE;
      CREATE TABLE IF NOT EXISTS cursor(n INTEGER,anchor TEXT);
      CREATE TABLE IF NOT EXISTS ideas(key TEXT PRIMARY KEY,topic TEXT,at INTEGER,project TEXT,thread TEXT,item TEXT,title TEXT,detail TEXT);
      CREATE TABLE IF NOT EXISTS decisions(topic TEXT PRIMARY KEY,state TEXT);`);
    if (['collect','enable'].includes(action)) collect(db, DatabaseSync);
    else if (['save','dismiss','restore'].includes(action)) {
      if (!/^[a-f0-9]{10}$/.test(query)) throw Error('Use the ten-character idea ID');
      const matches = db.prepare('SELECT DISTINCT topic FROM ideas WHERE substr(topic,1,10)=?').all(query);
      if (matches.length !== 1) throw Error('Unknown or ambiguous idea');
      db.prepare('INSERT OR REPLACE INTO decisions VALUES(?,?)').run(matches[0].topic,
        { save: 'saved', dismiss: 'dismissed', restore: 'new' }[action]);
    } else if (['list','search','brief','open'].includes(action)) {
      const rows = db.prepare(`WITH ranked AS (SELECT *,row_number() OVER(PARTITION BY topic ORDER BY at DESC,key) AS r FROM ideas),
        totals AS (SELECT topic,count(DISTINCT thread) AS mentions,group_concat(DISTINCT project) AS projects FROM ideas GROUP BY topic)
        SELECT substr(topic,1,10) AS id,title,detail,projects,mentions,at,thread,item,coalesce(state,'new') AS state
        FROM ranked JOIN totals USING(topic) LEFT JOIN decisions USING(topic)
        WHERE r=1 AND (? OR coalesce(state,'new')!='dismissed') AND topic IN
        (SELECT topic FROM ideas WHERE instr(lower(title||' '||detail||' '||project||' '||substr(topic,1,10)),lower(?)))
        ORDER BY ${action === 'brief' ? 'mentions DESC,' : ''} at DESC LIMIT ?`)
        .all(Number(Boolean(options.all)),query,action === 'brief' ? 3 : action === 'open' || options.json ? limit : 30);
      if (action === 'open') openInbox(rows);
      else if (options.json) console.log(JSON.stringify(rows));
      else console.log(rows.map(r => r.id+'  '+r.projects+' · '+r.mentions+' threads · '+r.state+'\n  '+r.title+'\n  '+r.detail).join('\n\n') || 'No matching ideas');
    } else throw Error('Unknown ideas action');
    db.exec('COMMIT');
    if (action === 'enable') schedule(true);
  } finally { db.close(); }
}

function openInbox(rows) {
  const html = readFileSync(new URL('./ideas.html', import.meta.url), 'utf8');
  const output = join(root, 'inbox.html');
  const cards = rows.map(({ id,title,detail,projects,mentions,at,state }) =>
    ({ id,title,detail,projects,mentions,at,state }));
  atomic(output, html.replace('/*DATA*/', () => JSON.stringify(cards).replaceAll('<', '\\u003c')));
  if (spawnSync('/usr/bin/open', [output]).status !== 0) throw Error('Could not open local inbox');
}
