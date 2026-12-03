const {chromium}=require('@playwright/test');
const {performance}=require('node:perf_hooks');
const n=Number(process.argv[2]), k=Number(process.argv[3]);
const items=Array.from({length:k},(_,i)=>({code:'MAT-'+String(i+1).padStart(5,'0'),name_ar:'صنف '+(i+1),name_en:'Material '+(i+1),source:'local',store:'main',unit:'count',created_at:'2026-01-01T00:00:00Z'}));
const moves=Array.from({length:n},(_,i)=>({id:String(i+1),code:items[i%k].code,store:'main',movement_type:Math.floor(i/k)%2===0?'in':'out',quantity:Math.floor(i/k)%2===0?100:1,movement_date:'2026-12-03',department:Math.floor(i/k)%2===1?'Assembly':null,created_at:new Date(Date.UTC(2026,0,1)+i*1000).toISOString(),supplier_name:'Benchmark Supplier',po_number:'PO-'+i}));
(async()=>{
const b=await chromium.launch({headless:true});
try{
 const ctx=await b.newContext({viewport:{width:1280,height:800},serviceWorkers:'block'});
 const user={id:'11111111-1111-4111-8111-111111111111',aud:'authenticated',role:'authenticated',email:'test@example.invalid',app_metadata:{},user_metadata:{},created_at:new Date().toISOString()};
 const enc=o=>Buffer.from(JSON.stringify(o)).toString('base64url');
 const jwt=enc({alg:'HS256',typ:'JWT'})+'.'+enc({sub:user.id,aud:'authenticated',role:'authenticated',exp:Math.floor(Date.now()/1000)+3600})+'.Zml4dHVyZQ';
 let calls=0,bytes=0;
 await ctx.routeWebSocket('**/*',ws=>ws.close());
 await ctx.route('**/*',async route=>{
 const req=route.request(),u=new URL(req.url());
 if(u.origin==='http://127.0.0.1:8765')return route.continue();
 if(u.hostname!=='ailhqlwfckgumzervopj.supabase.co')return route.abort();
 const send=obj=>{const body=JSON.stringify(obj);return route.fulfill({status:200,contentType:'application/json',body,headers:{'access-control-allow-origin':'*','access-control-allow-headers':'*','access-control-allow-methods':'GET,POST,OPTIONS','access-control-expose-headers':'content-range'}})};
 if(req.method()==='OPTIONS')return send({});
 if(u.pathname==='/auth/v1/token')return send({access_token:jwt,refresh_token:'fixture',token_type:'bearer',expires_in:3600,user});
 if(u.pathname==='/rest/v1/rpc/my_warehouse_access')return send({role:'admin',scope:'all'});
 if(['/rest/v1/warehouse_items','/rest/v1/warehouse_movements'].includes(u.pathname)){
 const offset=Number(u.searchParams.get('offset')||0),limit=Number(u.searchParams.get('limit')||500),src=u.pathname.endsWith('items')?items:moves;
 const part=src.slice(offset,offset+limit);calls++;bytes+=Buffer.byteLength(JSON.stringify(part));return send(part);
 }
 return route.abort();
 });
 const p=await ctx.newPage();p.setDefaultTimeout(90000);const errors=[];p.on('pageerror',e=>errors.push(e.message));
 await p.goto('http://127.0.0.1:8765/index.html');await p.locator('#authLanguageSelect').selectOption('en');
 await p.locator('#loginEmail').fill(user.email);await p.locator('#loginPassword').fill('fixture-only');
 const t=performance.now();await p.locator('#loginButton').click();await p.locator('#appShell').waitFor({state:'visible',timeout:90000});const login=performance.now()-t;
 const initialCalls=calls, initialBytes=bytes;
 const rows=await p.locator('#movesTable tbody tr').count();if(rows!==n)throw Error('Expected '+n+' movement rows, got '+rows);
 const t2=performance.now();await p.locator('[data-page=movements]:visible').first().click();await p.locator('#movesTable tbody tr').first().waitFor({state:'visible'});const nav=performance.now()-t2;
 const t3=performance.now();await p.locator('#moveSearch').fill('MAT-00001');await p.waitForFunction(expected=>document.querySelectorAll('#movesTable tbody tr').length===expected,Math.ceil(n/k));const search=performance.now()-t3;
 if(errors.length)throw Error(errors.join('; '));
 console.log('UI_RESULT '+JSON.stringify({items:k,movements:n,login_ms:Math.round(login),nav_ms:Math.round(nav),search_ms:Math.round(search),rendered_rows:rows,api_calls:initialCalls,json_mib:+(initialBytes/1048576).toFixed(2),network:'local intercepted mock',status:'PASS'}));
}finally{await b.close()}
})().catch(e=>{console.error('UI_ERROR '+e.message);process.exitCode=1});
