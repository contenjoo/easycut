const { chromium } = require('playwright-core');
const { execFileSync } = require('node:child_process');
const sleep = n => new Promise(r => setTimeout(r, n));

// Inspect browser chrome locally. Never return an address, title or login code.
function visible(provider) {
  const hosts = provider === 'codex' ? 'auth[.]openai[.]com|auth[.]chatgpt[.]com'
    : 'claude[.]ai|platform[.]claude[.]com|console[.]anthropic[.]com';
  const script = `
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::Edit)
    foreach ($p in Get-Process -Name msedge,chrome,firefox -ErrorAction SilentlyContinue | Where-Object {$_.MainWindowHandle -ne 0}) {
      $w=[System.Windows.Automation.AutomationElement]::FromHandle($p.MainWindowHandle)
      foreach ($el in $w.FindAll([System.Windows.Automation.TreeScope]::Descendants,$cond)) {
        $v=$el.GetCurrentPropertyValue([System.Windows.Automation.ValuePattern]::ValueProperty)
        if (!$el.Current.IsOffscreen -and $v -match '^(https://)?(HOSTS)(/|$)') {Write-Output 'opened';exit 0}
      }
    }
    Write-Output 'waiting';exit 0
  `.replace('HOSTS', hosts);
  return execFileSync('powershell.exe', ['-NoProfile','-Command',script],
    { encoding:'utf8', timeout:10000, stdio:'pipe' }).trim() === 'opened';
}
let stage = 'editor';
(async () => {
  let browser, page;
  for (let i=0; i<45 && !page; i++) {
    try {
      browser ??= await chromium.connectOverCDP('http://127.0.0.1:9222');
      page = browser.contexts()[0].pages().find(p => p.url().includes('tauri.localhost'));
    } catch {}
    if (!page) await sleep(1000);
  }
  page.setDefaultTimeout(15000);
  for (stage of ['[data-tab="ai"]', '#ai-connect']) await page.click(stage);
  stage = 'account dialog';
  await page.waitForSelector('#cn-close');
  console.log('PASS account dialog');
  let failed = false;
  for (const provider of ['codex','claude']) {
    stage = provider;
    await page.click('#modal-box [data-login="'+provider+'"]');
    let last='', opened=false;
    for (let i=0; i<150; i++) {
      await sleep(1000);
      const status = await page.evaluate(p => {
        const row = document.querySelector('#modal-box [data-login="'+p+'"]').parentElement;
        return row.querySelector('.warn') ? 'failed' : row.querySelector('[data-reopen]') ? 'link available'
          : row.querySelector('[data-cancel-login]') ? 'browser requested' : row.querySelector('.spin') ? 'installing'
          : row.querySelector('.ok') ? 'already signed in' : 'idle';
      }, provider);
      if (last !== status) { console.log(provider,status); last=status; }
      if (status==='failed' || status==='already signed in') break;
      if (i%3===0 && (status.includes('browser') || status.includes('link') || i>=10)) {
        if (visible(provider)) { opened=true; break; }
        if (i>45 && status.includes('link')) break;
      }
    }
    console.log(provider, opened ? 'PASS provider visible in system browser' : 'FAIL no provider page observed');
    if (!opened) failed=true;
    const cancel = page.locator('#modal-box [data-cancel-login]').first();
    if (await cancel.isVisible()) await cancel.click();
    await sleep(4000);
  }
  await page.click('#cn-close');
  process.exit(failed ? 1 : 0);
})().catch(() => { console.error('Failed at', stage); process.exit(1); });
