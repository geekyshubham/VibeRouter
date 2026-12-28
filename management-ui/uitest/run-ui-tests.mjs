/* ============================================================================
   run-ui-tests.mjs — drives the built console in Chrome against the pretend
   backend in mock.mjs. Nothing real is contacted.

   npm run build && npm run test:ui                all tests
   npm run test:ui -- accounts                     tests/accounts.mjs
   npm run test:ui -- "command palette"            tests with these words in the name
   PART=1/3 npm run test:ui                        the first third
   To test another build at the same time as someone else:
     npm run build -- --outDir dist-p3 && CONSOLE_DIST=dist-p3 npm run test:ui

   Each file in tests/ adds its tests through harness.mjs. Tests are independent
   and run a few at a time. Each one also fails on an uncaught page error or a
   request that the mock does not know.
   ========================================================================== */
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { chromium } from 'playwright';
import { buildGallery } from './gallery/build.mjs';
import { Backend, DIST, ORIGIN, REMOTE_ORIGIN } from './mock.mjs';
import { tests } from './harness.mjs';


for (const file of readdirSync(new URL('./tests', import.meta.url)).filter((f) => f.endsWith('.mjs')).sort()) {
  const before = tests.length;
  await import(`./tests/${file}`);
  for (const t of tests.slice(before)) t.file = file.replace('.mjs', '');
}

const filter = process.argv[2]?.toLowerCase() ?? '';
const [part, parts] = (process.env.PART ?? '1/1').split('/').map(Number);
// Too many pages at once on a small machine and every wait runs out.
const PARALLEL = Math.min(6, Math.max(2, Math.floor((1.5 * availableParallelism()) / parts)));
const inFile = tests.filter((t) => t.file === filter);
const wanted = (inFile.length ? inFile : tests.filter((t) => t.name.toLowerCase().includes(filter))).filter((_, i) => i % parts === part - 1);
if (wanted.length === 0) {
  console.error('No test matches, so nothing was checked.');
  process.exit(1);
}
if (wanted.some((t) => t.options.gallery)) await buildGallery(DIST);
const browser = await chromium.launch({ channel: 'chrome', headless: true });
let failures = 0;

async function runOne({ name, file, run, options }) {
  const started = Date.now();
  const api = new Backend(options);
  const context = await browser.newContext({
    viewport: options.viewport ?? { width: 1360, height: 900 },
    reducedMotion: options.motion ? 'no-preference' : 'reduce',
    hasTouch: Boolean(options.touch),
    isMobile: Boolean(options.touch),
  });
  for (const origin of [ORIGIN, REMOTE_ORIGIN]) await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin });
  await api.attach(context);
  if (options.signedIn !== false) await context.addInitScript(() => sessionStorage.setItem('vp_mgmt_key', 'vrs_test-session'));
  const page = await context.newPage();
  page.setDefaultTimeout(7000);
  // SLOW=8 finds what only goes wrong on a slow computer.
  if (process.env.SLOW) await (await context.newCDPSession(page)).send('Emulation.setCPUThrottlingRate', { rate: Number(process.env.SLOW) });
  const errors = [];
  page.on('pageerror', (e) => errors.push(String(e)));
  page.on('console', (m) => /Content Security Policy/.test(m.text()) && errors.push(m.text()));
  try {
    await run({ page, api, context });
    assert.deepEqual(errors, [], 'page errors');
    assert.deepEqual(api.unmocked, [], 'requests the mock does not know');
    console.log(`PASS  ${file}: ${name} (${((Date.now() - started) / 1000).toFixed(1)} s)`);
  } catch (err) {
    failures++;
    console.log(`FAIL  ${file}: ${name}\n      ${String(err.message).split('\n').slice(0, 40).join('\n      ')}`);
  } finally {
    await context.close();
  }
}

const queue = [...wanted];
await Promise.all(
  Array.from({ length: PARALLEL }, async () => {
    while (queue.length) await runOne(queue.shift());
  }),
);
await browser.close();
console.log(`\n${wanted.length - failures}/${wanted.length} passed`);
process.exit(failures ? 1 : 0);
