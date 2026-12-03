import subprocess,time,uuid,concurrent.futures,json,statistics
U='11111111-1111-4111-8111-111111111111'
def sql(q):
    return subprocess.check_output(['psql','-X','-qAt','-v','ON_ERROR_STOP=1','-c',q],text=True).strip()
def timed(q):
    t=time.perf_counter(); result=sql(q);return round((time.perf_counter()-t)*1000,1),result
def issue(n):
    q=f"begin; set local role authenticated; set local request.jwt.claim.sub='{U}'; select public.record_warehouse_movement_v21('MAT-{n:05d}','main','out',1,current_date,'Assembly',null,'{uuid.uuid4()}',null,null); commit;"
    return timed(q)[0]
def summarize(vals):
    vals=sorted(vals);return {'median_ms':round(statistics.median(vals),1),'p95_ms':vals[int(.95*(len(vals)-1))],'max_ms':max(vals)}
sql("alter table public.warehouse_items add name_ar text not null default 'Material', add name_en text,add name_zh text,add source text not null default 'local',add unit text not null default 'count',add created_at timestamptz not null default now();create unique index fixture_code_lower on public.warehouse_items(lower(code));create unique index fixture_code_store on public.warehouse_items(code,store);create index fixture_moves_code_store on public.warehouse_movements(code,store);create index fixture_moves_date on public.warehouse_movements(movement_date desc);create index fixture_moves_type_date on public.warehouse_movements(movement_type,movement_date desc);")
sql("insert into public.warehouse_items(code,store) select 'MAT-'||lpad(i::text,5,'0'),'main' from generate_series(1,10000)i;")
for size in [10000,100000,1000000]:
    start=time.perf_counter()
    sql(f"truncate public.warehouse_movements;set request.jwt.claim.sub='{U}';insert into public.warehouse_movements(code,store,movement_type,quantity,movement_date,department,created_at,request_id,supplier_name,po_number) select 'MAT-'||lpad((((i-1)%10000)+1)::text,5,'0'),'main',case when ((i-1)/10000)%2=0 then 'in' else 'out' end,case when ((i-1)/10000)%2=0 then 100 else 1 end,current_date-((i-1)/10000)%365,case when ((i-1)/10000)%2=1 then 'Assembly' end,now()-((%d-i)*interval '1 second'),gen_random_uuid(),case when ((i-1)/10000)%2=0 then 'Benchmark Supplier' end,case when ((i-1)/10000)%2=0 then 'PO-'||i end from generate_series(1,%d)i;analyze public.warehouse_movements;"%(size,size))
    seed=round(time.perf_counter()-start,2)
    sizebytes=int(sql("select pg_total_relation_size('public.warehouse_movements')"))
    ms0,_=timed("select id,code,quantity from public.warehouse_movements order by created_at,id limit 500")
    msend,_=timed(f"select id,code,quantity from public.warehouse_movements order by created_at,id limit 500 offset {size-500}")
    t=time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=20) as e: vals=list(e.map(issue,range(1,21)))
    wall=round((time.perf_counter()-t)*1000,1)
    assert sql("select count(*) from public.warehouse_movements")==str(size+20)
    assert sql("select count(*) from (select code from public.warehouse_movements group by code having sum(case when movement_type='out' then -quantity else quantity end)<0)s")=='0'
    print('DB_RESULT '+json.dumps({'items':10000,'movements':size,'table_and_indexes_mib':round(sizebytes/1048576,1),'seed_s':seed,'first_page_ms':ms0,'last_page_ms':msend,'concurrent_20':summarize(vals),'batch_wall_ms':wall,'committed':20}),flush=True)
