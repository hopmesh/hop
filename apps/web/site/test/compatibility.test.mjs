import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { tested, items, floors } from '../src/data/compatibility.js';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../../../..');
const readRepo = (file) => readFileSync(resolve(root, file), 'utf8');

function checkCompatibility(read = readRepo) {
  const errors = [];
  for (const item of items) {
    if (item.limit) continue;
    if (!item.evidence.length) errors.push(`${item.id}: missing evidence`);
    for (const { file, has } of item.evidence) {
      try {
        if (!has || !read(file).includes(has)) errors.push(`${item.id}: missing ${JSON.stringify(has)} in ${file}`);
      } catch (error) {
        errors.push(`${item.id}: cannot read ${file}: ${error.message}`);
      }
    }
  }
  for (const floor of floors) {
    try {
      if (!floor.has || !read(floor.file).includes(floor.has)) {
        errors.push(`${floor.name}: missing ${JSON.stringify(floor.has)} in ${floor.file}`);
      }
    } catch (error) {
      errors.push(`${floor.name}: cannot read ${floor.file}: ${error.message}`);
    }
  }
  const stable = JSON.parse(read('core/hop-core/vectors/stable-wire.json'));
  const previous = JSON.parse(read('core/hop/examples/interop-previous.json'));
  if (tested.release !== stable.release || tested.bundle !== stable.bundle_version || tested.advert !== stable.advert_version || tested.release !== previous.tag) {
    errors.push('tested release and versions do not match the stable wire and interop baselines');
  }
  if (items.some(({ id }) => id === 'W3')) {
    for (const leg of ['message', 'ack', 'service', 'channel']) {
      if (previous.legs?.[leg] !== true) errors.push(`W3: ${leg} is not enabled`);
      for (const direction of ['previous_to_head', 'head_to_previous']) {
        if (previous.expect?.[direction]?.[leg] !== true) errors.push(`W3: ${direction} ${leg} is not expected to deliver`);
      }
    }
  }
  return errors;
}

test('compatibility claims and platform floors retain their source evidence', () => {
  assert.deepEqual(checkCompatibility(), []);
});

test('missing previous-wire test is reported against W1', () => {
  const errors = checkCompatibility((file) => readRepo(file).replaceAll('previous_stable_wire_is_accepted', 'removed'));
  assert.ok(errors.some((error) => error.includes('W1:') && error.includes('previous_stable_wire_is_accepted')), errors.join('\n'));
});
