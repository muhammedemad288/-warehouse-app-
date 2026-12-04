const { PGlite } = require('@electric-sql/pglite');
const { readFileSync } = require('node:fs');
const assert = require('node:assert/strict');
const A = '11111111-1111-4111-8111-111111111111';
const B = '22222222-2222-4222-8222-222222222222';
const dep = 'التغليف';
async function run(partial) {
  const db = new PGlite();
  const sql = (q, params) => db.query(q, params).then(result => result.rows);
  const file = path => db.exec(readFileSync(path,'utf8'));
  await file('tests/postgres-fixture.sql');
  await db.exec(`create table auth.users(id uuid primary key,email text);
    insert into auth.users values ('${A}','admin@example.invalid'),('${B}','keeper@example.invalid');
    insert into public.inventory_members values ('${A}');
    alter table public.warehouse_items add unique(code,store), add name_ar text default 'Item',
      add name_en text,add name_zh text,add unit text default 'count',
      add source text default 'local',add created_at timestamptz default now();`);
  for (const migration of ['v2_security_stability','v21_permissions','v4_performance','v41_stock_export','v42_excel_import']) {
    await file('supabase/'+migration+'.sql');
  }
  if (partial) await file('supabase/v43_inventory_control.sql');
  else await db.exec(`alter table public.warehouse_movements add constraint warehouse_movements_issue_department_check
    check (movement_type<>'out' or department is not null),
    add constraint warehouse_movements_plastic_receipt_shift_check
    check (movement_type<>'in' or store<>'plastic' or shift is not null);`);
  await db.exec(`insert into public.warehouse_items(code,store) values ('0001','main'),('0002','plastic');
    select set_config('request.jwt.claim.sub','${A}',false);
    select public.warehouse_set_user('${B}','storekeeper','main',true);
    insert into public.warehouse_movements(code,store,movement_type,quantity,movement_date)
    values ('0001','main','opening',10,current_date),('0002','plastic','opening',10,current_date);`);
  const balance = () => sql('select code,quantity from public.warehouse_stock_balances order by code');
  const before = await balance();
  await file('supabase/v43_release.sql');
  await file('supabase/v43_employee_reporting.sql');
  await file('supabase/v43_audit_activity.sql');
  await file('supabase/v432_controls.sql');
  await file('supabase/v432_reporting.sql');
  await file('supabase/v432_hardening.sql');
  assert.deepEqual(await balance(),before);
  assert.equal((await sql('select count(*)::integer as count from public.warehouse_movements where transaction_reference is null'))[0].count,0);
  await db.exec('set role authenticated');
  const rpc = async (expression, params = []) => (await sql('select '+expression+' as result',params))[0].result;
  const draft = [{code:'0001',store:'main',physical_count:'9',reference:'0004',reason:'check',row:7}];
  const preview = rows => rpc('public.warehouse_v43_preview_counts($1)',[JSON.stringify(rows)]);
  const confirm = (batch,rows) => rpc('public.warehouse_v43_confirm_counts($1,$2)',[batch,JSON.stringify(rows)]);
  const id = () => require('node:crypto').randomUUID();
  const issue = () => rpc(`public.record_warehouse_movement_v21('0001','main','out',1,current_date,'${dep}',null,$1,null,null)`,[id()]);
  const revert = (movement, request=id()) => rpc("public.warehouse_v43_correct('0001','main','undo',$1,$2)",[request,movement]);
  const snap = await preview(draft);
  assert.equal(snap.rows[0].row,7);
  assert.equal(snap.rows[0].difference,-1);
  await rpc("public.warehouse_v43_set_employee($1,'أحمد','Ahmed','艾哈迈德')",[A]);
  const original = await issue();
  await rpc("public.warehouse_v43_set_employee($1,null,'Ahmed updated',null)",[A]);
  const request = id();
  const reversal = await revert(original,request);
  assert.equal(await revert(original,request),reversal);
  await assert.rejects(revert(original),/ALREADY_REVERSED/);
  await assert.rejects(confirm(id(),snap.rows),/STALE_BALANCE/);
  const bad = await preview([draft[0],{...draft[0],store:'plastic',code:'does-not-exist'}]);
  assert.equal(bad.errors[0].error,'ITEM_NOT_FOUND');
  assert.equal((await confirm(id(),bad.rows)).accepted,0);
  const rows = (await preview(draft)).rows;
  const batch = id();
  const first = await confirm(batch,rows);
  assert.equal(first.adjustments,1);
  assert.deepEqual(await confirm(batch,rows),first);
  await assert.rejects(confirm(batch,[{...rows[0],reason:'changed'}]),/REQUEST_PAYLOAD_MISMATCH/);
  assert.equal((await preview(draft)).errors[0].error,'DUPLICATE_REFERENCE');
  const matched = await preview([{...draft[0],reference:'0005'}]);
  assert.equal((await confirm(id(),matched.rows)).matches,1);
  const positive = await preview([{...draft[0],code:'0002',store:'plastic',physical_count:'11'}]);
  assert.equal((await confirm(id(),positive.rows)).adjustments,1);
  const card = await rpc("public.warehouse_v43_card('0001','main')");
  assert.equal(card.find(r=>r.id===original).reversal_id,reversal);
  assert.equal(card.find(r=>r.id===original).employee_names.en,'Ahmed');
  const filtered=await rpc("public.warehouse_v43_card_filtered('0001','main',p_kind=>'out',p_query=>'Ahmed')");
  assert.equal(filtered.length,1);
  assert.match(filtered[0].transaction_reference,/^ISS-\d{8}-\d{4,}$/);
  assert.equal(filtered[0].balance_before,10);
  assert.deepEqual((await rpc("public.warehouse_v432_running_balances(array['0001'])"))[original],[10,9]);
  assert.equal(filtered[0].balance_after,9);
  const reversalPage=await rpc("public.warehouse_v4_movements('main','reversal')");
  assert.equal(reversalPage[0].original_movement_type,'out');
  assert.equal(reversalPage[0].employee_names.en,'Ahmed updated');
  const audit = await rpc("public.warehouse_v43_audit(p_kind=>'count_matched',p_actor=>'aHmEd UPDATED')");
  assert.equal(audit.length,1);
  const stock = await rpc("public.warehouse_v41_stock_export()");
  assert.equal(stock.rows[0].balance,9);
  assert.equal(stock.rows[0].reversals,1);
  assert.equal(stock.rows[0].adjustments,-1);
  await sql("select set_config('request.jwt.claim.sub',$1,false)",[B]);
  assert.equal((await balance()).length,1);
  assert.equal((await rpc('public.warehouse_v43_audit()')).length,0);
  await assert.rejects(preview(draft),/NOT_AUTHORIZED/);
  await assert.rejects(revert(original),/NOT_AUTHORIZED/);
  await assert.rejects(sql('delete from public.warehouse_movements'),/permission denied/);
  await assert.rejects(sql('update public.warehouse_v43_events set kind=kind'),/permission denied/);
  await assert.rejects(rpc("public.warehouse_v43_set_employee($1,null,'Unauthorized',null)",[B]),/NOT_AUTHORIZED/);
  assert.equal((await rpc("public.warehouse_v43_card_filtered('0002','plastic')")).length,0);
  await issue();
  await db.close();
  console.log(partial?'partial V4.3 passed':'V4.2 with production constraints passed');
}
run(false).then(()=>run(true)).catch(error=>{console.error(error);process.exit(1)});
