const { test, expect } = require('@playwright/test');
for (const viewport of [{width:1280,height:800},{width:390,height:844}]) {
 test('login and languages '+viewport.width, async ({browser}) => {
  const context=await browser.newContext({viewport,serviceWorkers:'block'});
  // No request may reach production or any external host.
  await context.route('**/*', route => new URL(route.request().url()).origin==='http://127.0.0.1:8765' ? route.continue() : route.abort());
  const page=await context.newPage();
  const errors=[]; page.on('pageerror',e=>errors.push(e.message));
  await page.goto('http://127.0.0.1:8765/index.html');
  await expect(page.locator('#loginForm')).toBeVisible();
  await expect(page.locator('#loginButton')).toBeVisible();
  for(const [lang,htmlLang,dir] of [['en','en','ltr'],['zh','zh-CN','ltr'],['ar','ar','rtl']]){
   await page.locator('#authLanguageSelect').selectOption(lang);
   await expect(page.locator('html')).toHaveAttribute('lang',htmlLang);
   await expect(page.locator('html')).toHaveAttribute('dir',dir);
  }
  await expect(page.locator('#appShell')).toBeHidden();
  expect(errors).toEqual([]);
  await context.close();
 });
}
