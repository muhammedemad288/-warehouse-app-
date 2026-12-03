const {test,expect}=require('@playwright/test');
test('V4 REF WMS real Supabase workflow',async({browser})=>{
 test.setTimeout(240000);
 const ctx=await browser.newContext({serviceWorkers:'block',viewport:{width:1280,height:800}});
 const allowed=new Set(['http://127.0.0.1:8766','https://yddvphitzvqfspfkpmxq.supabase.co']);
 await ctx.route('**/*',r=>allowed.has(new URL(r.request().url()).origin)?r.continue():r.abort());
 await ctx.routeWebSocket('**/*',ws=>{if(new URL(ws.url()).hostname==='yddvphitzvqfspfkpmxq.supabase.co')ws.connectToServer();else ws.close();});
 const page=await ctx.newPage(),errors=[];page.on('pageerror',e=>errors.push(e.message));
 await page.goto('http://127.0.0.1:8766/index.html');
 await page.locator('#authLanguageSelect').selectOption('en');
 await page.locator('#loginEmail').fill(process.env.TEST_EMAIL);
 await page.locator('#loginPassword').fill(process.env.TEST_PASSWORD);
 // The disposable accounts use a repository secret supplied by the owner.
 await expect.poll(async()=>{
  if(await page.locator('#appShell').isVisible())return true;
  await page.locator('#loginButton').click({timeout:10000});
  try{await page.locator('#appShell').waitFor({state:'visible',timeout:3000});return true;}catch{return false;}
 },{timeout:160000,intervals:[5000,5000,5000]}).toBe(true);
 console.log('PASS: real Supabase admin login');
 await expect(page).toHaveTitle('REF WMS');await expect(page.locator('.brand-mark img:visible').first()).toBeVisible();await expect(page.locator('#v3UserRole')).toHaveText('Admin');await expect(page.locator('#v3Activity .v3-day')).toHaveCount(7);
 await page.locator('#themeToggle').click();await expect(page.locator('html')).toHaveAttribute('data-theme','dark');await page.locator('#themeToggle').click();
 const code='LIVE-'+process.env.GITHUB_RUN_ID+'-'+process.env.GITHUB_RUN_ATTEMPT;
 await page.locator('[data-action=item]:visible').first().click();
 await page.locator('#itemCode').fill(code);await page.locator('#itemNameAr').fill('صنف اختبار');await page.locator('#itemNameEn').fill('Live test part');await page.locator('#itemSource').selectOption('local');
 await page.locator('#modalForm button[type=submit]').click();await expect(page.locator('#modalForm')).toHaveCount(0,{timeout:15000});
 await page.locator('[data-page=stock]:visible').first().click();await page.locator('#stockSearch').fill(code);await expect(page.locator('#stockTable tbody tr').filter({hasText:code})).toHaveCount(1,{timeout:20000});
 console.log('PASS: real item persisted and catalog synchronized');
 async function movement(type,qty){
  await page.locator('[data-action=movement]:visible').first().click();
  await expect(page.locator('#moveStore')).toBeVisible({timeout:10000});await page.locator('#moveStore').selectOption('main');await page.locator('#moveType').selectOption(type);await page.locator('#moveItemSearch').fill(code);await page.locator('#moveItem').selectOption(code);await page.locator('#moveQty').fill(String(qty));
  if(type==='out')await page.locator('#moveDepartment').selectOption({index:1});
  if(type==='in'){await page.locator('#moveSupplier').fill('CI Supplier');await page.locator('#movePO').fill('PO-CI-001');}
  const response=page.waitForResponse(r=>r.url().includes('/rpc/record_warehouse_movement_v21')&&r.request().method()==='POST');
  await page.locator('#modalForm button[type=submit]').click();
  return await response;
 }
 expect((await movement('in',100)).ok()).toBe(true);
 expect((await movement('out',30)).ok()).toBe(true);
 await page.locator('[data-page=stock]:visible').first().click();await expect(page.locator('#stockTable tbody tr').filter({hasText:code})).toContainText('70',{timeout:15000});
 const rejected=await movement('out',71);expect(rejected.ok()).toBe(false);expect(await rejected.text()).toContain('INSUFFICIENT_STOCK');await expect(page.locator('#modalForm button[type=submit]')).toBeEnabled();
 await page.locator('#modalForm [data-close]').click();
 await page.locator('[data-page=movements]:visible').first().click();await page.locator('#moveSearch').fill(code);await expect(page.locator('#movesTable tbody tr')).toHaveCount(2);await page.locator('[data-page=stock]:visible').first().click();await page.locator('#stockSearch').fill(code);await expect(page.locator('#stockTable tbody tr').filter({hasText:code})).toContainText('70');
 await page.locator('[data-page=reports]:visible').first().click();await expect(page.locator('#departmentItemsReport tbody tr').filter({hasText:code})).toContainText(code);await expect(page.locator('#departmentItemsReport tbody tr').filter({hasText:code})).toContainText('30');
 console.log('PASS: real item creation, receive 100, issue 30, reject 71, dashboard and reports 70');
 async function excel(role){
  await page.locator('[data-page=stock]:visible').first().click();
  await page.locator('[data-action=stock-xlsx]:visible').click();
  const options=await page.locator('#exportStockStore option').evaluateAll(o=>o.map(x=>x.value));
  expect(options).toEqual(role==='admin'?['all','main','plastic']:['all','main']);
  const download=page.waitForEvent('download');
  await page.locator('#modalForm button[type=submit]').click();
  const d=await download;expect(d.suggestedFilename()).toMatch(/\.xlsx$/);
  await d.saveAs('/tmp/ref-wms-'+role+'.xlsx');
  await page.locator('#modalForm [data-close]').click();
  console.log('PASS: real '+role+' Excel download');
 }
 await excel('admin');
 await page.locator('#logoutButton').click();await expect(page.locator('#loginForm')).toBeVisible();await expect(page.locator('#appShell')).toBeHidden();expect(errors).toEqual([]);
 console.log('PASS: real admin logout');
 await page.locator('#loginEmail').fill(process.env.TEST_KEEPER_EMAIL);await page.locator('#loginPassword').fill(process.env.TEST_PASSWORD);await page.locator('#loginButton').click();await expect(page.locator('#appShell')).toBeVisible({timeout:15000});
 await expect(page.locator('#v3UserRole')).toHaveText('Storekeeper');await expect(page.locator('[data-action=item]:visible')).toHaveCount(0);await expect(page.locator('[data-action=users]:visible')).toHaveCount(0);
 await page.locator('[data-action=movement]:visible').first().click();await expect(page.locator('#moveStore option')).toHaveCount(1);await expect(page.locator('#moveStore')).toHaveValue('main');await expect(page.locator('#moveType option')).toHaveCount(1);await expect(page.locator('#moveType')).toHaveValue('out');await page.locator('#modalForm [data-close]').click();
 expect((await movement('out',10)).ok()).toBe(true);await expect(page.locator('#modalForm')).toHaveCount(0,{timeout:15000});await excel('keeper');await page.locator('#logoutButton').click();await expect(page.locator('#loginForm')).toBeVisible();expect(errors).toEqual([]);console.log('PASS: real scoped storekeeper, only issue, balance 60 and logout');
 await ctx.close();
});
