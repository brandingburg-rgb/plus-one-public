// +ONE — public-snapshot policy (Node.js, no dependencies)
//
// The single, explicit allowlist that decides which tracked files may ever
// become the public snapshot, plus the path-safety rules the build must obey.
// An allowlist (not a blacklist) is deliberate: a new file is private until it
// is named here, so an accidental `git add` can never leak into the publish.

import { resolve, relative, isAbsolute, parse, sep, basename } from 'node:path';
import { homedir, tmpdir } from 'node:os';

// Directories whose entire tracked contents may be published.
export const PUBLIC_DIRS = [
  'App/', 'Tests/', 'UITests/', 'bench/', 'fixtures/', 'scripts/',
  '.github/', '.agents/', 'PlusOne.xcodeproj/', 'docs/',
];

// Individual tracked root files that may be published.
export const PUBLIC_ROOT_FILES = [
  '.gitattributes', '.gitignore', 'AGENTS.md', 'README.md', 'CHANGELOG.md',
  'GOALS.md', 'HANDOFF.md', 'PROJECT_MAP.md', 'PROJECT_STATUS.md', 'TASK.md',
];

// Exact tracked files that are excluded even though their directory is public.
//   * the approved UI mock: its author/license cannot be verified from the file,
//     so it is kept private rather than published by assumption.
export const EXCLUDE_FILES = new Set([
  'docs/reference/UI_APPROVED.webp',
]);

// Whole trees that are never public even if somehow tracked.
export const EXCLUDE_DIRS = ['incoming/', 'reference/', 'design/', 'private/', 'artifacts/'];

// Content extensions scrubbed of local PII before writing.
export const TEXT_EXTENSIONS = new Set([
  '.md', '.txt', '.mjs', '.js', '.json', '.swift', '.yml', '.yaml', '.sh', '.ps1', '.plist',
]);

const toPosix = (value) => value.replaceAll('\\', '/');

// Decides whether one tracked path may become part of the public snapshot.
// Returns { allowed, reason }. Anything not positively allowed is denied.
export function isAllowedPath(file) {
  const posix = toPosix(file);
  if (EXCLUDE_FILES.has(posix)) return { allowed: false, reason: 'excluded file' };
  for (const dir of EXCLUDE_DIRS) {
    if (posix === dir.slice(0, -1) || posix.startsWith(dir)) return { allowed: false, reason: 'excluded tree' };
  }
  if (PUBLIC_ROOT_FILES.includes(posix)) return { allowed: true, reason: 'root file' };
  for (const dir of PUBLIC_DIRS) {
    if (posix.startsWith(dir)) return { allowed: true, reason: `dir ${dir}` };
  }
  return { allowed: false, reason: 'not on the public allowlist' };
}

// Selects the publishable subset of a tracked-file list, preserving order.
export function selectFiles(files) {
  return files.filter((file) => isAllowedPath(file).allowed);
}

// Replaces an absolute local Windows path (with the owner's user name) by a
// neutral placeholder. Applied only to provider-independent text files whose
// only occurrence is documentation of local verification.
export function scrubLocalPaths(content) {
  return content.replace(/[A-Za-z]:\\Users\\[^\\\s"'`]+\\/g, '<workspace>\\');
}

// The bases a build destination may live under. Anything else is refused so a
// stray `--out` can never be used to delete the project, the home directory or
// an unrelated external folder.
export function allowedDestinationBases(cwd = process.cwd()) {
  const root = resolve(cwd);
  return [resolve(root, 'artifacts'), resolve(root, '..'), resolve(tmpdir())];
}

// Validates a destination path. Returns a list of human-readable problems; an
// empty list means the destination is safe to use.
export function destinationProblems(cwd, out) {
  const problems = [];
  if (!out) return ['destination is empty'];
  const root = resolve(cwd);
  const dest = resolve(out);
  if (dest === parse(dest).root) problems.push('destination is a filesystem root');
  if (dest === resolve(homedir())) problems.push('destination is the user home directory');
  if (dest === root) problems.push('destination is the project root');
  if (dest === resolve(root, '..')) problems.push('destination is the project parent directory');
  const rel = relative(root, dest);
  if (rel && !rel.startsWith('..') && !isAbsolute(rel) && rel.split(sep)[0] === '.git') {
    problems.push('destination is inside .git');
  }
  if (basename(dest) === '.git') problems.push('destination is .git');
  const bases = allowedDestinationBases(cwd);
  const inside = bases.some((base) => dest !== base && dest.startsWith(base + sep));
  if (!inside) {
    problems.push('destination is outside the allowed bases (artifacts/, project sibling, system temp)');
  }
  return problems;
}

export const MANIFEST_NAME = 'SNAPSHOT_MANIFEST.json';
export const MARKER_NAME = '.plusone-snapshot-marker';
