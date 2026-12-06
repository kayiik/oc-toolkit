import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const slash = value => value.split(path.sep).join('/');

function publishedFiles() {
  if (fs.existsSync(path.join(root, '.git'))) {
    const result = spawnSync('git', ['ls-files', '-co', '--exclude-standard', '-z'], {
      cwd: root, encoding: 'utf8',
    });
    assert.equal(result.status, 0, 'Read the intended repository file set.');
    return [...new Set(result.stdout.split('\0').filter(Boolean))]
      .filter(file => fs.existsSync(path.join(root, file)) && fs.statSync(path.join(root, file)).isFile());
  }
  const files = [];
  function walk(directory, relative = '') {
    for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
      if (entry.name === '.git') continue;
      const name = slash(path.join(relative, entry.name));
      assert.equal(entry.isSymbolicLink(), false, `Review symlink before publication: ${name}`);
      if (entry.isDirectory()) walk(path.join(directory, entry.name), name);
      else if (entry.isFile()) files.push(name);
    }
  }
  walk(root);
  return files;
}

const files = publishedFiles();
const text = file => fs.readFileSync(path.join(root, file), 'utf8');
const publicDocs = files.filter(file =>
  file.endsWith('.md') || file.endsWith('.html') || /^\.opencode\/.*\.md$/.test(file));

test('publication excludes local state, credentials, activated copies and private working notes', () => {
  const localOnly = /^(?:\.coordination(?:\/|$)|\.dotbridge(?:\/|$)|\.coordination-toolkit(?:\/|$)|\.oc-toolkit(?:\/|$)|recovery(?:\/|$)|(?:AGENTS|HANDOVER|SOURCE-WORKFLOWS)\.md$|docs\/(?:briefs|design)\/|mcp\/config\.json$|\.opencode\/(?:tools|plugins|coordination)\/|\.opencode\/(?:shared-message|peer-message)[^/]*\.(?:json|mjs)$)/;
  const secretFile = /(?:^|\/)(?:\.env(?:\..*)?|[^/]+\.(?:pem|key|p12|pfx|bak|tmp))$/i;
  const forbidden = files.filter(file =>
    localOnly.test(file) || (secretFile.test(file) && path.basename(file) !== '.env.example'));
  assert.deepEqual(forbidden, []);
});

test('published text contains no high-confidence literal credentials', () => {
  const patterns = [
    /\bsk-(?:proj-)?[A-Za-z0-9_-]{32,}\b/,
    /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/,
    /Authorization\s*[:=]\s*['"]?Basic\s+[A-Za-z0-9+/]{20,}={0,2}/i,
  ];
  const findings = [];
  for (const file of files) {
    const bytes = fs.readFileSync(path.join(root, file));
    if (bytes.includes(0)) continue;
    const lines = bytes.toString('utf8').split(/\r?\n/);
    for (let index = 0; index < lines.length; index++) {
      if (patterns.some(pattern => pattern.test(lines[index]))) {
        findings.push({ file, line: index + 1, rule: 'literal credential candidate' });
      }
    }
  }
  assert.deepEqual(findings, [], 'Findings omit matched values; inspect locally before sharing.');
});

test('public docs contain no live native identifiers or local investigation narratives', () => {
  const nativeId = /\b(?:ses_[A-Za-z0-9]{20,}|(?:dm|sub|evt|req|per)_[a-f0-9]{32})\b/;
  const narrative = /owner.blocked|current toolkit session|the active owner|same existing tunnel|qualification-result\.json/i;
  const home = /\b[A-Za-z]:[\\/]+(?:Users|Documents and Settings)[\\/]+([A-Za-z0-9._-]+)[\\/]/g;
  const placeholderUsers = new Set(['user', 'username', 'name', 'example', 'test', 'public', 'default', 'runner']);
  const findings = [];
  for (const file of publicDocs) {
    const lines = text(file).split(/\r?\n/);
    for (let index = 0; index < lines.length; index++) {
      const line = lines[index];
      const personalHome = [...line.matchAll(home)].some(match => !placeholderUsers.has(match[1].toLowerCase()));
      if (nativeId.test(line) || narrative.test(line) || personalHome) {
        findings.push({ file, line: index + 1, rule: 'private runtime context' });
      }
    }
  }
  assert.deepEqual(findings, []);
});

test('optional agent presets inherit host models and permissions', () => {
  for (const name of ['coordinator', 'lane-worker']) {
    const body = text(`.opencode/agents/${name}.md`);
    const frontmatter = body.match(/^---\r?\n([\s\S]*?)\r?\n---/);
    assert.ok(frontmatter, `${name} has agent metadata.`);
    assert.doesNotMatch(frontmatter[1], /^\s*(?:permission|model|variant|temperature|top_p)\s*:/m);
  }
});

test('all public guides are packaged in the portable runtime and visible User core', () => {
  const manifest = JSON.parse(text('package-files.json'));
  const docs = fs.readdirSync(path.join(root, 'docs'), { withFileTypes: true })
    .filter(entry => entry.isFile() && /\.(?:md|html)$/.test(entry.name))
    .map(entry => `docs/${entry.name}`);
  for (const source of [...docs, 'README.md', 'CONTRIBUTING.md', 'SECURITY.md', 'NEXT-STEPS.md', 'LICENSE']) {
    assert.ok(manifest.files.some(file =>
      file.source === source && file.area === 'runtime' && file.target === source), source);
    assert.ok(manifest.files.some(file =>
      file.source === source && file.area === 'opencode' &&
      file.target === `coordination/runtime/core/${source}`), source);
  }
  for (const entry of manifest.files) {
    assert.ok(fs.existsSync(path.join(root, entry.source)), entry.source);
  }
});

test('public relative documentation links resolve without a private working tree', () => {
  const missing = [];
  for (const file of publicDocs) {
    const body = text(file);
    const links = [...body.matchAll(/\[[^\]]*\]\(([^\s)]+)(?:\s+"[^"]*")?\)/g)].map(match => match[1]);
    if (file.endsWith('.html')) {
      links.push(...[...body.matchAll(/(?:href|src)=["']([^"']+)["']/g)].map(match => match[1]));
    }
    for (const link of links) {
      if (/^(?:[A-Za-z][A-Za-z0-9+.-]*:|#|\/\/)/.test(link)) continue;
      const relative = decodeURIComponent(link.split(/[?#]/)[0]);
      if (!relative) continue;
      const target = path.resolve(root, path.dirname(file), relative);
      if (!target.startsWith(root + path.sep) || !fs.existsSync(target)) {
        missing.push({ file, link });
      }
    }
  }
  assert.deepEqual(missing, []);
});

test('first-use docs separate runtime setup from capabilities and include a complete reply path', () => {
  const readme = text('README.md');
  for (const guide of ['GETTING-STARTED', 'RUNTIME', 'SUPPORT', 'PRIVACY']) {
    assert.ok(readme.includes(`docs/${guide}.md`), guide);
  }
  const firstTask = text('docs/GETTING-STARTED.md');
  for (const command of ['-Preview', 'discover', 'announce', 'send', 'reply', '-InReplyTo', 'reconcile']) {
    assert.ok(firstTask.includes(command), command);
  }
  assert.ok(text('docs/RUNTIME.md').toLowerCase().includes('runtime configuration'));
  assert.ok(text('docs/SUPPORT.md').includes('Genuine feature gaps'));
});

test('CI is manual, bounded, read-only and pins external actions to exact commits', () => {
  const workflow = text('.github/workflows/ci.yml');
  assert.match(workflow, /permissions:\s*\n\s+contents: read/);
  assert.match(workflow, /workflow_dispatch:/);
  assert.doesNotMatch(workflow, /^\s+(?:push|pull_request):/m);
  assert.match(workflow, /fromJSON\(inputs\.runner_labels\)/);
  assert.match(workflow, /timeout-minutes: 30/);
  assert.match(workflow, /concurrency:/);
  assert.match(workflow, /cancel-in-progress: true/);
  assert.doesNotMatch(workflow, /secrets\.|gh repo create|git push|wmill /);
  const actions = [...workflow.matchAll(/uses:\s+([^\s#]+)/g)].map(match => match[1]);
  assert.equal(actions.length, 2);
  for (const action of actions) assert.match(action, /^[^@]+@[a-f0-9]{40}$/);
});

test('the MIT license is present and the public README has no draft licensing text', () => {
  const license = text('LICENSE');
  assert.match(license, /^MIT License\r?\n/);
  assert.match(license, /Permission is hereby granted, free of charge/);
  assert.match(license, /THE SOFTWARE IS PROVIDED "AS IS"/);
  const readme = text('README.md');
  assert.ok(readme.includes('[MIT](LICENSE)'));
  assert.doesNotMatch(readme, /Licensing must be selected|this draft does not imply/i);
});
