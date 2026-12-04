const {test,expect}=require('@playwright/test');
test('V42 actual Excel import, preview, rollback and scope',async({browser})=>{
 test.setTimeout(180000);
 const ctx=await browser.newContext({serviceWorkers:'block',viewport:{width:1280,height:800}});
 const allowed=new Set(['http://127.0.0.1:8766','https://yddvphitzvqfspfkpmxq.supabase.co']);
 await ctx.route('**/*',r=>allowed.has(new URL(r.request().url()).origin)?r.continue():r.abort());
 await ctx.routeWebSocket('**/*',ws=>{if(new URL(ws.url()).hostname==='yddvphitzvqfspfkpmxq.supabase.co')ws.connectToServer();else ws.close()});
 const page=await ctx.newPage(),errors=[];page.on('pageerror',e=>errors.push(e.message));
 await page.goto('http://127.0.0.1:8766/index.html');
 await page.locator('#authLanguageSelect').selectOption('en');
 async function login(email){await page.locator('#loginEmail').fill(email);await page.locator('#loginPassword').fill(process.env.TEST_PASSWORD);await page.locator('#loginButton').click();await expect(page.locator('#appShell')).toBeVisible({timeout:60000});}
 await login(process.env.TEST_EMAIL);
 await expect(page.locator('#v3UserRole')).toHaveText('Admin');
 const code='000V42-'+process.env.GITHUB_RUN_ID+'-'+process.env.GITHUB_RUN_ATTEMPT,date=new Date().toISOString().slice(0,10);
 const headers={items:['code','name_ar','name_en','name_zh','source','unit'],opening:['code','store','reference','quantity','date'],moves:['code','store','type','reference','quantity','date','department','shift','supplier','po']};
 await page.locator('[data-page=stock]:visible').first().click();
 async function open(kind){await page.locator('[data-action=excel-import]:visible').click();await page.locator('#importKind').selectOption(kind);}
 async function upload(kind,rows){const bytes=await page.evaluate(async ({header,rows})=>Array.from(new Uint8Array(await RefWmsXlsx.create([{name:'Import',rows:[header,...rows]}]).arrayBuffer())),{header:headers[kind],rows});await page.locator('#importFile').setInputFiles({name:'fixture.xlsx',mimeType:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',buffer:Buffer.from(bytes)});}
 const submit=()=>page.locator('#modalForm button[type=submit]');
 const close=()=>page.locator('#modalForm [data-close]').click();
 async function preview(){await submit().click();await expect(submit()).toHaveText('Confirm import',{timeout:30000});}
 async function commit(n){await submit().click();await expect(page.locator('#importStatus')).toHaveText('Saved: '+n,{timeout:30000});await expect(submit()).toBeEnabled({timeout:30000});}
 await open('items');
 const dl=page.waitForEvent('download');await page.locator('#importTemplate').click();const d=await dl;await d.saveAs('/tmp/v42-template.xlsx');
 await upload('items',[[code,'صنف اختبار','Import test','测试','local','count']]);await preview();await expect(page.locator('#importPreview')).toContainText(code);await commit(1);await close();
 await page.locator('#stockSearch').fill(code);await expect(page.locator('#stockTable tbody tr').filter({hasText:code})).toHaveCount(1,{timeout:20000});
 await open('items');await upload('items',[[code,'duplicate','','','local','count']]);await submit().click();await expect(page.locator('#importStatus')).toContainText('DUPLICATE_CODE',{timeout:30000});await expect(submit()).toHaveText('Preview');const err=page.waitForEvent('download');await page.locator('#importErrors').click();await (await err).saveAs('/tmp/v42-errors.xlsx');await close();
 await open('opening');await upload('opening',[[code,'main',code+'-open',100,date]]);await preview();await commit(1);await close();
 const moves=[[code,'main','in',code+'-in',50,date,'','','CI Supplier','PO-QA'],[code,'main','out',code+'-out',30,date,'التغليف','','','']];
 await open('moves');await upload('moves',moves);await preview();await commit(2);await close();
 await expect(page.locator('#stockTable tbody tr').filter({hasText:code})).toContainText('120',{timeout:30000});
 await open('moves');await upload('moves',moves);await preview();await commit(2);await close();
 await open('moves');await upload('moves',[[code,'main','out',code+'-bad',999,date,'التغليف','','','']]);await submit().click();await expect(page.locator('#importStatus')).toContainText('INSUFFICIENT_STOCK',{timeout:30000});await close();
 await page.locator('[data-page=movements]:visible').first().click();await page.locator('#moveSearch').fill(code);await expect(page.locator('#movesTable tbody tr')).toHaveCount(3,{timeout:30000});
 await page.locator('[data-page=reports]:visible').first().click();await expect(page.locator('#departmentItemsReport tbody tr').filter({hasText:code})).toContainText('30',{timeout:30000});
 await page.locator('[data-page=stock]:visible').first().click();await page.locator('#stockSearch').fill(code);await expect(page.locator('#stockTable tbody tr').filter({hasText:code})).toContainText('120');
 await page.locator('#logoutButton').click();await expect(page.locator('#loginForm')).toBeVisible();await login(process.env.TEST_KEEPER_EMAIL);await expect(page.locator('#v3UserRole')).toHaveText('Storekeeper');await page.locator('[data-page=stock]:visible').first().click();await expect(page.locator('[data-action=excel-import]:visible')).toHaveCount(0);await page.locator('#stockSearch').fill(code);await expect(page.locator('#stockTable tbody tr').filter({hasText:code})).toContainText('120');
 expect(errors).toEqual([]);await ctx.close();console.log('PASS: actual XLSX upload, preview, duplicate, opening, receipt, issue, retry, shortage, reports, and keeper UI scope');
});