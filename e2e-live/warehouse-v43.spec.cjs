const { test, expect } = require('@playwright/test');
const { randomUUID } = require('node:crypto');
const { writeFileSync } = require('node:fs');

const base = 'https://yddvphitzvqfspfkpmxq.supabase.co';
const key = 'sb_publishable_RTwlCgrGHkJ1k0qSKDibPg_FVBzlOZK';
const app = 'http://127.0.0.1:8766/index.html';

async function authenticate(request,email) {
 const response=await request.post(base+'/auth/v1/token?grant_type=password',{
  headers:{apikey:key},data:{email,password:process.env.TEST_PASSWORD}
 });
 expect(response.ok()).toBeTruthy();
 const session=await response.json();
 return { headers:{apikey:key,Authorization:'Bearer '+session.access_token}, id:session.user.id };
}
async function rpc(request,session,name,data={},error=null) {
 const response=await request.post(base+'/rest/v1/rpc/'+name,{headers:session.headers,data});
 const body=await response.text();
 const result=body?JSON.parse(body):null;
 if(error) {
  expect(response.ok()).toBeFalsy();
  expect(result.message).toContain(error);
 } else expect(response.ok(),JSON.stringify(result)).toBeTruthy();
 return result;
}

test('V4.3 live corrections, immutable ledger, atomic counts and scoped access',async({page,request})=>{
 test.setTimeout(120000);
 await page.route('**/*',route=>{
  const origin=new URL(route.request().url()).origin;
  return [new URL(app).origin,base].includes(origin)?route.continue():route.abort();
 });
 const admin=await authenticate(request,process.env.TEST_EMAIL);
 const keeper=await authenticate(request,process.env.TEST_KEEPER_EMAIL);
 const code='V43-'+randomUUID().slice(0,12),plasticCode=code+'-P';
 const date=new Intl.DateTimeFormat('en-CA',{timeZone:'Africa/Cairo'}).format(new Date());
 const yesterday=new Date(Date.parse(date+'T00:00Z')-86400000).toISOString().slice(0,10);
 const adminRpc=(name,data,error)=>rpc(request,admin,name,data,error);
 const keeperRpc=(name,data,error)=>rpc(request,keeper,name,data,error);
 const move=(type,qty,day=date,caller=adminRpc,error=null)=>caller('record_warehouse_movement_v21',{
  p_code:code,p_store:'main',p_type:type,p_quantity:qty,p_movement_date:day,
  p_department:type==='out'?'التغليف':null,p_shift:null,p_request_id:randomUUID(),
  p_supplier_name:type==='in'?'CI supplier':null,p_po_number:type==='in'?code:null
 },error);
 const correct=(original,requestId=randomUUID(),caller=adminRpc,error=null)=>caller('warehouse_v43_correct',{
  p_code:code,p_store:'main',p_reason:'CI return',p_request:requestId,p_original:original
 },error);
 const draft=(physical,reference=code,other={})=>({
  code,store:'main',physical_count:String(physical),reference,reason:'CI physical inventory',...other
 });
 const preview=(...rows)=>adminRpc('warehouse_v43_preview_counts',{p_rows:rows});
 const confirm=(batch,rows,error=null)=>adminRpc('warehouse_v43_confirm_counts',{p_batch:batch,p_rows:rows},error);

 await adminRpc('warehouse_v42_import_items',{p_preview:false,p_rows:[
  {code,name_ar:code,source:'local',unit:'count'},
  {code:plasticCode,name_ar:plasticCode,source:'internal',unit:'count'}
 ]});
 const receipt=await move('in',100,yesterday),out=await move('out',30,yesterday);
 const historic=await adminRpc('warehouse_v4_reports',{p_from:yesterday,p_to:yesterday,p_limit:101});
 expect(historic.groups.find(row=>row.department==='التغليف')?.lines).toBeGreaterThan(0);
 await correct(receipt,randomUUID(),adminRpc,'INSUFFICIENT_STOCK');

 await page.goto(app);
 await page.locator('#authLanguageSelect').selectOption('en');
 await page.locator('#loginEmail').fill(process.env.TEST_EMAIL);
 await page.locator('#loginPassword').fill(process.env.TEST_PASSWORD);
 await page.locator('#loginButton').click();
 await expect(page.locator('#appShell')).toBeVisible();
 await page.locator('[data-page=stock]:visible').first().click();
 await page.locator('#stockSearch').fill(code);
 await page.locator('[data-card="'+code+'"]').click();
 await expect(page.locator('#cardBody')).toContainText('70');
 const reverseButton=page.locator('[data-reverse="'+out+'"]');
 await reverseButton.click();
 await page.locator('#modalForm [name=reason]').fill('CI reversal');
 await page.locator('#modalForm [type=submit]').click();
 await expect(page.locator('#modalForm')).toBeVisible();
 await page.locator('#modalForm [type=checkbox]').check();
 await page.locator('#modalForm [type=submit]').click();
 await expect(page.locator('#cardBody')).toContainText('Reversed');
 await correct(out,randomUUID(),adminRpc,'ALREADY_REVERSED');
 await correct(out,randomUUID(),keeperRpc,'NOT_AUTHORIZED');
 const stale=(await preview(draft(95))).rows;
 const movement=await move('out',1);
 const requestId=randomUUID(),reversal=await correct(movement,requestId);
 expect(await correct(movement,requestId)).toBe(reversal);
 await confirm(randomUUID(),stale,'STALE_BALANCE');

 const invalid=await preview(draft(95),draft(2,code+'-bad',{code:code+'-missing',row:12}));
 expect(invalid.errors).toEqual([{row:12,code:code+'-missing',error:'ITEM_NOT_FOUND'}]);
 expect((await confirm(randomUUID(),invalid.rows)).accepted).toBe(0);
 const good=await preview(draft(95),draft(10,code+'-P',{code:plasticCode,store:'plastic'}));
 const batch=randomUUID(),posted=await confirm(batch,good.rows);
 expect(posted.adjustments).toBe(2);
 expect(await confirm(batch,good.rows)).toEqual(posted);
 await confirm(batch,[{...good.rows[0],reason:'changed'},good.rows[1]],'REQUEST_PAYLOAD_MISMATCH');
 expect((await preview(draft(95))).errors[0].error).toBe('DUPLICATE_REFERENCE');
 const matched=await preview(draft(95,code+'-matched'));
 expect((await confirm(randomUUID(),matched.rows)).matches).toBe(1);
 const audit=await adminRpc('warehouse_v43_audit',{p_reference:code+'-matched'});
 expect(audit[0].kind).toBe('count_matched');
 expect(await keeperRpc('warehouse_v43_audit',{p_reference:code+'-matched'})).toEqual([]);
 await keeperRpc('warehouse_v43_preview_counts',{p_rows:[draft(95)]},'NOT_AUTHORIZED');
 await keeperRpc('warehouse_v43_confirm_counts',{p_batch:randomUUID(),p_rows:good.rows},'NOT_AUTHORIZED');
 await move('in',1,date,keeperRpc,'NOT_AUTHORIZED');

 await page.locator('[data-action=adjust]:visible').click();
 await page.locator('#modalForm [name=physical_count]').fill('95');
 await page.locator('#modalForm [name=reference]').fill(code+'-ui');
 await page.locator('#modalForm [name=reason]').fill('Matched count from card');
 await expect(page.locator('#countConfirm')).toBeDisabled();
 await page.locator('#modalForm [type=submit]').click();
 await expect(page.locator('#countPreview')).toContainText('95');
 await expect(page.locator('#countConfirm')).toBeEnabled();
 let firstPayload;
 await page.route('**/rpc/warehouse_v43_confirm_counts',async route=>{
  firstPayload=route.request().postDataJSON();
  const saved=await route.fetch();
  expect(saved.ok()).toBeTruthy();
  await route.abort('failed');
 },{times:1});
 await page.locator('#countConfirm').focus();
 await page.keyboard.press('Enter');
 await expect(page.locator('#countStatus')).toContainText('Posting failed');
 const retry=page.waitForRequest(r=>r.url().endsWith('/rpc/warehouse_v43_confirm_counts'));
 await page.locator('#countConfirm').click();
 expect((await retry).postDataJSON()).toEqual(firstPayload);
 await expect(page.locator('#modalForm')).toHaveCount(0);
 expect((await adminRpc('warehouse_v43_audit',{p_reference:code+'-ui'}))).toHaveLength(1);

 await page.locator('[data-page=stock]:visible').first().click();
 await page.locator('[data-action=count]:visible').click();
 const file=await page.evaluate(async ({code})=>{
  const sheet={name:'Count',rows:[['code','store','physical_count','reference','reason'],
   [code,'main',95,'00019','Excel matched'],[code+'-missing','main',1,'00020','Excel invalid']]};
  return Array.from(new Uint8Array(await RefWmsXlsx.create([sheet]).arrayBuffer()));
 },{code});
 await page.locator('#modalForm [name=file]').setInputFiles({name:'count.xlsx',
  mimeType:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',buffer:Buffer.from(file)});
 await expect(page.locator('#countPreview')).toContainText('ITEM_NOT_FOUND');
 await expect(page.locator('#countPreview')).toContainText('00019');
 await expect(page.locator('#countConfirm')).toBeDisabled();
 await expect(page.locator('#countErrors')).toBeVisible();
 await page.locator('#modalForm [data-close]').click();

 const stock=(await adminRpc('warehouse_v41_stock_export')).rows.find(row=>row.code===code);
 expect(stock.balance).toBe(95);
 expect(stock.opening+stock.receiving-stock.issuing+stock.reversals+stock.adjustments).toBe(stock.balance);
 expect(stock.reversals).toBe(31);
 expect(stock.adjustments).toBe(-5);
 await page.locator('[data-action=stock-xlsx]:visible').click();
 const workbook=page.waitForEvent('download');
 await page.locator('#modalForm [type=submit]').click();
 await (await workbook).saveAs('/tmp/ref-wms-v43.xlsx');
 writeFileSync('/tmp/ref-wms-v43-code',code);
 await page.locator('#modalForm [data-close]').click();
 const reportToday=await adminRpc('warehouse_v4_reports',{p_from:yesterday,p_to:date,p_limit:101});
 expect(reportToday.details.some(row=>row.code===code)).toBeFalsy();
 const historicalStock=(await adminRpc('warehouse_v41_stock_export',{p_as_of:yesterday})).rows.find(row=>row.code===code);
 expect(historicalStock.balance).toBe(70);

 const rawMutation=await request.delete(base+'/rest/v1/warehouse_movements?id=eq.'+out,{headers:admin.headers});
 expect(rawMutation.ok()).toBeFalsy();
 const race=await Promise.allSettled([move('out',60),move('out',60)]);
 expect(race.filter(x=>x.status==='fulfilled')).toHaveLength(1);
 expect(race.find(x=>x.status==='rejected').reason.message).toContain('INSUFFICIENT_STOCK');

 const initial=await keeperRpc('my_warehouse_access');
 expect(initial).toEqual({role:'storekeeper',scope:'main'});
 try{
  for(const scope of ['plastic','all']){
   await adminRpc('warehouse_set_user',{p_user_id:keeper.id,p_role:'storekeeper',p_scope:scope,p_active:true});
   const balances=await keeperRpc('warehouse_v4_overview',{p_today:date,p_catalog:false});
   expect(balances.balances[plasticCode]).toBe(10);
   expect(code in balances.balances).toBe(scope==='all');
   await keeperRpc('warehouse_v43_preview_counts',{p_rows:[draft(0)]},'NOT_AUTHORIZED');
  }
 }finally{
  await adminRpc('warehouse_set_user',{p_user_id:keeper.id,p_role:'storekeeper',p_scope:'main',p_active:true});
 }
});

test('V4.3 employee snapshots and 100 - 30 + 50 - 5 reconciliation',async({page,request})=>{
 test.setTimeout(120000);
 await page.setViewportSize({width:390,height:844});
 await page.route('**/*',route=>{
  const origin=new URL(route.request().url()).origin;
  return [new URL(app).origin,base].includes(origin)?route.continue():route.abort();
 });
 const admin=await authenticate(request,process.env.TEST_EMAIL);
 const call=(name,args)=>rpc(request,admin,name,args);
 const previous=(await call('warehouse_v43_employees')).find(row=>row.user_id===admin.id);
 const code='00'+BigInt('0x'+randomUUID().replaceAll('-','').slice(0,15)).toString();
 const date=new Intl.DateTimeFormat('en-CA',{timeZone:'Africa/Cairo'}).format(new Date());
 const setNames=(names={})=>call('warehouse_v43_set_employee',{p_user_id:admin.id,p_ar:names.ar||null,p_en:names.en||null,p_zh:names.zh||null});
 const record=(type,qty,material=code)=>call('record_warehouse_movement_v21',{
  p_code:material,p_store:'main',p_type:type,p_quantity:qty,p_movement_date:date,p_department:type==='out'?'التغليف':null,
  p_shift:null,p_request_id:randomUUID(),p_supplier_name:type==='in'?'=@Unsafe test':null,p_po_number:type==='in'?'00042':null
 });
 try {
  await setNames({ar:'اسم قديم',en:'Previous operator',zh:'原操作员'});
  await call('warehouse_v42_import_items',{p_preview:false,p_rows:[{code,name_ar:'صنف اختبار',name_en:'CI stock card',name_zh:'测试物料',source:'local',unit:'count'}]});
  const opening=await record('opening',100);
  await record('out',30);
  await setNames({ar:'اسم جديد',en:'Current operator',zh:'现操作员'});
  await record('in',50);
  const receiptCode='R-'+randomUUID().slice(0,12);
  await call('warehouse_v42_import_items',{p_preview:false,p_rows:[{code:receiptCode,name_ar:'عكس الاستلام',source:'local',unit:'count'}]});
  const receipt=await record('in',1,receiptCode);
  await call('warehouse_v43_correct',{p_code:receiptCode,p_store:'main',p_reason:'Receipt cancellation test',p_request:randomUUID(),p_original:receipt});
  const receiptMovements=await call('warehouse_v43_card_filtered',{p_code:receiptCode,p_store:'main',p_kind:'reversal'});
  expect(receiptMovements[0]).toMatchObject({original_movement_type:'in',delta:-1,balance_after:0});
  await page.goto(app);
  await page.locator('#authLanguageSelect').selectOption('en');
  await page.locator('#loginEmail').fill(process.env.TEST_EMAIL);
  await page.locator('#loginPassword').fill(process.env.TEST_PASSWORD);
  await page.locator('#loginButton').click();
  await expect(page.locator('#appShell')).toBeVisible();
  await page.locator('[data-page=stock]:visible').first().click();
  await page.locator('#stockSearch').fill(code);
  await page.locator('[data-card="'+code+'"]').click();
  await expect(page.locator('#cardBody')).toContainText('120');
  await expect(page.locator('#cardBody')).toContainText('Previous operator');
  await expect(page.locator('#cardBody')).toContainText('Current operator');
  await expect(page.locator('#cardBody')).not.toContainText(admin.id);
  expect(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1)).toBe(true);
  await page.locator('[data-action=adjust]:visible').click();
  const form=page.locator('#modalForm');
  await form.locator('[name=physical_count]').fill('115');
  await expect(page.locator('#countDifference')).toHaveText('-5');
  await expect(page.locator('#countDirection')).toHaveText('Shortage');
  await form.locator('[name=reference]').fill(code+'-count');
  await form.locator('[name=reason]').fill('=COUNT');
  await expect(page.locator('#countConfirm')).toBeDisabled();
  await form.locator('[type=submit]').click();
  await expect(page.locator('#countConfirm')).toBeEnabled();
  await page.locator('#countConfirm').click();
  await expect(page.locator('#cardBody')).toContainText('115');
  const rows=await call('warehouse_v43_card_filtered',{p_code:code,p_store:'main',p_kind:'adjustment'});
  expect(rows).toHaveLength(1);
  expect(rows[0]).toMatchObject({balance_before:120,balance_after:115,delta:-5});
  const summary=await call('warehouse_v43_card_totals',{p_code:code,p_store:'main'});
  expect(summary).toEqual({opening:100,receipts:50,issues:30,reversals:0,adjustments:-5,balance:115});
  const report=await call('warehouse_v4_reports',{p_from:date,p_to:date,p_limit:101});
  expect(report.details.find(row=>row.code===code)).toMatchObject({qty:30,employees:[{en:'Previous operator'}]});
  const audit=await call('warehouse_v43_audit',{p_reference:code+'-count',p_actor:'Current operator'});
  expect(audit[0]).toMatchObject({employee_names:{en:'Current operator'},details:{posted_balance_before:120,posted_balance_after:115}});
  expect((await call('warehouse_v43_card_filtered',{p_code:code,p_store:'main'})).find(row=>row.id===opening).employee_names.en).toBe('Previous operator');
  await page.locator('#cardFilters [name=kind]').selectOption('adjustment');
  await page.locator('#cardFilters [type=submit]').click();
  await expect(page.locator('#cardBody tbody tr')).toHaveCount(1);
  const card=page.waitForEvent('download');
  await page.locator('#cardExport').click();
  await (await card).saveAs('/tmp/ref-wms-final-card.xlsx');
  await page.locator('#languageSelect').selectOption('zh');
  await expect(page.locator('#cardBody')).toContainText('现操作员');
  await page.locator('#languageSelect').selectOption('ar');
  await expect(page.locator('html')).toHaveAttribute('dir','rtl');
  await expect(page.locator('#cardBody')).toContainText('اسم جديد');
  await page.locator('#themeToggle').click();
  await expect(page.locator('html')).toHaveAttribute('data-theme','dark');
  await page.locator('#languageSelect').selectOption('en');
  await page.locator('[data-page=movements]:visible').first().click();
  await page.locator('#moveSearch').fill(code);
  await expect(page.locator('#movesTable tbody tr')).toHaveCount(4);
  const csv=page.waitForEvent('download');
  await page.locator('[data-action=export-csv]:visible').click();
  await (await csv).saveAs('/tmp/ref-wms-final-movements.csv');
  const excel=page.waitForEvent('download');
  await page.locator('[data-action=moves-xlsx]:visible').click();
  await (await excel).saveAs('/tmp/ref-wms-final-movements.xlsx');
  await page.locator('[data-page=stock]:visible').first().click();
  await page.locator('#stockSearch').fill(code);
  await expect(page.locator('#stockTable tbody tr').first()).toContainText('115');
  const json=page.waitForEvent('download');
  await page.locator('[data-action=backup]:visible').click();
  await (await json).saveAs('/tmp/ref-wms-final-data.json');
  writeFileSync('/tmp/ref-wms-final-code',code);
 } finally {
  await setNames(previous.employee_names);
 }
});

test('V4.3.2 references, reconciliation and period integrity',async({page,request})=>{
 test.setTimeout(120000);
 const admin=await authenticate(request,process.env.TEST_EMAIL),keeper=await authenticate(request,process.env.TEST_KEEPER_EMAIL);
 const call=(name,data,error)=>rpc(request,admin,name,data,error);
 const code='000'+BigInt('0x'+randomUUID().replaceAll('-','').slice(0,18)).toString();
 const other='V432-'+randomUUID().slice(0,12);
 const date=new Intl.DateTimeFormat('en-CA',{timeZone:'Africa/Cairo'}).format(new Date());
 const prior=new Date(Date.parse(date+'T00:00Z')-86400000).toISOString().slice(0,10);
 const future=new Date(Date.parse(date+'T00:00Z')+86400000).toISOString().slice(0,10);
 const record=(type,qty,extra={},error=null)=>call('record_warehouse_movement_v21',{
  p_code:code,p_store:'main',p_type:type,p_quantity:qty,p_movement_date:date,p_department:type==='out'?'التغليف':null,
  p_shift:null,p_request_id:randomUUID(),p_supplier_name:type==='in'?'TEST only':null,p_po_number:type==='in'?'000432':null,...extra
 },error);
 const count=async(qty,reason)=>{
  const preview=await call('warehouse_v43_preview_counts',{p_rows:[{code,store:'main',physical_count:String(qty),reason}]});
  expect(preview.errors).toEqual([]);
  return call('warehouse_v43_confirm_counts',{p_batch:randomUUID(),p_rows:preview.rows});
 };
 await call('warehouse_v42_import_items',{p_preview:false,p_rows:[
  {code,name_ar:'تجربة مطابقة',name_en:'Reconciliation demo',name_zh:'对账测试',source:'local',unit:'count'},
  {code:other,name_ar:'صنف صفري',source:'local',unit:'count'}
 ]});
 await record('opening',1000,{p_movement_date:prior});
 await record('opening',2,{},'OPENING_ALREADY_POSTED');
 await record('in',1,{p_movement_date:future},'FUTURE_MOVEMENT_DATE');
 const sharedRequest=randomUUID();
 const first=await record('in',500,{p_request_id:sharedRequest});
 expect(await record('in',500,{p_request_id:sharedRequest})).toBe(first);
 await Promise.all([record('out',250),record('out',50).then(id=>call('warehouse_v43_correct',{
  p_code:code,p_store:'main',p_reason:'TEST reversal',p_request:randomUUID(),p_original:id
 }))]);
 const down=await count(1230,'shortage'),up=await count(1240,'surplus');
 expect(down.references[0].transaction_reference).toMatch(/^ADJ-\d{8}-\d{4,}$/);
 expect(up.references[0].count_reference).toMatch(/^CNT-\d{8}-\d{4,}$/);
 const matching=await count(1240,'recording');
 expect(matching.references[0].transaction_reference).toBeNull();
 expect(matching.references[0].count_reference).toMatch(/^CNT-/);
 const reconciliation=(await call('warehouse_v432_inventory',{p_codes:[code,other],p_from:date,p_to:date,p_mode:'reconciliation'}))
  .find(row=>row.code===code);
 expect(reconciliation).toMatchObject({beginning:1000,opening:0,receipts:500,issues:300,reversals:50,negative_adjustments:20,positive_adjustments:10,closing:1240});
 const historical=await call('warehouse_v432_inventory',{p_codes:[code],p_to:prior});
 expect(historical[0].closing).toBe(1000);
 for(const mode of ['zero','slow'])expect((await call('warehouse_v432_inventory',{p_codes:[other],p_mode:mode}))[0].movement_status).toBe('no_history');
 const card=await call('warehouse_v43_card_filtered',{p_code:code,p_store:'main'});
 const references=card.map(row=>row.transaction_reference);
 expect(new Set(references).size).toBe(card.length);
 expect(card[0].balance_after).toBe(1240);
 expect((await call('warehouse_v432_movements',{p_query:references[0],p_codes:[code]}))[0].id).toBe(card[0].id);
 const report=await call('warehouse_v432_activity',{p_mode:'department',p_codes:[code],p_from:date,p_to:date});
 expect(report[0].quantity).toBe(250);
 await call('warehouse_v432_update_item',{p_code:code,p_store:'main',p_ar:'تجربة مطابقة',p_en:'Reconciliation demo',p_zh:'对账测试',p_active:false});
 await record('out',1,{},'MATERIAL_INACTIVE');
 expect((await call('warehouse_v432_inventory',{p_codes:[code]}))[0]).toMatchObject({active:false,closing:1240});
 await rpc(request,keeper,'warehouse_v432_update_item',{p_code:code,p_store:'main',p_ar:'TEST',p_en:null,p_zh:null,p_active:true},'NOT_AUTHORIZED');
 await call('warehouse_v432_update_item',{p_code:code,p_store:'main',p_ar:'تجربة مطابقة',p_en:'Reconciliation demo',p_zh:'对账测试',p_active:true});
 const periodDate=new Date(Date.UTC(1900+Math.floor(Math.random()*50),0,1)+Math.floor(Math.random()*360)*86400000).toISOString().slice(0,10);
 const scope={p_store:'main',p_from:periodDate,p_to:periodDate};
 const review=await call('warehouse_v432_period_review',scope);
 const closed=await call('warehouse_v432_close_period',{...scope,p_signature:review.signature});
 try {
  await record('out',1,{p_movement_date:periodDate},'PERIOD_CLOSED');
  await call('warehouse_v432_reopen_period',{p_id:closed,p_reason:''},'REOPEN_REASON_REQUIRED');
 }finally{await call('warehouse_v432_reopen_period',{p_id:closed,p_reason:'TEST exercise completed'});}
 const events=await call('warehouse_v43_audit',{p_reference:closed});
 expect(events.map(row=>row.kind)).toEqual(['period_reopened','period_closed']);
 await page.route('**/*',route=>{
  const origin=new URL(route.request().url()).origin;
  return [new URL(app).origin,base].includes(origin)?route.continue():route.abort();
 });
 await page.goto(app);
 await page.locator('#authLanguageSelect').selectOption('en');
 await page.locator('#loginEmail').fill(process.env.TEST_EMAIL);
 await page.locator('#loginPassword').fill(process.env.TEST_PASSWORD);
 await page.locator('#loginButton').click();
 await expect(page.locator('#appShell')).toBeVisible();
 await page.locator('[data-page=reports]:visible').first().click();
 const form=page.locator('#inventoryFilters');
 await form.locator('[name=mode]').selectOption('reconciliation');
 await form.locator('[name=codes]').fill(code+'\n'+other);
 await form.locator('[name=from]').fill(date);
 await form.locator('[name=to]').fill(date);
 await form.locator('button[type=submit]').click();
 await expect(page.locator('#inventoryResults tbody tr').filter({hasText:code})).toContainText('1240');
 const download=page.waitForEvent('download');
 await page.locator('#inventoryExport').click();
 await (await download).saveAs('/tmp/ref-wms-432-reconciliation.xlsx');
 writeFileSync('/tmp/ref-wms-432-code',code);
 await page.locator('[data-page=movements]:visible').first().click();
 await page.locator('#moveSearch').fill(references[0]);
 await expect(page.locator('#movesTable tbody tr')).toHaveCount(1);
 await expect(page.locator('#movesTable tbody tr')).toContainText(references[0]);
});
