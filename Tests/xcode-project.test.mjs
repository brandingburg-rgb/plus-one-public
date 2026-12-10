import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

test('Xcode object declarations have unique identifiers', () => {
  const project = readFileSync(new URL('../PlusOne.xcodeproj/project.pbxproj', import.meta.url), 'utf8');
  const objects = [...project.matchAll(/^\s*([A-F0-9]{24})(?: \/\*.*?\*\/)? = \{/gm)].map(match => match[1]);
  assert.ok(objects.length > 30, 'expected the Xcode object table');
  const seen = new Set();
  for (const id of objects) {
    assert.ok(!seen.has(id), `duplicate project object ${id}`);
    seen.add(id);
  }
});
