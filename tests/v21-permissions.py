import subprocess,uuid
A='11111111-1111-4111-8111-111111111111'
B='22222222-2222-4222-8222-222222222222'
C='33333333-3333-4333-8333-333333333333'
def sql(s,user=None,denied=None):
    if user:s=f"begin; set local role authenticated; set local request.jwt.claim.sub='{user}'; "+s+"; commit;"
    r=subprocess.run(['psql','-X','-qAt','-v','ON_ERROR_STOP=1','-c',s],capture_output=True,text=True)
    if denied:
        assert r.returncode and denied in r.stderr,(s,r.stdout,r.stderr)
        return
    assert not r.returncode,(s,r.stderr)
    return r.stdout.strip()
def move(code,store,kind,qty,supplier=None,po=None,rid=None):
    def q(x):return "'"+x+"'" if x else 'null'
    return f"select public.record_warehouse_movement_v21('{code}','{store}','{kind}',{qty},current_date,{q('Assembly' if kind=='out' else None)},{q('Day' if kind=='in' and store=='plastic' else None)},'{rid or uuid.uuid4()}',{q(supplier)},{q(po)})"
sql(f"select public.warehouse_set_user('{B}','storekeeper','main',true)",A)
sql(f"select public.warehouse_set_user('{C}','storekeeper','plastic',true)",A)
assert sql("select count(*) from public.warehouse_list_users()",A)=='3'
sql("select * from public.warehouse_list_users()",B,denied='NOT_AUTHORIZED')
sql(f"select public.warehouse_set_user('{B}','admin','all',true)",B,denied='NOT_AUTHORIZED')
sql(f"select public.warehouse_set_user('{A}','storekeeper','main',false)",A,denied='SELF_CHANGE_NOT_ALLOWED')
sql("insert into public.warehouse_items values ('MAIN','main'),('PLASTIC','plastic')",A)
sql("insert into public.warehouse_items values ('BAD','main')",B,denied='row-level security')
sql(move('MAIN','main','in',100),A,denied='SUPPLIER_PO_REQUIRED')
rid=str(uuid.uuid4())
first=sql(move('MAIN','main','in',100,'Supplier A','PO-001',rid),A)
assert first==sql(move('MAIN','main','in',100,'Supplier A','PO-001',rid),A)
sql(move('MAIN','main','in',100,'Supplier B','PO-001',rid),A,denied='REQUEST_PAYLOAD_MISMATCH')
sql(move('PLASTIC','plastic','in',50),A)
assert sql("select string_agg(code,',') from public.warehouse_items",B)=='MAIN'
assert sql("select string_agg(code,',') from public.warehouse_items",C)=='PLASTIC'
assert sql("select count(*) from public.warehouse_movements where store='plastic'",B)=='0'
sql(move('MAIN','main','in',10,'Supplier','PO-2'),B,denied='NOT_AUTHORIZED')
sql(move('MAIN','main','opening',10),B,denied='NOT_AUTHORIZED')
sql(move('PLASTIC','plastic','out',1),B,denied='NOT_AUTHORIZED')
sql("select public.record_warehouse_movement('MAIN','main','in',1,current_date,null,null)",B,denied='permission denied')
sql(f"select public.record_warehouse_movement_v2('MAIN','main','in',1,current_date,null,null,'{uuid.uuid4()}')",B,denied='permission denied')
sql(move('MAIN','main','out',30),B)
sql(move('MAIN','main','out',71),B,denied='INSUFFICIENT_STOCK')
sql(move('PLASTIC','plastic','out',10),C)
assert sql("select sum(case when movement_type='out' then -quantity else quantity end) from public.warehouse_movements where code='MAIN'")=='70'
assert sql("select supplier_name||':'||po_number from public.warehouse_movements where code='MAIN' and movement_type='in'")=='Supplier A:PO-001'
sql(f"select public.warehouse_set_user('{B}','storekeeper','main',false)",A)
assert sql("select count(*) from public.warehouse_items",B)=='0'
sql(move('MAIN','main','out',1),B,denied='NOT_AUTHORIZED')
print('PASS: roles, scopes, blocked legacy RPCs, supplier/PO, duplicate protection, stock, disabled account, admin management')
