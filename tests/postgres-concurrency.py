"""Actual concurrent database connections, isolated PostgreSQL service."""
import os, subprocess, time, uuid

def psql(sql):
    return subprocess.check_output(['psql','-X','-qAt','-v','ON_ERROR_STOP=1','-c',sql],text=True).strip()

u1='11111111-1111-4111-8111-111111111111'
u2='22222222-2222-4222-8222-222222222222'
def transaction(user, request, typ, qty):
    return ("BEGIN; SET LOCAL ROLE authenticated; "
        "SET LOCAL request.jwt.claim.sub = '"+user+"'; "
        "SELECT public.record_warehouse_movement_v2('TEST-001','main','"+typ+"',"+str(qty)+",CURRENT_DATE,"
        +("'Assembly'" if typ=='out' else "NULL")+",NULL,'"+request+"'); ")
def race(first,second):
    a=subprocess.Popen(['psql','-X','-qAt','-v','ON_ERROR_STOP=1'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env={**os.environ,'PGAPPNAME':'warehouse-race-first'})
    b=None
    try:
        a.stdin.write(first+"\n\\echo READY\n");a.stdin.flush()
        first_id=a.stdout.readline().strip()
        assert a.stdout.readline().strip()=='READY', 'first transaction did not reach barrier'
        b=subprocess.Popen(['psql','-X','-qAt','-v','ON_ERROR_STOP=1','-c',second+'COMMIT;'],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env={**os.environ,'PGAPPNAME':'warehouse-race-second'})
        deadline=time.monotonic()+12
        blocked=False
        while time.monotonic()<deadline:
            if psql("select exists(select 1 from pg_stat_activity where application_name='warehouse-race-second' and wait_event_type='Lock')")=='t':
                blocked=True;break
            if b.poll() is not None:break
            time.sleep(.1)
        assert blocked, 'second connection did not wait on a real database lock'
        a.stdin.write('COMMIT;\n\\q\n');a.stdin.flush()
        assert a.wait(timeout=10)==0
        out,err=b.communicate(timeout=15)
        return first_id,b.returncode,out.strip(),err
    finally:
        if a.poll() is None:a.kill();a.wait()
        if b is not None and b.poll() is None:b.kill();b.wait()

psql("insert into public.inventory_members values ('"+u1+"'),('"+u2+"'); insert into public.warehouse_items values ('TEST-001','main');")
psql(transaction(u1,str(uuid.uuid4()),'in',100)+'COMMIT;')
first,rc,out,err=race(transaction(u1,str(uuid.uuid4()),'out',60),transaction(u2,str(uuid.uuid4()),'out',60))
assert rc!=0 and 'INSUFFICIENT_STOCK:40' in err, (rc,err)
assert psql("select sum(case when movement_type='out' then -quantity else quantity end) from public.warehouse_movements")=='40'
assert psql("select count(*) from public.warehouse_movements where movement_type='out'")=='1'
print('PASS: distinct concurrent issues cannot overspend; balance 40')
rid=str(uuid.uuid4())
first,rc,out,err=race(transaction(u1,rid,'in',10),transaction(u1,rid,'in',10))
assert rc==0 and first==out,(first,rc,out,err)
assert psql("select count(*) from public.warehouse_movements where request_id='"+rid+"'")=='1'
assert psql("select sum(case when movement_type='out' then -quantity else quantity end) from public.warehouse_movements")=='50'
print('PASS: concurrent retry returns same ID once; balance 50')
