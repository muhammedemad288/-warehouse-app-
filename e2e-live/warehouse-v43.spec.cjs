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
