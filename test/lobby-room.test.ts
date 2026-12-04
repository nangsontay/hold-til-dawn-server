import assert from 'node:assert/strict';
import test from 'node:test';
import { CLIENT_BUILD, PROTOCOL } from '../src/compatibility.js';
import { lobbyRoom } from '../src/lobby-room.js';
import type { WorkerManager, Operation, Reply } from '../src/worker-manager.js';

function setup(admit: (operation: Operation) => Promise<Reply>) {
  const cancelled: Operation[] = [];
  const manager = { directory: () => ({}), admit, cancel: (op: Operation) => { cancelled.push(op); op.cancelled = true; } };
  const RoomClass = lobbyRoom(manager as unknown as WorkerManager);
  const room = new RoomClass() as unknown as { onJoin: (client: unknown) => void; onLeave: (client: unknown) => void; request: (client: unknown, data: unknown, creator: boolean) => Promise<void> };
  const messages: { type: string; data: { code?: string } }[] = [];
  const client = { send: (type: string, data: { code?: string }) => messages.push({ type, data }) };
  room.onJoin(client);
  const request = (id: string, name = 'Player') => room.request(client, { requestId: id, name, role: 0, protocol: PROTOCOL, clientBuild: CLIENT_BUILD }, true);
  return { room, client, messages, request, cancelled };
}

test('completed requests do not exhaust the session', async () => {
  const ctx = setup(async () => ({ code: 'server_full' }));
  for (let i = 0; i < 257; i++) await ctx.request(`id-${i}`);
  assert.equal(ctx.messages.at(-2)?.data.code, 'server_full');
});

test('leaving cancels unfinished requests', async () => {
  let finish!: (reply: Reply) => void;
  const ctx = setup(() => new Promise(resolve => { finish = resolve; }));
  const pending = ctx.request('pending');
  ctx.room.onLeave(ctx.client);
  assert.equal(ctx.cancelled.length, 1);
  finish({ code: 'cancelled' });
  await pending;
});

test('names reject directional and invisible formatting characters', async () => {
  const ctx = setup(async () => ({ code: 'server_full' }));
  for (const char of ['\u061c', '\u200b', '\u200e', '\u200f', '\ufeff', '\u202a', '\u202e', '\u2060', '\u2066', '\u2069']) {
    await ctx.request(`id-${char.charCodeAt(0)}`, `A${char}B`);
    assert.equal(ctx.messages.at(-2)?.data.code, 'invalid_request');
  }
});

test('names preserve joiners and trim whitespace before validation', async () => {
  const ctx = setup(async () => ({ code: 'server_full' }));
  for (const name of ['A\u200cB', 'A\u200dB', 'Player\n', 'Player\ufeff']) {
    await ctx.request(`id-${name.length}-${name.charCodeAt(1)}`, name);
    assert.equal(ctx.messages.at(-2)?.data.code, 'server_full');
  }
});

test('leaving cancels an in-flight retry', async () => {
  let finish!: (reply: Reply) => void;
  let calls = 0;
  const ctx = setup(() => ++calls === 1 ? Promise.resolve({ code: 'reserved', ticket: {} as NonNullable<Reply['ticket']> }) :
    new Promise(resolve => { finish = resolve; }));
  await ctx.request('retry');
  const pending = ctx.request('retry');
  ctx.room.onLeave(ctx.client);
  assert.equal(ctx.cancelled.length, 1);
  finish({ code: 'cancelled' });
  await pending;
});

test('a pruned request id cannot create another operation', async () => {
  let calls = 0;
  const ctx = setup(async () => { calls++; return { code: 'server_full' }; });
  for (let i = 0; i < 257; i++) await ctx.request(`id-${i}`);
  await ctx.request('id-0');
  assert.equal(calls, 257);
  assert.equal(ctx.messages.at(-2)?.data.code, 'request_conflict');
});

test('retired request ids are bounded while existing replays still work', async () => {
  let calls = 0;
  const ctx = setup(async () => { calls++; return { code: 'server_full' }; });
  for (let i = 0; i < 256 + 4096; i++) await ctx.request(`id-${i}`);
  await ctx.request('new-id');
  assert.equal(ctx.messages.at(-2)?.data.code, 'busy');
  assert.equal(calls, 256 + 4096);
  await ctx.request('id-0');
  assert.equal(ctx.messages.at(-2)?.data.code, 'request_conflict');
  await ctx.request('id-4351');
  assert.equal(ctx.messages.at(-2)?.data.code, 'server_full');
  assert.equal(calls, 256 + 4096);
});
