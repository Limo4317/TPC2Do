// Smoke test: opens the app in local mode (no server, no account) and clicks through the basics.
// Run: npm i --no-save playwright && npx playwright install chromium && node tests/smoke.js
const { chromium } = require('playwright');
const http = require('http'), fs = require('fs'), path = require('path');
const root = path.join(__dirname, '..');

const server = http.createServer((req, res) => {
  const name = decodeURIComponent(req.url.split('?')[0]).replace(/^\/+/, '') || 'index.html';
  const file = path.join(root, name);
  if (name === 'config.js') { res.setHeader('content-type', 'text/javascript'); return res.end("window.TPC2DO_CONFIG={SUPABASE_URL:'https://test.invalid',SUPABASE_ANON_KEY:'test'};"); }
  if (!file.startsWith(root + path.sep) || !fs.existsSync(file) || !fs.statSync(file).isFile()) { res.statusCode = 404; return res.end(); }
  res.setHeader('content-type', file.endsWith('.html') ? 'text/html; charset=utf-8' : file.endsWith('.js') ? 'text/javascript' : 'application/octet-stream');
  fs.createReadStream(file).pipe(res);
});

// stands in for the Supabase library, so the test never talks to a real project
const fakeSupabase = () => {
  const query = () => { const q = new Proxy({}, { get: (_, k) => k === 'then' ? done => done({ data: [], error: null }) : () => q }); return q; };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  const client = { from: query, rpc: async () => ({ data: null, error: null }), channel, removeChannel() {},
    auth: { getSession: async () => ({ data: { session: null } }), onAuthStateChange: cb => { setTimeout(() => cb('INITIAL_SESSION', null), 50); return { data: { subscription: { unsubscribe() {} } } }; } } };
  Object.defineProperty(window, 'supabase', { value: { createClient: () => client }, writable: false });
  localStorage.setItem('tpc2do_localmode', '1'); localStorage.setItem('tpc2do_perm_hide', '1'); localStorage.setItem('tpc2do_tour', '1');
};

const check = (ok, what) => { if (!ok) throw new Error('FAILED: ' + what); console.log('ok  ' + what); };

(async () => {
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${server.address().port}/`;
  const browser = await chromium.launch(), page = await browser.newPage(), errors = [];
  page.on('pageerror', e => errors.push(e.message));
  await page.route(u => !u.href.startsWith(base), r => r.abort());
  await page.addInitScript(fakeSupabase);
  try {
    await page.goto(base);
    await page.locator('#newList').waitFor({ timeout: 30000 });
    check(true, 'the overview opens');

    await page.evaluate(async () => { const l = await createList('Smoke', { local: true }); location.hash = '#/list/' + l.id; });
    await page.locator('#sheetWrap').waitFor();
    await page.evaluate(async () => { await addTask(null, 'below', { title: 'First row' }); });
    const row = page.locator('#sheetWrap tbody tr[data-id]').first();
    await row.waitFor();
    check(true, 'a list and a row can be created');

    await row.locator('input[type=checkbox]').first().check();
    await page.waitForTimeout(1500);
    check(await page.evaluate(() => state.tasks[0].done === true), 'a row can be ticked off');

    await page.reload();
    await page.waitForTimeout(3000);
    check(await page.evaluate(() => state.tasks.length === 1 && state.tasks[0].done === true), 'the row is still there after a reload');

    for (const lang of ['de', 'es', 'it', 'fr', 'en']) {
      await page.evaluate(l => { prefs.lang = l; applyLang(); location.hash = '#/settings'; }, lang);
      await page.locator('#setQ').waitFor();
      await page.evaluate(() => { location.hash = '#/'; });
      await page.locator('#newList').waitFor();
    }
    check(true, 'overview and settings open in all five languages');
    check(!errors.length, 'no script errors' + (errors.length ? ': ' + errors.join(' | ') : ''));
  } finally { await browser.close(); server.close(); }
})().catch(e => { console.error(e.message); process.exit(1); });
