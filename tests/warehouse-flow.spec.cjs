const {test,expect}=require('@playwright/test');
const {randomUUID}=require('node:crypto');
test('isolated UI workflow: auth, item, receive, retry, issue, reports and logout',async({browser})=>{
 const ctx=await browser.newContext({serviceWorkers:'block',viewport:{width:1280,height:800}});
 const items=[],moves=[],requests=[],overviewRequests=[];
 let member=true, failOnce=true;
 const user={id:'11111111-1111-4111-8111-111111111111',aud:'authenticated',role:'authenticated',email:'fixture@example.invalid',app_metadata:{},user_metadata:{},created_at:new Date().toISOString()};
 const enc=o=>Buffer.from(JSON.stringify(o)).toString('base64url');
 const jwt=enc({alg:'HS256',typ:'JWT'})+'.'+enc({sub:user.id,aud:'authenticated',role:'authenticated',exp:Math.floor(Date.now()/1000)+3600})+'.Zml4dHVyZQ';
 await ctx.routeWebSocket('**/*',ws=>ws.close());
 await ctx.route('**/*',async route=>{
  const req=route.request(),u=new URL(req.url()),p=u.pathname,method=req.method();
  if(u.origin==='http://127.0.0.1:8765')return route.continue();
  // Every external request is intercepted: no production credentials or writes.
  if(u.hostname!=='ailhqlwfckgumzervopj.supabase.co')return route.abort();
  const send=(body,status=200)=>route.fulfill({status,contentType:'application/json',body:JSON.stringify(body),headers:{'access-control-allow-origin':'*','access-control-allow-headers':'*','access-control-allow-methods':'GET,POST,OPTIONS','access-control-expose-headers':'content-range'}});
  if(method==='OPTIONS')return send({});
  if(p==='/auth/v1/token')return send({access_token:jwt,refresh_token:'fixture',token_type:'bearer',expires_in:3600,user});
  if(p==='/auth/v1/logout')return send({});
  if(p==='/rest/v1/rpc/my_warehouse_access')return send(member?{role:'admin',scope:'all'}:null);
  if(p==='/rest/v1/warehouse_items'){
   if(method==='POST'){items.push(req.postDataJSON());return send({},201);}
   return send(items);
  }
  if(p==='/rest/v1/warehouse_movements')throw Error('V4 must not request raw full ledger');
  if(p==='/rest/v1/rpc/warehouse_v4_overview'){const q=req.postDataJSON(),balances={},activity={};overviewRequests.push(q);for(const m of moves){balances[m.code]=(balances[m.code]||0)+(m.movement_type==='out'?-m.quantity:m.quantity);const a=activity[m.movement_date]??={day:m.movement_date,ins:0,outs:0,total:0};a.total++;if(m.movement_type==='in')a.ins++;if(m.movement_type==='out')a.outs++;}return send({access:{role:'admin',scope:'all'},items:q.p_catalog?items:null,balances:q.p_codes?Object.fromEntries(Object.entries(balances).filter(([k])=>q.p_codes.includes(k))):balances,recent:[...moves].reverse().slice(0,6),activity:Object.values(activity)});}
  if(p==='/rest/v1/rpc/warehouse_v4_movements')return send([...moves].reverse());
  if(p==='/rest/v1/rpc/warehouse_v4_reports'){const out=moves.filter(m=>m.movement_type==='out');return send({groups:out.map(m=>({department:m.department,items:1,lines:1})),details:out.map(m=>({department:m.department,store:m.store,code:m.code,lines:1,qty:m.quantity})),total:out.length});}
  if(p==='/rest/v1/rpc/record_warehouse_movement_v21'){
   const b=req.postDataJSON();requests.push(b);
   if(!b.p_request_id)return send({message:'REQUEST_ID_REQUIRED'},400);
   const prior=moves.find(m=>m.request_id===b.p_request_id);
   if(prior)return send(prior.id);
   const balance=moves.filter(m=>m.code===b.p_code).reduce((n,m)=>n+(m.movement_type==='out'?-1:1)*m.quantity,0);
   if(b.p_type==='out'&&b.p_quantity>balance)return send({message:'INSUFFICIENT_STOCK: '+balance},400);
   const row={id:randomUUID(),code:b.p_code,store:b.p_store,movement_type:b.p_type,quantity:b.p_quantity,movement_date:b.p_movement_date,department:b.p_department,shift:b.p_shift,supplier_name:b.p_supplier_name,po_number:b.p_po_number,request_id:b.p_request_id,created_at:new Date().toISOString()};
   moves.push(row);
   if(failOnce){failOnce=false;return send({message:'simulated lost response'},503);}
   return send(row.id);
  }
  return route.abort();
 });
 const page=await ctx.newPage();const errors=[];page.on('pageerror',e=>errors.push(e.message));
 await page.goto('http://127.0.0.1:8765/index.html');
 await page.locator('#authLanguageSelect').selectOption('en');
 await page.locator('#loginEmail').fill(user.email);await page.locator('#loginPassword').fill('fixture-only');await page.locator('#loginButton').click();
 await expect(page.locator('#appShell')).toBeVisible();
 await expect(page.locator('#v3Activity .v3-day')).toHaveCount(7);await expect(page.locator('#v3UserRole')).toHaveText('Admin');
 await page.locator('#themeToggle').click();await expect(page.locator('html')).toHaveAttribute('data-theme','dark');await page.locator('#themeToggle').click();await expect(page.locator('html')).toHaveAttribute('data-theme','light');
 await page.locator('#sidebarToggle').click();await expect(page.locator('html')).toHaveClass(/v3-collapsed/);await page.locator('#sidebarToggle').click();await expect(page.locator('html')).not.toHaveClass(/v3-collapsed/);
 await page.locator('[data-action=item]:visible').first().click();
 await page.locator('#itemCode').fill('TEST-001');await page.locator('#itemNameAr').fill('صنف اختبار');await page.locator('#itemNameEn').fill('Test part');await page.locator('#itemSource').selectOption('local');
 await page.locator('#modalForm button[type=submit]').click();await expect(page.locator('#modalForm')).toHaveCount(0);await expect(page.locator('#statAllItems')).toHaveText('1');
 async function movement(type,qty){
  await page.locator('[data-action=movement]:visible').first().click();
  await page.locator('#moveStore').selectOption('main');await page.locator('#moveType').selectOption(type);await page.locator('#moveItem').selectOption('TEST-001');await page.locator('#moveQty').fill(String(qty));
  if(type==='out')await page.locator('#moveDepartment').selectOption({index:1});
  if(type==='in'){await page.locator('#moveSupplier').fill('Supplier A');await page.locator('#movePO').fill('PO-001');}
  await page.locator('#modalForm button[type=submit]').click();
 }
 await movement('in',100);
 await expect.poll(()=>requests.length).toBe(1);await expect(page.locator('#modalForm button[type=submit]')).toBeEnabled();
 await page.locator('#modalForm button[type=submit]').click();await expect(page.locator('#modalForm')).toHaveCount(0);await expect(page.locator('#mainQty')).toHaveText('100 pcs');
 expect(requests[0].p_request_id).toBe(requests[1].p_request_id);expect(requests[0].p_supplier_name).toBe('Supplier A');expect(requests[0].p_po_number).toBe('PO-001');expect(moves).toHaveLength(1);
 await movement('out',30);await expect(page.locator('#modalForm')).toHaveCount(0);await expect(page.locator('#mainQty')).toHaveText('70 pcs');expect(overviewRequests.some(q=>q.p_catalog===false&&q.p_codes?.length===1&&q.p_codes[0]==='TEST-001')).toBeTruthy();await expect(page.locator('#v3Activity .v3-bar.out').last()).toHaveAttribute('title',/: 1$/);
 await movement('out',71);await expect.poll(()=>requests.length).toBe(4);await expect(page.locator('#modalForm')).toBeVisible();await expect(page.locator('#modalForm button[type=submit]')).toBeEnabled();expect(moves).toHaveLength(2);
 await page.locator('#modalForm [data-close]').click();
 await page.locator('[data-page=stock]:visible').first().click();await expect(page.locator('#stockTable tbody tr')).toContainText('70');
 await page.locator('[data-page=reports]:visible').first().click();await expect(page.locator('#departmentItemsReport tbody tr')).toContainText('TEST-001');await expect(page.locator('#departmentItemsReport tbody tr')).toContainText('30');
 await page.locator('#logoutButton').click();await expect(page.locator('#loginForm')).toBeVisible();await expect(page.locator('#appShell')).toBeHidden();expect(errors).toEqual([]);
 await ctx.close();
});

for (const scope of ['main','plastic','all']) {
 test('storekeeper can issue only within '+scope,async({browser})=>{
  const ctx=await browser.newContext({serviceWorkers:'block',viewport:scope==='plastic'?{width:390,height:844}:{width:1280,height:800}});
  const user={id:'22222222-2222-4222-8222-222222222222',aud:'authenticated',role:'authenticated',email:'fixture@example.invalid',app_metadata:{},user_metadata:{},created_at:new Date().toISOString()};
  const enc=o=>Buffer.from(JSON.stringify(o)).toString('base64url');
  const jwt=enc({alg:'HS256',typ:'JWT'})+'.'+enc({sub:user.id,aud:'authenticated',role:'authenticated',exp:Math.floor(Date.now()/1000)+3600})+'.Zml4dHVyZQ';
  await ctx.routeWebSocket('**/*',ws=>ws.close());
  await ctx.route('**/*',async route=>{
   const req=route.request(),u=new URL(req.url());
   if(u.origin==='http://127.0.0.1:8765')return route.continue();
   if(u.hostname!=='ailhqlwfckgumzervopj.supabase.co')return route.abort();
   const send=body=>route.fulfill({status:200,contentType:'application/json',body:JSON.stringify(body),headers:{'access-control-allow-origin':'*','access-control-allow-headers':'*','access-control-allow-methods':'GET,POST,OPTIONS'}});
   if(req.method()==='OPTIONS')return send({});
   if(u.pathname==='/auth/v1/token')return send({access_token:jwt,refresh_token:'fixture',token_type:'bearer',expires_in:3600,user});
   if(u.pathname==='/rest/v1/rpc/my_warehouse_access')return send({role:'storekeeper',scope});
   if(u.pathname==='/rest/v1/warehouse_items')return send(['main','plastic'].filter(x=>scope==='all'||x===scope).map(x=>({code:x,name_ar:x,name_en:x,source:x==='main'?'local':'internal',store:x,unit:'count'})));
   if(u.pathname==='/rest/v1/rpc/warehouse_v4_overview')return send({access:{role:'storekeeper',scope},items:['main','plastic'].filter(x=>scope==='all'||x===scope).map(x=>({code:x,name_ar:x,name_en:x,source:x==='main'?'local':'internal',store:x,unit:'count'})),balances:{},recent:[],activity:[]});
   return route.abort();
  });
  const page=await ctx.newPage();
  await page.goto('http://127.0.0.1:8765/index.html');
  await page.locator('#authLanguageSelect').selectOption('en');
  await page.locator('#loginEmail').fill(user.email);await page.locator('#loginPassword').fill('fixture-only');await page.locator('#loginButton').click();
  await expect(page.locator('#appShell')).toBeVisible();
  await expect(page.locator('[data-action=item]:visible')).toHaveCount(0);expect(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1)).toBe(true);
  await expect(page.locator('[data-action=users]:visible')).toHaveCount(0);
  await page.locator('[data-action=movement]:visible').first().click();
  await expect(page.locator('#moveType option')).toHaveCount(1);
  await expect(page.locator('#moveType')).toHaveValue('out');
  expect(await page.locator('#moveStore option').evaluateAll(options=>options.map(o=>o.value))).toEqual(scope==='all'?['plastic','main']:[scope]);
  await expect(page.locator('#supplierField')).toBeHidden();await expect(page.locator('#poField')).toBeHidden();
  await ctx.close();
 });
}
