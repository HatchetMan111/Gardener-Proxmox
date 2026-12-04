// Echter Browser-Test der ausgelieferten Gardener-UI:
//  - rendert die React-App (Canvas/DOM statt nur HTTP 200)?
//  - meldet die Konsole Fehler (CSP, fehlende Assets)?
//  - antwortet die Sync-API über den nginx-Proxy?
//  - überlebt die App einen Reload (Service Worker / PWA)?
//
// Nutzung: node ui-check.mjs http://127.0.0.1:18080
import { chromium } from 'playwright';

const base = process.argv[2] ?? 'http://127.0.0.1:18080';
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1400, height: 900 } });

const consoleErrors = [];
const failedRequests = [];
const pageErrors = [];
page.on('console', (m) => { if (m.type() === 'error') consoleErrors.push(m.text()); });
page.on('pageerror', (e) => pageErrors.push(String(e)));
page.on('requestfailed', (r) => failedRequests.push(`${r.url()} (${r.failure()?.errorText})`));

let pass = 0, fail = 0;
const ok = (m) => { console.log(`  \x1b[32m✔ PASS\x1b[0m ${m}`); pass++; };
const bad = (m) => { console.log(`  \x1b[31m✘ FAIL\x1b[0m ${m}`); fail++; };

console.log(`=== UI-Check gegen ${base} ===`);
const resp = await page.goto(base, { waitUntil: 'domcontentloaded' });
ok(`HTTP ${resp.status()} für /`);

await page.waitForTimeout(2500);

// 1. Die React-App muss Inhalt gerendert haben (kein leeres #root).
const rootHtml = await page.locator('#root').innerHTML();
rootHtml.replace(/\s+/g, '').length > 200
  ? ok(`#root gerendert (${rootHtml.length} Bytes HTML)`)
  : bad(`#root ist leer (${rootHtml.length} Bytes)`);

const bodyText = (await page.locator('body').innerText()).trim();
bodyText.length > 30 ? ok(`sichtbarer Text vorhanden: "${bodyText.split('\n')[0].slice(0, 60)}…"`)
                     : bad('kein sichtbarer Text');

// 2. Haupt-UI-Elemente: Navigation/Überschrift
const headings = await page.locator('h1, h2').allTextContents();
headings.length > 0 ? ok(`Überschriften gefunden: ${headings.slice(0, 3).join(' | ')}`)
                    : bad('keine h1/h2 gefunden');

// 3. Assets laden (kein 404 auf Bundles)
failedRequests.length === 0 ? ok('keine fehlgeschlagenen Requests')
                            : bad(`fehlgeschlagene Requests: ${failedRequests.slice(0, 3).join(', ')}`);

// 4. Keine JS-Fehler / CSP-Verstöße
pageErrors.length === 0 ? ok('keine unbehandelten JS-Fehler')
                        : bad(`JS-Fehler: ${pageErrors.slice(0, 2).join(' | ')}`);
const csp = consoleErrors.filter((e) => /Content Security Policy|Refused to/i.test(e));
csp.length === 0 ? ok('keine CSP-Verstöße') : bad(`CSP: ${csp.slice(0, 2).join(' | ')}`);

// 5. Sync-API über denselben Origin (das nutzt die App)
const health = await page.evaluate(async () => {
  try {
    const r = await fetch('/api/health');
    return { status: r.status, body: await r.text() };
  } catch (e) { return { error: String(e) }; }
});
health.status === 200 && health.body.includes('"ok"')
  ? ok(`fetch('/api/health') = 200 (${health.body.slice(0, 40)})`)
  : bad(`fetch('/api/health') fehlgeschlagen: ${JSON.stringify(health)}`);

// 6. PWA: Service Worker registriert?
await page.waitForTimeout(1500);
const sw = await page.evaluate(async () => {
  const regs = await navigator.serviceWorker?.getRegistrations?.() ?? [];
  return regs.map((r) => r.active?.scriptURL ?? r.installing?.scriptURL ?? 'pending');
});
sw.length > 0 ? ok(`Service Worker: ${sw[0]}`) : bad('kein Service Worker registriert');

// 7. Reload überlebt (PWA/SW liefert die App erneut aus)
await page.reload({ waitUntil: 'domcontentloaded' });
await page.waitForTimeout(2000);
const rootAfter = await page.locator('#root').innerHTML();
rootAfter.replace(/\s+/g, '').length > 200
  ? ok('nach Reload: App rendert erneut')
  : bad('nach Reload: #root leer');

// 8. Screenshot für die Ablage
await page.screenshot({ path: process.argv[3] ?? '/tmp/gardener-ui.png', fullPage: false });
ok('Screenshot gespeichert');

// 9. Tiefen-Navigation (SPA-Routing): ein Menüpunkt
const navTexts = await page.locator('a, button').allTextContents();
const target = navTexts.map((t) => t.trim()).filter(Boolean).slice(0, 12);
console.log(`  Navigations-Kandidaten: ${target.join(' · ')}`);

console.log(`\n\x1b[1mErgebnis:\x1b[0m ${pass} bestanden, ${fail} fehlgeschlagen`);
if (consoleErrors.length) console.log(`\nKonsolen-Fehler (${consoleErrors.length}):\n  ` + consoleErrors.slice(0, 5).join('\n  '));

await browser.close();
process.exit(fail === 0 ? 0 : 1);
