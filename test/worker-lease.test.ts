import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { EventEmitter } from 'node:events';
import { readConfig } from '../src/config.js';
import { WorkerManager } from '../src/worker-manager.js';
import { sign } from '../src/worker-control.js';
import { readLease, writeLease } from '../src/worker-process.js';

test('invalid worker leases are preserved and slots recover', () => {
  for (const content of ['', '{invalid', JSON.stringify({ roomId: 'room' })]) {
    const dir = mkdtempSync(join(tmpdir(), 'htd-lease-'));
    try {
      const key = join(dir, 'key');
      writeFileSync(key, 'a'.repeat(64), { mode: 0o600 });
      const config = readConfig({ WORKER_EXECUTABLE: process.execPath, WORKER_STATE_DIR: dir, ADMISSION_SECRET_FILE: key });
      const path = join(dir, 'worker-7778.json');
      writeFileSync(path, content);
      const manager = new WorkerManager(config, async () => ({ busy: false }));
      const slots = (manager as unknown as { slots: { status: string; lease?: unknown }[] }).slots;
      assert.equal(slots[0].status, 'recovering');
      assert.equal(slots[0].lease, undefined);
      const invalid = readdirSync(dir).filter(name => /^worker-7778\.json\.invalid-\d+-/.test(name));
      assert.equal(invalid.length, 1, 'Invalid lease should be moved aside');
      assert.equal(readFileSync(join(dir, invalid[0]), 'utf8'), content);
      assert.doesNotThrow(() => writeLease(config, 7778));
      const lease = { roomId: 'room', generation: 'generation', name: 'name', launchDeadline: 1, creatorExpiry: 2 };
      writeLease(config, 7778, lease);
      assert.deepEqual(readLease(config, 7778), lease);
      assert.equal(statSync(path).mode & 0o777, 0o600);
      mkdirSync(join(dir, 'worker-7779.json'));
      assert.throws(() => readLease(config, 7779), /Cannot read worker lease/);
      assert.throws(() => writeLease(config, 7779));
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
});

test('recovery allows a worker to reconnect after a short stall', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'htd-lease-'));
  try {
    const key = join(dir, 'key');
    writeFileSync(key, 'a'.repeat(64), { mode: 0o600 });
    const config = readConfig({ WORKER_EXECUTABLE: process.execPath, WORKER_STATE_DIR: dir, ADMISSION_SECRET_FILE: key });
    writeLease(config, 7778, { roomId: 'room', generation: 'generation', name: 'name', launchDeadline: 1, creatorExpiry: 2 });
    const manager = new WorkerManager(config, async () => ({ busy: true, pid: 12345 }));
    const internal = manager as unknown as { listener: EventEmitter & { listen: () => void }; timer: NodeJS.Timeout; recoverUntil: number; slots: { stopAt?: number; recoverAt: number }[]; tickSlot: (slot: unknown) => Promise<void> };
    internal.listener.listen = () => { queueMicrotask(() => internal.listener.emit('listening')); };
    await manager.start();
    clearInterval(internal.timer);
    internal.recoverUntil -= 4800;
    internal.slots[0].recoverAt -= 4800;
    await internal.tickSlot(internal.slots[0]);
    assert.equal(internal.slots[0].stopAt, undefined);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('an authenticated handshake protects a worker while ownership is checked', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'htd-lease-'));
  try {
    const key = join(dir, 'key');
    writeFileSync(key, 'a'.repeat(64), { mode: 0o600 });
    const config = readConfig({ WORKER_EXECUTABLE: process.execPath, WORKER_STATE_DIR: dir, ADMISSION_SECRET_FILE: key });
    writeLease(config, 7778, { roomId: 'room', generation: 'generation', name: 'name', launchDeadline: 1, creatorExpiry: 2 });
    let finish!: (owner: { busy: boolean; pid: number }) => void;
    const manager = new WorkerManager(config, () => new Promise(resolve => { finish = resolve; }));
    const internal = manager as unknown as { accept: (socket: unknown) => void; recoverUntil: number; slots: { stopAt?: number }[]; tickSlot: (slot: unknown) => Promise<void> };
    const socket = Object.assign(new EventEmitter(), { destroyed: false, writableLength: 0,
      setNoDelay() {}, setTimeout() {}, write() {}, destroy() {} });
    socket.destroy = () => { socket.destroyed = true; socket.emit('close'); };
    internal.accept(socket);
    const body = Buffer.from(JSON.stringify({ pid: 12345, reportSequence: 0, nonce: 'a'.repeat(64) })).toString('base64');
    const fields = ['1', 'worker', 'room', 'generation', '7778', '1', 'hello', body];
    const record = Buffer.from(JSON.stringify([...fields, sign(config.hostKey, ['hold-til-dawn/control', ...fields]).toString('hex')]));
    const header = Buffer.alloc(4); header.writeUInt32BE(record.length);
    socket.emit('data', Buffer.concat([header, record]));
    internal.recoverUntil = performance.now() - 1;
    const tick = internal.tickSlot(internal.slots[0]);
    finish({ busy: true, pid: 12345 });
    await tick;
    assert.equal(internal.slots[0].stopAt, undefined);
    socket.destroy();
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('unregistered leased workers are closed after recovery grace', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'htd-lease-'));
  try {
    const key = join(dir, 'key');
    writeFileSync(key, 'a'.repeat(64), { mode: 0o600 });
    const config = readConfig({ WORKER_EXECUTABLE: process.execPath, WORKER_STATE_DIR: dir, ADMISSION_SECRET_FILE: key });
    writeLease(config, 7778, { roomId: 'room', generation: 'generation', name: 'name', launchDeadline: 1, creatorExpiry: 2 });
    const manager = new WorkerManager(config, async () => ({ busy: true, pid: 12345 }));
    const internal = manager as unknown as { slots: { stopAt?: number }[]; recoverUntil: number; tickSlot: (slot: unknown) => Promise<void> };
    internal.recoverUntil = performance.now() - 1;
    await internal.tickSlot(internal.slots[0]);
    assert.notEqual(internal.slots[0].stopAt, undefined);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
