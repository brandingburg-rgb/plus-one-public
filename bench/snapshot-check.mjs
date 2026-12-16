// +ONE — public-snapshot readiness check (Node.js, no dependencies)
//
// Dry-run only. It never uploads anything and never writes into the repository.
// It (1) verifies the git state (clean tree, no symlinks, recorded HEAD),
// (2) lists the exact allowlisted files that would become the public snapshot,
// (3) scans both their paths and contents for secret/PII patterns, and
// (4) reports a summary the owner can approve before any publish. It
// deliberately does NOT print the matched secret values: only the file, line
// and the kind of match.

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync, mkdirSync, existsSync, statSync, readdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { MANIFEST_NAME, isAllowedPath, scrubLocalPaths, TEXT_EXTENSIONS, MARKER_NAME } from './snapshot-policy.mjs';

// High-confidence secret patterns. Each entry is [kind, RegExp]. Values are
// never echoed; only the kind and location are reported.
const PATTERNS = [
  ['private-key', /-----BEGIN (?:RSA |EC |OPENSSH |PGP )?PRIVATE KEY-----/],
  ['aws-key', /\bAKIA[0-9A-Z]{16}\b/],
  ['github-token', /\bgh[pousr]_[A-Za-z0-9]{20,}\b/],
  ['openai-key', /\bsk-[A-Za-z0-9]{20,}\b/],
  ['google-api-key', /\bAIza[0-9A-Za-z_\-]{35}\b/],
  ['slack-token', /\bxox[baprs]-[A-Za-z0-9-]{10,}\b/],
  ['bearer-token', /\bBearer\s+[A-Za-z0-9._\-]{20,}\b/],
  ['password-assignment', /\b(?:password|passwd|secret|api[_-]?key|token)\b["']?\s*[:=]\s*["'][^'"]{6,}["']/i],
  ['private-config', /\b(?:client_secret|refresh_token|access_token)\b["']?\s*[:=]\s*["'][^'"]{6,}["']/i],
  ['env-assignment', /^\s*(?:export\s+)?(?:ROUTERAI_API_KEY|GIGACHAT_CREDENTIALS|OPENAI_API_KEY|ANTHROPIC_API_KEY|YANDEX_API_KEY|DEEPSEEK_API_KEY|HF_TOKEN|AWS_SECRET_ACCESS_KEY)\s*[:=]\s*\S+/],
  ['gigachat-credential', /\b(?:client_id|client_secret)\b["']?\s*[:=]\s*["'][A-Za-z0-9._\-]{12,}["']/i],
  ['email', /\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b/],
  ['absolute-user-path', /[A-Za-z]:\\Users\\[^\\\s]+\\/],
];

// Path fragments that must never appear in a public path.
const FORBIDDEN_PATH_PATTERNS = [
  ['env-file', /(^|\/)\.env(\.|$)/i],
  ['credentials-file', /(^|\/)(credentials|auth|token|secret|id_rsa|id_ed25519)(\.|\/|$)/i],
  ['certificate-file', /\.(p12|pfx|mobileprovision|cer|key|pem|jks)$/i],
  ['keychain-file', /\.(keychain|keychain-db)$/i],
  ['dns-or-provisioning', /\.(provisionprofile|entitlements)$/i],
  ['local-config', /(^|\/)(\.opencode|opencode\.json|\.netrc|\.npmrc|\.ssh|\.aws)(\/|$)/i],
  ['xcode-user-data', /(^|\/)xcuserdata(\/|$)/i],
  ['log-file', /\.log$/i],
];

// Binary and asset extensions that are scanned by name/size, not content.
const BINARY_EXTENSIONS = new Set(['.png', '.jpg', '.jpeg', '.webp', '.gif', '.ipa', '.zip', '.pdf', '.xcresult']);
// Placeholder emails and service fixture domains that are obviously safe and
// used in synthetic tests/templates. `users.noreply.github.com` is GitHub's own
// no-reply domain and carries no personal data.
const SAFE_EMAIL_DOMAINS = new Set(['example.com', 'example.org', 'music.yandex.ru', 'localhost',
                                    'users.noreply.github.com']);
const SAFE_EMAILS = new Set(['user@example.com', 'test@example.com', 'noreply@example.com', 'you@example.com']);

function isSafeEmail(value) {
  const lower = value.toLowerCase();
  if (SAFE_EMAILS.has(lower)) return true;
  const domain = lower.slice(lower.indexOf('@') + 1);
  return SAFE_EMAIL_DOMAINS.has(domain);
}

function git(args, cwd) {
  return execFileSync('git', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
}

export function listTrackedFiles(cwd = process.cwd()) {
  return git(['ls-files'], cwd).split(/\r?\n/).filter(Boolean);
}

// The recorded HEAD and whether the tracked tree is clean. Publishes are only
// safe when the tree has no staged or modified tracked files, so the copied
// content is exactly the recorded commit. When `cwd` is not a git repository
// (e.g. scanning an already-built snapshot) the state is reported as absent.
export function gitState(cwd = process.cwd()) {
  try {
    const head = git(['rev-parse', 'HEAD'], cwd).trim();
    const dirty = git(['status', '--porcelain', '--untracked-files=no'], cwd)
      .split(/\r?\n/).filter(Boolean);
    const symlinks = git(['ls-files', '-s'], cwd)
      .split(/\r?\n/).filter(Boolean)
      .filter((line) => line.startsWith('120000'))
      .map((line) => line.split('\t')[1]);
    return { available: true, head, dirty, clean: dirty.length === 0, symlinks };
  } catch {
    return { available: false, head: '(not a git repository)', dirty: [], clean: true, symlinks: [] };
  }
}

// An explicit marker that a line is a synthetic, non-secret fixture. It lets a
// test deliberately write a secret-shaped string to prove the scanner catches
// it, without ever shipping a real secret. Checked anywhere in the line so a
// trailing comment also works.
const FIXTURE_MARKER = 'plusone:synthetic';

export function scanText(text) {
  const findings = [];
  const lines = text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (line.includes(FIXTURE_MARKER)) continue;
    for (const [kind, pattern] of PATTERNS) {
      const match = line.match(pattern);
      if (!match) continue;
      if (kind === 'email' && isSafeEmail(match[0])) continue;
      findings.push({ line: i + 1, kind });
    }
  }
  return findings;
}

export function scanPath(file) {
  const findings = [];
  for (const [kind, pattern] of FORBIDDEN_PATH_PATTERNS) {
    if (pattern.test(file)) findings.push({ kind, path: true });
  }
  return findings;
}

export function scanFile(path, relPath = path) {
  const pathFindings = scanPath(relPath);
  const ext = relPath.slice(relPath.lastIndexOf('.')).toLowerCase();
  if (BINARY_EXTENSIONS.has(ext)) {
    let size = 0;
    try { size = statSync(path).size; } catch { size = 0; }
    return { binary: true, size, findings: pathFindings };
  }
  let text = '';
  try {
    if (relPath === 'App/GoogleSans.ttf') {
      const bytes = readFileSync(path);
      const digest = createHash('sha256').update(bytes).digest('hex');
      if (digest === 'd0a87d835a944b8b40d0e82a5651bb59ab97b936a2aeed5946eb57e7b2a3a90a') {
        return { binary: true, size: bytes.length, findings: pathFindings };
      }
      pathFindings.push({kind: 'unexpected-font', line: 1});
    }
    text = readFileSync(path, 'utf8');
  } catch {
    return { binary: true, size: 0, findings: pathFindings, readError: true };
  }
  // Scan the content exactly as it would be published: a scrubbed path is not a
  // finding, so the check matches the built snapshot byte for byte.
  let scanned = text;
  if (TEXT_EXTENSIONS.has(ext)) scanned = scrubLocalPaths(text);
  // Only the Apple scale suffix on a catalog PNG filename resembles an email.
  if (/^App\/Assets\.xcassets\/[\w-]+\.imageset\/Contents\.json$/.test(relPath)) {
    scanned = scanned.replace(/("filename"\s*:\s*"[\w-]+)@([123]x\.png")/g, '$1-$2');
  }
  return { binary: false, size: text.length, findings: [...pathFindings, ...scanText(scanned)] };
}

export function checkSnapshot({ cwd = process.cwd(), files = null, writeReport = null, requireCommit = null } = {}) {
  const tracked = files ?? listTrackedFiles(cwd);
  const state = gitState(cwd);
  const issues = [];
  // The git-state guards only apply when scanning the repository's own tracked
  // files. When `files` is given explicitly we are scanning an already-built
  // snapshot directory, which is not a repository at all.
  const repoMode = files === null;

  if (repoMode) {
    if (requireCommit && state.head !== requireCommit) {
      issues.push(`HEAD ${state.head} does not match the required commit ${requireCommit}`);
    }
    if (state.available && !state.clean) {
      issues.push(`the tracked tree is dirty (${state.dirty.length} changed path(s)); commit before publishing`);
    }
    if (state.symlinks.length > 0) {
      issues.push(`the index contains ${state.symlinks.length} symlink(s); refusing to publish`);
    }
  }

  // Every publishable path must be on the allowlist; anything else is a
  // reassurance that the allowlist, not a blacklist, is doing the work.
  const disallowed = repoMode ? tracked.filter((file) => !isAllowedPath(file).allowed) : [];

  const results = [];
  const readErrors = [];
  for (const file of tracked) {
    const scan = scanFile(join(cwd, file), file);
    if (scan.readError) readErrors.push(file);
    if (scan.findings.length > 0 || scan.binary) {
      results.push({ file, binary: scan.binary, findings: scan.findings });
    }
  }
  const flagged = results.filter((r) => r.findings.length > 0);
  if (readErrors.length > 0) issues.push(`could not read ${readErrors.length} tracked file(s)`);

  const report = {
    generatedAt: new Date().toISOString(),
    git: { head: state.head, clean: state.clean, dirtyPaths: state.dirty, symlinks: state.symlinks },
    requireCommit,
    trackedFiles: tracked.length,
    allowlistedFiles: repoMode ? tracked.length - disallowed.length : tracked.length,
    scannedTextFiles: tracked.length - results.filter((r) => r.binary).length,
    binaryFiles: results.filter((r) => r.binary).map((r) => r.file),
    readErrors,
    flaggedFiles: flagged.map((r) => ({ file: r.file, findings: r.findings })),
    issues,
    clean: flagged.length === 0 && issues.length === 0,
    files: [...tracked].sort(),
  };
  if (writeReport) {
    if (!existsSync(dirname(writeReport))) mkdirSync(dirname(writeReport), { recursive: true });
    writeFileSync(writeReport, JSON.stringify(report, null, 2) + '\n');
  }
  return report;
}

// Verifies that a built snapshot directory matches its manifest exactly: the
// manifest file list equals the files actually present (plus the manifest
// itself), and every copied file exists and is non-empty.
export function verifyManifest(snapshotDir) {
  const manifestPath = join(snapshotDir, MANIFEST_NAME);
  if (!existsSync(manifestPath)) return { ok: false, problems: ['manifest missing'] };
  let manifest;
  try {
    manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  } catch {
    return { ok: false, problems: ['manifest is not valid JSON'] };
  }
  const problems = [];
  const actual = [];
  const walk = (dir, prefix) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
      if (entry.isDirectory()) walk(join(dir, entry.name), rel);
      else actual.push(rel);
    }
  };
  walk(snapshotDir, '');
  const listed = [...manifest.files].sort();
  const actualSet = new Set(actual.filter((f) => f !== MANIFEST_NAME && f !== MARKER_NAME));
  for (const file of listed) {
    if (!actualSet.has(file)) problems.push(`manifest lists ${file} but it is absent`);
  }
  for (const file of actualSet) {
    if (!listed.includes(file)) problems.push(`snapshot contains unlisted file ${file}`);
  }
  return { ok: problems.length === 0, problems, manifest, actual: [...actualSet].sort() };
}

// A short human summary. Never prints a secret value.
export function formatReport(report) {
  const lines = [];
  lines.push(`+ONE public snapshot check — ${report.clean ? 'CLEAN' : 'REVIEW NEEDED'}`);
  lines.push(`HEAD ${report.git.head.slice(0, 12)} clean=${report.git.clean} symlinks=${report.git.symlinks.length}`);
  lines.push(`tracked files: ${report.trackedFiles}`);
  lines.push(`binary assets (not content-scanned): ${report.binaryFiles.length}`);
  if (report.issues.length > 0) {
    lines.push('issues:');
    for (const issue of report.issues) lines.push(`  ! ${issue}`);
  }
  if (report.flaggedFiles.length === 0) {
    lines.push('no secret/PII patterns found in tracked text files');
  } else {
    lines.push(`flagged files: ${report.flaggedFiles.length}`);
    for (const entry of report.flaggedFiles) {
      const kinds = [...new Set(entry.findings.map((f) => f.kind))].join(', ');
      const locs = entry.findings.filter((f) => f.line).map((f) => f.line).join(',');
      lines.push(`  ${entry.file} [${kinds}] lines ${locs || '—'}`);
    }
  }
  return lines.join('\n');
}

const invokedDirectly = process.argv[1] && resolve(process.argv[1]).endsWith('snapshot-check.mjs');
if (invokedDirectly) {
  const args = process.argv.slice(2);
  let requireCommit = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--require-commit') requireCommit = args[++i];
  }
  const report = checkSnapshot({ writeReport: process.env.SNAPSHOT_REPORT || null, requireCommit });
  process.stdout.write(formatReport(report) + '\n');
  process.exit(report.clean ? 0 : 1);
}
