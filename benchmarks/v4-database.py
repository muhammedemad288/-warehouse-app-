import subprocess,time,uuid,json,concurrent.futures,statistics,os,math
V43=os.environ.get('REF_WMS_BENCH_RELEASE')=='43'
DEPARTMENT='التغليف' if V43 else 'Assembly'
A='11111111-1111-4111-8111-111111111111'; B='22222222-2222-4222-8222-222222222222'
def sql(q,user=None,deny=None):
 if user:q=f"begin;set local role authenticated;set local request.jwt.claim.sub='{user}';"+q+";commit;"
 r=subprocess.run(['psql','-X','-qAt','-v','ON_ERROR_STOP=1','-c',q],capture_output=True,text=True)
 if deny:
  assert r.returncode and deny in r.stderr,r.stderr
  return
 assert not r.returncode,r.stderr
 return r.stdout.strip()
def rpc(q,user=A):return json.loads(sql('select '+q,user))
def move(code,qty,rid,user=A):return sql(f"select public.record_warehouse_movement_v21('{code}','main','out',{qty},current_date,'{DEPARTMENT}',null,'{rid}',null,null)",user)
sql("alter table public.warehouse_items add name_ar text not null default 'Material',add name_en text,add name_zh text,add source text not null default 'local',add unit text not null default 'count',add created_at timestamptz not null default now();create unique index fixture_code_store on public.warehouse_items(code,store);create index fixture_moves_code_store on public.warehouse_movements(code,store);create index fixture_moves_date on public.warehouse_movements(movement_date desc);create index fixture_moves_type_date on public.warehouse_movements(movement_type,movement_date desc);")
sql("insert into public.warehouse_items(code,store) select 'MAT-'||lpad(i::text,5,'0'),'main' from generate_series(1,10000)i;insert into public.warehouse_items(code,store,source) values ('PLASTIC','plastic','internal');")
sql(f"select public.warehouse_set_user('{B}','storekeeper','main',true)",A)
sql(f"set request.jwt.claim.sub='{A}';insert into public.warehouse_movements(code,store,movement_type,quantity,movement_date,department,created_at,request_id,supplier_name,po_number) select 'MAT-'||lpad((((i-1)%10000)+1)::text,5,'0'),'main',case when ((i-1)/10000)%2=0 then 'in' else 'out' end,case when ((i-1)/10000)%2=0 then 100 else 1 end,current_date-((i-1)/10000)%365,case when ((i-1)/10000)%2=1 then '{DEPARTMENT}' end,now()-((1000000-i)*interval '1 second'),gen_random_uuid(),case when ((i-1)/10000)%2=0 then 'Supplier A' end,case when ((i-1)/10000)%2=0 then 'PO-'||i end from generate_series(1,1000000)i;insert into public.warehouse_movements(code,store,movement_type,quantity,movement_date,shift) values ('PLASTIC','plastic','in',50,current_date,'Day');analyze public.warehouse_movements;")
subprocess.run(['psql','-X','-v','ON_ERROR_STOP=1','-f','supabase/v4_performance.sql'],check=True)
if V43:
 for file in ['v41_stock_export','v42_excel_import','v43_release','v43_employee_reporting','v43_audit_activity','v432_controls','v432_reporting','v432_hardening','v432_query_plans']:
  subprocess.run(['psql','-X','-v','ON_ERROR_STOP=1','-f','supabase/'+file+'.sql'],check=True)
sql("analyze public.warehouse_stock_balances;analyze public.warehouse_movements;")
assert sql("select count(*) from (select code,store,sum(case when movement_type='out' then -quantity else quantity end) quantity from public.warehouse_movements group by code,store except select code,store,quantity from public.warehouse_stock_balances)t")=='0'
def timed(q,user=A):
 t=time.perf_counter();v=rpc(q,user);return round((time.perf_counter()-t)*1000,1),v
ms,overview=timed("public.warehouse_v4_overview(current_date,true)")
assert len(overview['items'])==10001 and len(overview['recent'])==6 and overview['balances']['MAT-00001']==4950
m2,refresh=timed("public.warehouse_v4_overview(current_date,false)")
assert refresh['items'] is None
delta_ms,delta=timed("public.warehouse_v4_overview(current_date,false,array['MAT-00001'])")
assert delta['items'] is None and delta['balances']=={'MAT-00001':4950}
assert 'PLASTIC' not in rpc("public.warehouse_v4_overview(current_date,true)",B)['balances']
assert rpc("public.warehouse_v4_movements('plastic','all','',null,null,101)",B)==[]
p1,first=timed("public.warehouse_v4_movements('all','all','',null,null,101)")
last=first[99]
p2,second=timed(f"public.warehouse_v4_movements('all','all','','{last['created_at']}','{last['id']}',101)")
assert len(first)==101 and len(second)==101 and not set(x['id'] for x in first[:100])&set(x['id'] for x in second[:100])
search,matched=timed("public.warehouse_v4_movements('main','all','MAT-00001',null,null,101)")
assert len(matched)==100 and all(x['code']=='MAT-00001' for x in matched)
report,result=timed("public.warehouse_v4_reports(null,null,0,100)")
assert result['total']==10000 and len(result['details'])==100 and result['groups'][0]['lines']==500000
rid=str(uuid.uuid4());firstid=move('MAT-00001',30,rid,B);assert firstid==move('MAT-00001',30,rid,B)
assert rpc("public.warehouse_v4_overview(current_date,false)",B)['balances']['MAT-00001']==4920
sql("update public.warehouse_stock_balances set quantity=0",B,deny='permission denied')
assert sql("select has_function_privilege('anon','public.warehouse_v4_overview(date,boolean,text[])','execute')")=='f'
def issue(i):
 t=time.perf_counter();move(f'MAT-{i:05d}',1,str(uuid.uuid4()),B);return (time.perf_counter()-t)*1000
t=time.perf_counter()
with concurrent.futures.ThreadPoolExecutor(max_workers=20) as e: durations=list(e.map(issue,range(1,21)))
wall=(time.perf_counter()-t)*1000
assert sql("select count(*) from public.warehouse_movements")=='1000022'
assert sql("select count(*) from (select code,store,sum(case when movement_type='out' then -quantity else quantity end) quantity from public.warehouse_movements group by code,store except select code,store,quantity from public.warehouse_stock_balances)t")=='0'
print('V4_DB_RESULT '+json.dumps(dict(items=10001,movements=1000001,initial_ms=ms,refresh_ms=m2,initial_json_mib=round(len(json.dumps(overview).encode())/1048576,3),refresh_json_mib=round(len(json.dumps(refresh).encode())/1048576,3),delta_ms=delta_ms,delta_json_bytes=len(json.dumps(delta).encode()),first_page_ms=p1,next_page_ms=p2,search_ms=search,full_history_report_ms=report,issue_median_ms=round(statistics.median(durations),1),issue_batch_ms=round(wall,1),checks='PASS')),flush=True)

if V43:
 queries={
  'inventory_reconciliation':"public.warehouse_v432_inventory(p_from=>current_date-20,p_to=>current_date,p_limit=>101)",
  'multiple_codes':"public.warehouse_v432_inventory(p_codes=>array['MAT-00001','MAT-00100','MAT-10000'])",
  'card':"public.warehouse_v43_card_filtered('MAT-00001','main')",
  'audit':"public.warehouse_v43_audit()",
  'report':"public.warehouse_v4_reports()",
  'stock_export':"public.warehouse_v41_stock_export()",
  'count_preview':"""public.warehouse_v43_preview_counts(
   (select jsonb_agg(jsonb_build_object('code','MAT-'||lpad(i::text,5,'0'),
     'store','main','reference','BENCH','reason','Benchmark','physical_count',4950))
    from generate_series(1,500)i))"""
 }
 for name,query in queries.items():
  observations=[]
  errors=0
  for sample in range(9):
   start=time.perf_counter()
   try:
    payload=sql('select '+query,A)
   except AssertionError:
    errors+=1
    continue
   observations.append(((time.perf_counter()-start)*1000,len(payload.encode())))
  times=sorted(ms for ms,size in observations)
  print('V43_DB_RESULT '+json.dumps(dict(operation=name,attempts=9,errors=errors,
    median_ms=round(statistics.median(times),1) if times else None,
    p95_ms=round(times[math.ceil(len(times)*.95)-1],1) if times else None,
    bytes_median=statistics.median(size for ms,size in observations) if observations else None)),flush=True)
  assert not errors

if V43:
 confirmations=[]
 for sample in range(9):
  start=time.perf_counter()
  response=sql('''select public.warehouse_v43_confirm_counts(gen_random_uuid(),(
   public.warehouse_v43_preview_counts((select jsonb_agg(jsonb_build_object(
    'code',code,'store',store,'reason','Benchmark matched count','physical_count',quantity))
    from (select code,store,quantity from public.warehouse_stock_balances where store='main'
     order by code limit 500)b))->'rows'))''',A)
  assert json.loads(response)['matches']==500
  confirmations.append(((time.perf_counter()-start)*1000,len(response.encode())))
 durations=sorted(t for t,_ in confirmations)
 print('V43_DB_RESULT '+json.dumps(dict(operation='confirm_500_matched',attempts=9,errors=0,
  median_ms=round(statistics.median(durations),1),p95_ms=round(durations[math.ceil(len(durations)*.95)-1],1),
  bytes_median=statistics.median(n for _,n in confirmations))),flush=True)
 assert sql('select count(*)=count(distinct transaction_reference) from public.warehouse_movements')=='t'
