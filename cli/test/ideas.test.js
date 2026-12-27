import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, writeFileSync, readFileSync, rmSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

test('isolated collector, schedule, duplicates and decisions', async t => {
  if (+process.versions.node.split('.')[0] < 24) return t.skip('requires built-in SQLite');
  const { DatabaseSync } = await import('node:sqlite');
  const home = mkdtempSync(join(tmpdir(), 'ideas-'));
  t.after(() => rmSync(home, {recursive:true,force:true}));
  const dir = join(home,'.config/server-monitor');
  mkdirSync(dir,{recursive:true});
  const config = join(dir,'infrastructure-agent.json');
  const original = {schema:2, scheduledJobs:[{id:'other'}], persistentChildren:[]};
  writeFileSync(config, JSON.stringify(original));
  const history = new DatabaseSync(join(home,'thread_history_1.sqlite'));
  const state = new DatabaseSync(join(home,'state_5.sqlite'));
  state.exec("CREATE TABLE threads(id,cwd);INSERT INTO threads VALUES('one','/sample/Example')");
  state.close();
  history.exec('CREATE TABLE thread_items(thread_id,item_id,item_type,item_json,created_at_ms,completed_at_ms)');
  let n=0;
  function add(thread, title, phase='final_answer', type='agentMessage') {
    const text = 'Private answer\n\n**Proactive Advice:** Try batching.\n\nAGENT_SIGNAL: status=complete; action=done; next=none; blocker=none; proactive='+title;
    history.prepare('INSERT INTO thread_items VALUES(?,?,?,?,?,?)').run(thread,String(++n),type,JSON.stringify({text,phase,type}),n,n);
  }
  const run=(...args)=>execFileSync(process.execPath,['bin/sm','ideas',...args],
    {env:{...process.env,HOME:home,CODEX_HOME:home},encoding:'utf8'});
  add('one','None'); add('one','Ignore','commentary'); add('one','Ignore','final_answer','userMessage');
  add('one','Batch writes');
  assert.equal(JSON.parse(run('enable')).added,1);
  assert.equal(JSON.parse(run('enable')).added,0);
  assert.equal(JSON.parse(readFileSync(config)).scheduledJobs.length,2);
  add('two','Batch writes');
  assert.equal(JSON.parse(run('collect')).added,1);
  const [row]=JSON.parse(run('search','Example','--json'));
  assert.equal(row.mentions,2);
  assert.equal(row.detail,'Try batching.');
  run('save',row.id);
  assert.equal(JSON.parse(run('brief','--json'))[0].state,'saved');
  run('dismiss',row.id);
  assert.deepEqual(JSON.parse(run('list','--json')),[]);
  run('restore',row.id);
  assert.equal(JSON.parse(run('list','--json')).length,1);
  run('disable');
  assert.deepEqual(JSON.parse(readFileSync(config)),original);
  assert.equal(statSync(join(home,'Library/Application Support/ServerMonitor/Ideas/inbox.sqlite')).mode&0o777,0o600);
  history.close();
});
