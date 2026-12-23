import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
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

// Swift only compiles in macOS CI, so this cheap static check is the only local
// guard against a source file that exists on disk but was never added to the
// project (or was added to the group but not to a Sources build phase). It would
// have caught every past "new file silently not built" mistake.
test('every Swift source on disk is registered in the project and built', () => {
  const project = readFileSync(new URL('../PlusOne.xcodeproj/project.pbxproj', import.meta.url), 'utf8');
  const lines = project.split('\n');
  const sourcePhases = lines.filter(line => line.includes('isa = PBXSourcesBuildPhase'));
  assert.ok(sourcePhases.length >= 2, 'expected app + test Sources phases');

  for (const dir of ['App', 'Tests']) {
    for (const name of readdirSync(new URL(`../${dir}/`, import.meta.url)).filter(x => x.endsWith('.swift'))) {
      const pathIndex = lines.findIndex(line => line.includes(`path = ${name};`) || line.includes(`path = "${name}";`));
      assert.ok(pathIndex >= 0, `${dir}/${name} is missing from the project`);
      // A file reference is either a one-line declaration (the id is on the same
      // line) or a multi-line one (the id is on a preceding line).
      const sameLine = lines[pathIndex].trim().match(/^([A-F0-9]{24})\b/);
      let refID = sameLine ? sameLine[1] : null;
      for (let i = pathIndex; i >= 0 && !refID; i--) {
        const found = lines[i].match(/^\s{4}([A-F0-9]{24})(?: \/\*.*?\*\/)? = \{/);
        if (found) refID = found[1];
      }
      assert.ok(refID, `${dir}/${name} has no file reference`);
      const buildMatch = project.match(new RegExp(`([A-F0-9]{24})(?: /\\* [^*]*? \\*/)? = \\{\\s*isa = PBXBuildFile;\\s*fileRef = ${refID};`));
      assert.ok(buildMatch, `${dir}/${name} has no build file`);
      const buildID = buildMatch[1];
      const inSources = lines.some(line => line.includes('files = (') && line.includes(buildID));
      assert.ok(inSources, `${dir}/${name} is not in any Sources build phase`);
    }
  }
});
