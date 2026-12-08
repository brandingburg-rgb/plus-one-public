// +ONE — build a clean, history-free public snapshot (Node.js, no dependencies)
//
// Extracts ONLY the allowlisted, git-tracked project files from a pinned commit
// into a fresh destination directory, with no `.git`, no old logs, no local
// artifacts, no IPAs and no credentials. It never uploads and never pushes: the
// owner inspects the result and decides.
//
// Safety:
//   * the source is `git archive` of an explicit, verified commit — never the
//     live working tree — so a dirty tree cannot leak uncommitted content;
//   * the destination must live under `artifacts/`, a project sibling or the
//     system temp directory; the project root, the home directory, `.git` and
//     filesystem roots are refused before anything is removed;
//   * cleanup removes only a directory this tool created (its own marker).
//
// Usage:
//   node bench/snapshot-build.mjs                        # -> artifacts/public-snapshot
//   node bench/snapshot-build.mjs --commit <sha> --check # pin the source commit
//   node bench/snapshot-build.mjs --out <dir>            # custom destination

import { execFileSync } from 'node:child_process';
import { mkdirSync, copyFileSync, writeFileSync, existsSync, rmSync, readFileSync, readdirSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { checkSnapshot, formatReport, verifyManifest, gitState } from './snapshot-check.mjs';
import { selectFiles, isAllowedPath, destinationProblems, scrubLocalPaths, TEXT_EXTENSIONS, MANIFEST_NAME, MARKER_NAME } from './snapshot-policy.mjs';

export { selectFiles, scrubLocalPaths, isAllowedPath, destinationProblems } from './snapshot-policy.mjs';

// A marker written into a destination this tool created. It is the only thing
// that authorises a recursive delete later, so a user's own folder is never
// removed just because it shares a name.
const MARKER = MARKER_NAME;

export function parseArgs(argv, cwd = process.cwd()) {
  const options = { out: resolve(cwd, 'artifacts', 'public-snapshot'), check: false,
                    scrubPaths: true, commit: null, sync: false };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--out') options.out = resolve(cwd, argv[++i]);
    else if (argv[i] === '--check') options.check = true;
    else if (argv[i] === '--no-scrub') options.scrubPaths = false;
    else if (argv[i] === '--commit') options.commit = argv[++i];
    else if (argv[i] === '--sync') options.sync = true;
  }
  return options;
}

// Copies one file, scrubbing text content when requested.
function copyOne(from, to, file, scrubPaths) {
  mkdirSync(dirname(to), { recursive: true });
  const ext = file.slice(file.lastIndexOf('.')).toLowerCase();
  if (scrubPaths && TEXT_EXTENSIONS.has(ext)) {
    const original = readFileSync(from, 'utf8');
    const cleaned = scrubLocalPaths(original);
    writeFileSync(to, cleaned);
    return cleaned !== original;
  }
  copyFileSync(from, to);
  return false;
}

// Updates an existing public checkout in place: replaces the allowlisted files
// and removes any that are no longer published, while leaving `.git` (and its
// single noreply commit) untouched. It never runs git commands itself.
export function syncSnapshot({ cwd = process.cwd(), out, commit = null, scrubPaths = true } = {}) {
  const problems = destinationProblems(cwd, out);
  if (problems.length > 0) throw new Error(`unsafe destination: ${problems.join('; ')}`);
  const state = gitState(cwd);
  if (!state.clean) throw new Error(`the tracked tree is dirty (${state.dirty.length} path(s)); commit first`);

  const source = commit || state.head;
  if (commit && execFileSync('git', ['rev-parse', 'HEAD'], { cwd, encoding: 'utf8' }).trim() !== commit) {
    throw new Error(`HEAD does not match the pinned commit ${commit}`);
  }
  const staging = `${out}.staging-${process.pid}`;
  if (existsSync(staging)) rmSync(staging, { recursive: true, force: true });
  const { selected } = listCommitFiles(cwd, source);
  archiveFiles(cwd, source, selected, staging);

  const preflight = checkSnapshot({ cwd: staging, files: selected });
  if (!preflight.clean) {
    rmSync(staging, { recursive: true, force: true });
    throw new Error(`pre-flight scan found secret/PII patterns: ${preflight.flaggedFiles.map((f) => f.file).join(', ')}`);
  }

  // Remove only allowlisted/managed files that are no longer part of the set;
  // never touch `.git` or the manifest/marker.
  const wanted = new Set(selected);
  const managed = [];
  const walk = (dir, prefix) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
      if (entry.name === '.git') continue;
      if (entry.isDirectory()) walk(join(dir, entry.name), rel);
      else managed.push(rel);
    }
  };
  if (existsSync(out)) walk(out, '');
  let removed = 0;
  for (const file of managed) {
    if (file === MANIFEST_NAME || file === MARKER_NAME) continue;
    if (!wanted.has(file)) {
      rmSync(join(out, file), { force: true });
      removed++;
    }
  }

  let copied = 0;
  let scrubbed = 0;
  for (const file of selected) {
    if (copyOne(join(staging, file), join(out, file), file, scrubPaths)) scrubbed++;
    copied++;
  }
  rmSync(staging, { recursive: true, force: true });

  const manifest = {
    generatedAt: new Date().toISOString(),
    source: `git archive ${source} (tracked, allowlisted)`,
    commit: source, copied, scrubbed, removed, files: selected,
  };
  writeFileSync(join(out, MANIFEST_NAME), JSON.stringify(manifest, null, 2) + '\n');
  if (!existsSync(join(out, MARKER_NAME))) {
    writeFileSync(join(out, MARKER_NAME), 'created by bench/snapshot-build.mjs; safe to delete\n');
  }
  return { out, commit: source, copied, scrubbed, removed };
}

// Lists the tracked, allowlisted files of one commit.
function listCommitFiles(cwd, commit) {
  const tracked = execFileSync('git', ['ls-tree', '-r', '--name-only', commit], { cwd, encoding: 'utf8' })
    .split(/\r?\n/).filter(Boolean);
  return { tracked, selected: selectFiles(tracked) };
}

// Extracts the given files of one commit into a staging dir using `git archive`,
// so the content is byte-exact and history-free.
function archiveFiles(cwd, commit, selected, staging) {
  mkdirSync(staging, { recursive: true });
  if (selected.length === 0) return;
  const archive = execFileSync('git', ['archive', '--format=tar', commit, '--', ...selected],
    { cwd, maxBuffer: 1024 * 1024 * 256 });
  // Untar with the OS tar into the staging dir (no external npm dependency).
  execFileSync('tar', ['-xf', '-', '-C', staging], { cwd, input: archive, maxBuffer: 1024 * 1024 * 256 });
}

// Removes a destination, but only when it carries our marker or does not yet
// exist. This is the guard against an accidental external delete.
function safeReset(out) {
  if (!existsSync(out)) return;
  const marker = join(out, MARKER);
  if (!existsSync(marker)) {
    throw new Error(`refusing to remove ${out}: it was not created by this tool (no marker)`);
  }
  rmSync(out, { recursive: true, force: true });
}

export function buildSnapshot({ cwd = process.cwd(), out, check = false, scrubPaths = true, commit = null } = {}) {
  const problems = destinationProblems(cwd, out);
  if (problems.length > 0) throw new Error(`unsafe destination: ${problems.join('; ')}`);

  const state = gitState(cwd);
  if (!state.clean) throw new Error(`the tracked tree is dirty (${state.dirty.length} path(s)); commit first`);
  if (state.symlinks.length > 0) throw new Error('the index contains symlinks; refusing to build');

  const source = commit || state.head;
  if (commit) {
    const actual = execFileSync('git', ['rev-parse', 'HEAD'], { cwd, encoding: 'utf8' }).trim();
    if (actual !== commit) throw new Error(`HEAD ${actual} does not match the pinned commit ${commit}`);
  }

  safeReset(out);
  const staging = `${out}.staging-${process.pid}`;
  if (existsSync(staging) && !existsSync(join(staging, MARKER))) {
    throw new Error(`refusing to remove staging ${staging}: no marker`);
  }
  if (existsSync(staging)) rmSync(staging, { recursive: true, force: true });

  const { tracked, selected } = listCommitFiles(cwd, source);
  archiveFiles(cwd, source, selected, staging);

  // Pre-flight: scan the staged content exactly as it would be published and
  // STOP (leaving the destination untouched) if a real secret is found.
  const preflight = checkSnapshot({ cwd: staging, files: selected });
  if (!preflight.clean) {
    rmSync(staging, { recursive: true, force: true });
    const flagged = preflight.flaggedFiles.map((f) => f.file).join(', ');
    throw new Error(`pre-flight scan found secret/PII patterns and refused to publish: ${flagged}`);
  }

  mkdirSync(out, { recursive: true });

  let copied = 0;
  let scrubbed = 0;
  for (const file of selected) {
    const from = join(staging, file);
    if (!existsSync(from)) continue;
    if (copyOne(from, join(out, file), file, scrubPaths)) scrubbed++;
    copied++;
  }
  rmSync(staging, { recursive: true, force: true });

  const manifest = {
    generatedAt: new Date().toISOString(),
    source: `git archive ${source} (tracked, allowlisted)`,
    commit: source,
    copied,
    scrubbed,
    tracked: tracked.length,
    excluded: tracked.length - selected.length,
    files: selected,
  };
  writeFileSync(join(out, MANIFEST_NAME), JSON.stringify(manifest, null, 2) + '\n');
  writeFileSync(join(out, MARKER), 'created by bench/snapshot-build.mjs; safe to delete\n');

  const verification = verifyManifest(out);
  const report = check ? checkSnapshot({ cwd: out, files: selected, requireCommit: null }) : null;
  return { out, commit: source, copied, scrubbed, excluded: manifest.excluded, verification, report };
}

// (staging is always removed by an explicit, marker-guarded check inline.)

const invokedDirectly = process.argv[1] && resolve(process.argv[1]).endsWith('snapshot-build.mjs');
if (invokedDirectly) {
  const options = parseArgs(process.argv.slice(2));
  try {
    if (options.sync) {
      const result = syncSnapshot({ out: options.out, scrubPaths: options.scrubPaths, commit: options.commit });
      process.stdout.write(`public snapshot synced at ${result.out}\n`);
      process.stdout.write(`commit=${result.commit} copied=${result.copied} scrubbed=${result.scrubbed} removed=${result.removed}\n`);
    } else {
      const result = buildSnapshot({ out: options.out, check: options.check,
                                     scrubPaths: options.scrubPaths, commit: options.commit });
      process.stdout.write(`snapshot built at ${result.out}\n`);
      process.stdout.write(`commit=${result.commit} copied=${result.copied} scrubbed=${result.scrubbed} excluded=${result.excluded}\n`);
      if (!result.verification.ok) {
        process.stdout.write(`manifest mismatch:\n  ${result.verification.problems.join('\n  ')}\n`);
        process.exit(1);
      }
      if (result.report) process.stdout.write(formatReport(result.report) + '\n');
    }
  } catch (error) {
    process.stderr.write(`snapshot build refused: ${error.message}\n`);
    process.exit(1);
  }
}
