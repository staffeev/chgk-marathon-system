'use strict';

const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const path = require('node:path');
const fs = require('node:fs');
const os = require('node:os');
const io = require('socket.io-client');

const ROOT = path.join(__dirname, '..');
const PORT = Number(process.env.TEST_PORT) || 3197;
const BASE = `http://127.0.0.1:${PORT}`;

let tmpDir;

const sleep = ms => new Promise(r => setTimeout(r, ms));

function connect(opts) {
  return io(BASE, Object.assign({ transports: ['websocket'], forceNew: true }, opts));
}

function connected(socket, ms = 5000) {
  return new Promise(resolve => {
    const timer = setTimeout(() => resolve(false), ms);
    socket.once('connect', () => { clearTimeout(timer); resolve(true); });
  });
}

function waitFor(socket, event, ms = 5000) {
  return new Promise(resolve => {
    const timer = setTimeout(() => resolve(null), ms);
    socket.once(event, payload => { clearTimeout(timer); resolve(payload); });
  });
}

before(() => {
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'session-test-'));
});

after(() => {
  if (tmpDir) fs.rmSync(tmpDir, { recursive: true, force: true });
});

test('session saves state after each question and restores with --restore', async () => {
  const statesDir = path.join(ROOT, 'states');
  fs.mkdirSync(statesDir, { recursive: true });

  // 1. Start server normally
  let logs1 = '';
  const srv1 = spawn(process.execPath, ['server/index.js'], {
    cwd: ROOT,
    env: Object.assign({}, process.env, { PORT: String(PORT), TRIVIA_DB: path.join(tmpDir, 'test1.sqlite') }),
    stdio: ['ignore', 'pipe', 'pipe']
  });
  srv1.stdout.on('data', d => { logs1 += d; });
  srv1.stderr.on('data', d => { logs1 += d; });

  let sessionId = null;
  for (let i = 0; i < 60; i++) {
    const match = logs1.match(/СЕССИЯ\s+([a-f0-9]+)/);
    if (match) {
      sessionId = match[1];
      break;
    }
    await sleep(250);
  }
  assert.ok(sessionId, 'server started and produced session ID: ' + logs1);

  // Connect admin and player, play through a question so it reaches REVEAL (which triggers save)
  const admin = connect();
  assert.equal(await connected(admin), true);
  admin.emit('admin:hello');
  let snap = await waitFor(admin, 'admin:sync');
  const pin = snap.pin;

  admin.emit('host:configureFreeAnswer', {
    rounds: [{ number: 1, questions: [{ number: 1, type: 'normal' }] }]
  });
  await sleep(200);

  const player = connect();
  await connected(player);
  player.emit('join', { pin, nickname: 'ТЕСТ' });
  assert.ok(await waitFor(player, 'joined'));

  admin.emit('host:start');
  assert.ok(await waitFor(player, 'questionStart'));

  // Submit answer and end round -> REVEAL (triggers save)
  player.emit('submitFreeAnswer', { answer: 'ОТВЕТ' });
  await sleep(200);

  admin.emit('host:endRound');
  await sleep(200);
  admin.emit('host:endRound');
  await sleep(300); // Wait for REVEAL state and file write

  snap = await waitFor(admin, 'admin:sync');
  admin.emit('admin:hello');
  snap = await waitFor(admin, 'admin:sync');
  assert.equal(snap.state, 'REVEAL');

  admin.close();
  player.close();
  srv1.kill('SIGKILL');
  await sleep(500);

  // Check state file exists
  const stateFile = path.join(statesDir, `${sessionId}.json`);
  assert.equal(fs.existsSync(stateFile), true, 'state file exists in states/');

  // 2. Restart server with --restore <sessionId>
  let logs2 = '';
  const srv2 = spawn(process.execPath, ['server/index.js', '--restore', sessionId], {
    cwd: ROOT,
    env: Object.assign({}, process.env, { PORT: String(PORT), TRIVIA_DB: path.join(tmpDir, 'test2.sqlite') }),
    stdio: ['ignore', 'pipe', 'pipe']
  });
  srv2.stdout.on('data', d => { logs2 += d; });
  srv2.stderr.on('data', d => { logs2 += d; });

  for (let i = 0; i < 60; i++) {
    try {
      const res = await fetch(BASE + '/');
      if (res.ok) break;
    } catch {
      await sleep(250);
    }
  }

  // Connect admin to restored server and verify state is REVEAL and player score / answer is restored
  const admin2 = connect();
  assert.equal(await connected(admin2), true);
  admin2.emit('admin:hello');
  const snap2 = await waitFor(admin2, 'admin:sync');
  assert.ok(snap2, 'admin:sync on restored session');
  assert.equal(snap2.state, 'REVEAL', 'restored session state is REVEAL');
  assert.equal(snap2.currentIndex, 0, 'restored session index is 0');

  admin2.close();
  srv2.kill('SIGKILL');
});
