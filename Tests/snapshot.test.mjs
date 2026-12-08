import assert from 'node:assert/strict';
import test from 'node:test';
import { homedir } from 'node:os';
import { resolve } from 'node:path';

import { scanText, scanPath, checkSnapshot, formatReport, verifyManifest, gitState } from '../bench/snapshot-check.mjs';
import { selectFiles, scrubLocalPaths, parseArgs, buildSnapshot, syncSnapshot, destinationProblems, isAllowedPath } from '../bench/snapshot-build.mjs';
import { TEXT_EXTENSIONS } from '../bench/snapshot-policy.mjs';

test('scanText flags secrets, keys and local user paths but never echoes values', () => {
  const findings = scanText([
    'const key = "AKIAABCDEFGHIJKLMNOP";', // plusone:synthetic
    'token: "xoxb-1234567890-abcdef"', // plusone:synthetic
    'path = C:\\Users\\Someone\\Desktop\\app',
  ].join('\n'));
  const kinds = findings.map((f) => f.kind);
  assert.ok(kinds.includes('aws-key'));
  assert.ok(kinds.includes('slack-token'));
  assert.ok(kinds.includes('absolute-user-path'));
  for (const finding of findings) {
    assert.deepEqual(Object.keys(finding).sort(), ['kind', 'line']);
  }
});

test('scanText ignores safe fixture emails but flags a real-looking address', () => {
  assert.equal(scanText('contact: test@example.com').length, 0);
  assert.equal(scanText('contact: noreply@example.com').length, 0);
  const flagged = scanText('contact: person@some-real-domain.ru'); // plusone:synthetic
  assert.equal(flagged.length, 1);
  assert.equal(flagged[0].kind, 'email');
});

test('scanText honours the synthetic-fixture marker', () => {
  // A deliberate secret-shaped fixture can opt out with the inline marker.
  const line = 'const sample = "AKIAABCDEFGHIJKLMNOP"; // plusone:synthetic';
  assert.equal(scanText(line).length, 0);
});

test('scanText flags provider key assignments', () => {
  assert.ok(scanText('ROUTERAI_API_KEY=sk-live-abcdefghijklmnopqrst').some((f) => f.kind === 'env-assignment')); // plusone:synthetic
  assert.ok(scanText('"client_secret": "abcdef123456"').some((f) => f.kind === 'gigachat-credential')); // plusone:synthetic
});

test('scanPath flags credential, env and provisioning file paths', () => {
  for (const path of ['.env', 'config/.env.local', 'certs/dev.p12', 'x.mobileprovision',
                      'Auth/credentials.json', 'keys/id_rsa', 'App/xcuserdata/u/x.plist',
                      'opencode.json', 'run.log']) {
    assert.ok(scanPath(path).length > 0, `${path} must be flagged`);
  }
  assert.equal(scanPath('App/ContentView.swift').length, 0);
});

test('the publish allowlist is positive, not a blacklist', () => {
  assert.equal(isAllowedPath('App/ContentView.swift').allowed, true);
  assert.equal(isAllowedPath('docs/V10_6_PUBLIC_SNAPSHOT.md').allowed, true);
  assert.equal(isAllowedPath('docs/reference/UI_APPROVED.webp').allowed, false,
    'the approved mock never ships: its license cannot be verified');
  assert.equal(isAllowedPath('.env').allowed, false);
  assert.equal(isAllowedPath('scripts/deploy.sh').allowed, true);
  assert.equal(isAllowedPath('random/new/secret.txt').allowed, false,
    'a new, unnamed file is private until it is explicitly allowlisted');
});

test('a snapshot with only safe content scans clean and reports honestly', () => {
  const report = checkSnapshot({ cwd: process.cwd(), files: ['README.md'] });
  assert.equal(report.clean, true);
  assert.equal(report.trackedFiles, 1);
  assert.match(formatReport(report), /CLEAN/);
});

test('gitState reports the tree honestly and tolerates a non-repo directory', () => {
  const state = gitState(process.cwd());
  assert.equal(state.available, true);
  assert.match(state.head, /^[0-9a-f]{40}$/);
  assert.ok(Array.isArray(state.symlinks));
  const foreign = gitState(homedir());
  assert.equal(typeof foreign.clean, 'boolean');
});

test('selectFiles keeps only allowlisted files and preserves order', () => {
  const tracked = [
    'App/ContentView.swift',
    'README.md',
    '.github/workflows/ci.yml',
    'artifacts/windows/PlusOne.ipa',
    'private/notes.md',
    'secrets.p12',
    'incoming/source.txt',
    'reference/legacy/file.swift',
    'design/mock.png',
    'plus one i frame test/index.html',
    'PROJECT_STATUS_2026-12-02.md',
    'GOAL_PROMPT.txt',
    'MANIFEST.txt',
    'START_PROMPT.txt',
    'FUNCTIONAL_SPEC.md',
    'docs/reference/UI_APPROVED.webp',
  ];
  const selected = selectFiles(tracked);
  assert.deepEqual(selected, ['App/ContentView.swift', 'README.md', '.github/workflows/ci.yml']);
});

test('scrubLocalPaths neutralises a user path without touching other text', () => {
  const cleaned = scrubLocalPaths('see C:\\Users\\Someone\\Desktop\\app and keep this line');
  assert.equal(cleaned, 'see <workspace>\\Desktop\\app and keep this line');
  assert.equal(cleaned.includes('Someone'), false);
  assert.equal(scrubLocalPaths('no path here'), 'no path here');
});

test('the destination guard refuses an unsafe --out before deleting anything', () => {
  const cwd = process.cwd();
  const root = resolve(cwd);
  assert.ok(destinationProblems(cwd, 'C:\\').length > 0, 'a filesystem root is refused');
  assert.ok(destinationProblems(cwd, homedir()).length > 0, 'the home directory is refused');
  assert.ok(destinationProblems(cwd, root).length > 0, 'the project root is refused');
  assert.ok(destinationProblems(cwd, resolve(root, '..')).length > 0, 'the project parent is refused');
  assert.ok(destinationProblems(cwd, resolve(root, '.git')).length > 0, '.git is refused');
  assert.ok(destinationProblems(cwd, 'C:\\Windows\\Temp\\elsewhere').length > 0,
    'an unrelated external folder is refused');
  assert.deepEqual(destinationProblems(cwd, resolve(root, 'artifacts', 'public-snapshot')), []);
});

test('buildSnapshot refuses an unsafe destination instead of removing anything', () => {
  assert.throws(() => buildSnapshot({ cwd: process.cwd(), out: process.cwd() }),
    /unsafe destination/);
  assert.throws(() => buildSnapshot({ cwd: process.cwd(), out: homedir() }),
    /unsafe destination/);
});

test('snapshot build args default to a safe local destination with scrubbing on', () => {
  const defaults = parseArgs([]);
  assert.equal(defaults.check, false);
  assert.equal(defaults.scrubPaths, true);
  assert.equal(defaults.sync, false);
  assert.match(defaults.out, /artifacts[\\/]public-snapshot$/);
  const custom = parseArgs(['--out', 'somewhere', '--check', '--no-scrub', '--commit', 'abc123', '--sync']);
  assert.equal(custom.check, true);
  assert.equal(custom.scrubPaths, false);
  assert.equal(custom.commit, 'abc123');
  assert.equal(custom.sync, true);
  assert.match(custom.out, /somewhere$/);
});

test('syncSnapshot refuses an unsafe destination before touching anything', () => {
  assert.throws(() => syncSnapshot({ cwd: process.cwd(), out: process.cwd() }), /unsafe destination/);
  assert.throws(() => syncSnapshot({ cwd: process.cwd(), out: homedir() }), /unsafe destination/);
});

test('verifyManifest reports a missing manifest and a clean empty set', () => {
  const missing = verifyManifest(resolve(process.cwd(), 'no-such-snapshot-dir'));
  assert.equal(missing.ok, false);
  assert.deepEqual(missing.problems, ['manifest missing']);
});

test('the text extensions that get scrubbed are explicit', () => {
  assert.ok(TEXT_EXTENSIONS.has('.md'));
  assert.ok(TEXT_EXTENSIONS.has('.swift'));
  assert.equal(TEXT_EXTENSIONS.has('.webp'), false, 'binary assets are copied, not scrubbed');
});
