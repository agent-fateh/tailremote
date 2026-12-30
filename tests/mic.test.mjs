import assert from 'node:assert/strict';
import test from 'node:test';
import { micArmMessage, micAudioMessage, micControlMessage, micErrorKey, micStateErrorKey } from '../web/mic.js';

test('mic control message is [0x21, on, reason]', () => {
  assert.deepEqual([...micControlMessage(true)], [0x21, 1, 0]);
  assert.deepEqual([...micControlMessage(false, 1)], [0x21, 0, 1]);
});

test('mic audio message is 964 bytes: type, version, sequence LE, 960 PCM bytes', () => {
  const pcm = new Int16Array(480).map((_, i) => i - 240);
  const msg = micAudioMessage(0x1234, pcm);
  assert.equal(msg.length, 964);
  assert.equal(msg[0], 0x20);
  assert.equal(msg[1], 0);
  assert.equal(msg[2], 0x34);
  assert.equal(msg[3], 0x12);
  const out = new Int16Array(msg.buffer.slice(4, 964));
  assert.deepEqual([...out], [...pcm]);
});

test('mic error keys', () => {
  assert.equal(micErrorKey({ name: 'NotAllowedError' }), 'mic.denied');
  assert.equal(micErrorKey({ name: 'NotFoundError' }), 'mic.noDevice');
  assert.equal(micErrorKey(new Error('x')), 'mic.failed');
  assert.equal(micStateErrorKey(2), 'mic.noDriver');
  assert.equal(micStateErrorKey(4), 'mic.inUse');
  assert.equal(micStateErrorKey(3), 'mic.failed');
  assert.equal(micStateErrorKey(1), null);
});

test('mic arm message is [0x22, on]', () => {
  assert.deepEqual([...micArmMessage(true)], [0x22, 1]);
  assert.deepEqual([...micArmMessage(false)], [0x22, 0]);
});
