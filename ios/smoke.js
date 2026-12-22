// iPhone smoke test: opens every screen at iPhone size, taps around, fails on any page error or sideways overflow.
// Usage: node ios/smoke.js [webkit|chromium] [outDir]   (needs playwright; Supabase is blocked so no real accounts are made)
const { webkit, chromium, devices } = require('playwright');
const http = require('http'), fs = require('fs'), path = require('path');
const engine = process.argv[2] || 'webkit', out = process.argv[3] || 'shots', root = path.join(__dirname, '..');
const types = { '.html': 'text/html', '.js': 'text/javascript', '.png': 'image/png', '.webmanifest': 'application/manifest+json', '.json': 'application/json' };
const seed = (mode, dark) => ({ 'pj-tut': 1, 'pj-splash': 1, 'kr-consent': { v: 1, tv: 1, age: '18+', an: false, rs: false, sync: 1 }, 'pj-appmode': mode, 'pj-mode': dark ? 'dark' : 'light', 'pj-adv': { setup: true, name: 'Test', xp: 400, mon: 200 }, 'kr-dev': 1 });
(async () => {
  fs.mkdirSync(out, { recursive: true });
  const srv = http.createServer((q, r) => { const f = path.join(root, decodeURIComponent(q.url.split(/[?#]/)[0]).replace(/\/$/, '/index.html')); if (!f.startsWith(root) || !fs.existsSync(f)) { r.writeHead(404); return r.end(); } r.writeHead(200, { 'Content-Type': types[path.extname(f)] || 'application/octet-stream' }); fs.createReadStream(f).pipe(r); }).listen(0);
  const url = `http://localhost:${srv.address().port}/`, b = await (engine === 'webkit' ? webkit : chromium).launch(), errs = [];
  const open = async (dev, sd, tag) => {
    const { defaultBrowserType, ...d } = devices[dev], c = await b.newContext({ ...d, serviceWorkers: 'block' });
    await c.route(/supabase\.co|api\.github\.com/, r => r.abort());
    if (sd) await c.addInitScript(s => { if (localStorage.getItem('seeded')) return; for (const k in s) localStorage.setItem(k, JSON.stringify(s[k])); localStorage.setItem('seeded', '1'); }, sd);
    const p = await c.newPage(); p.on('pageerror', e => errs.push(`${tag}: ${e.message}`));
    if (engine === 'chromium') { const s = await c.newCDPSession(p); await s.send('Emulation.setSafeAreaInsetsOverride', { insets: { top: 59, bottom: 34 } }); }
    await p.goto(url); await p.waitForTimeout(1500); return p;
  };
  const check = async (p, tag) => { const o = await p.evaluate(() => document.documentElement.scrollWidth - innerWidth); if (o > 1) errs.push(`${tag}: ${o}px wider than the screen`); await p.screenshot({ path: `${out}/${tag}.png` }); };
  let p = await open('iPhone 15', null, 'first-launch'); await check(p, 'first-launch');
  if (!(await p.locator('.iosadd').count())) errs.push('Add to Home Screen steps missing on first launch');
  await p.context().close();
  const runs = [['iPhone 15', 'i15'], ['iPhone SE', 'se']].flatMap(d => [['adventure', 0], ['classic', 1]].map(m => [...d, ...m]));
  await Promise.all(runs.map(async ([dev, dn, mode, dark]) => {
    const p = await open(dev, seed(mode, dark), `${dn}-${mode}`);
    for (const h of ['home', 'learn', 'phrases', 'quiz', 'numbers', 'roleplay']) { await p.evaluate(x => { location.hash = x; }, h); await p.waitForTimeout(400); await check(p, `${dn}-${mode}-${h}`); }
    await p.evaluate(() => { location.hash = 'home'; }); await p.waitForTimeout(300);
    let taps = 0; for (let i = 0; i < 250; i++) taps += await p.evaluate(() => { const v = [...document.querySelectorAll('button:not(:disabled),summary,[data-node]')].filter(x => x.getClientRects().length && !/reloadBtn|offBtn/.test(x.id) && !x.matches('[data-dv],[data-cl]')); const x = v[Math.random() * v.length | 0]; if (!x) return 0; x.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true })); return 1; }).catch(() => 0) + (i % 10 ? 0 : await p.waitForTimeout(60).then(() => 0));
    await check(p, `${dn}-${mode}-after-taps`); console.log(dn, mode, taps, 'taps'); await p.context().close();
  }));
  await b.close(); srv.close();
  if (errs.length) { console.error([...new Set(errs)].join('\n')); process.exit(1); } console.log('No page errors, nothing wider than the screen');
})();
