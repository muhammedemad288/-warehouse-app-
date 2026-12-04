begin;

-- Accept either the V4.2 production schema or the partially deployed V4.3 schema.
alter table public.warehouse_movements
  add column if not exists movement_kind text not null default 'normal'
    check (movement_kind in ('normal','reversal','adjustment')),
  add column if not exists reversed_movement_id uuid unique references public.warehouse_movements(id),
  add column if not exists correction_reason text,
  add column if not exists count_reference text,
  add column if not exists expected_balance numeric,
  add column if not exists physical_count numeric;
alter table public.warehouse_movements
  drop constraint if exists warehouse_movements_issue_department_check,
  drop constraint if exists warehouse_movements_plastic_receipt_shift_check,
  add constraint warehouse_movements_issue_department_check
    check (movement_kind <> 'normal' or movement_type <> 'out' or department is not null) not valid,
  add constraint warehouse_movements_plastic_receipt_shift_check
    check (movement_kind <> 'normal' or movement_type <> 'in' or store <> 'plastic' or shift is not null) not valid;

alter table public.warehouse_stock_balances
  add column if not exists balance_version bigint not null default 0;

revoke insert, update, delete, truncate on public.warehouse_movements, public.warehouse_stock_balances
  from public, anon, authenticated;
revoke execute on function public.record_warehouse_movement(text,text,text,numeric,date,text,text),
  public.record_warehouse_movement_v2(text,text,text,numeric,date,text,text,uuid)
  from public, anon, authenticated;
drop function if exists public.warehouse_v43_counts(jsonb,boolean);

create or replace function warehouse_private.update_stock_balance() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op='UPDATE' and (old.code,old.store,old.movement_type,old.quantity) is not distinct from (new.code,new.store,new.movement_type,new.quantity) then return new; end if;
 if tg_op in ('DELETE','UPDATE') then
  insert into public.warehouse_stock_balances(code,store,quantity,balance_version)
  values(old.code,old.store,case when old.movement_type='out' then old.quantity else -old.quantity end,1)
  on conflict(code,store) do update set quantity=public.warehouse_stock_balances.quantity+excluded.quantity,
    balance_version=public.warehouse_stock_balances.balance_version+1;
 end if;
 if tg_op in ('INSERT','UPDATE') then
  insert into public.warehouse_stock_balances(code,store,quantity,balance_version)
  values(new.code,new.store,case when new.movement_type='out' then -new.quantity else new.quantity end,1)
  on conflict(code,store) do update set quantity=public.warehouse_stock_balances.quantity+excluded.quantity,
    balance_version=public.warehouse_stock_balances.balance_version+1;
 end if;
 if tg_op='DELETE' then return old; else return new; end if;
end $$;
revoke all on function warehouse_private.update_stock_balance() from public,anon,authenticated;

-- The existing V4.2 RPC chain still handles request IDs and supplier metadata.
create or replace function public.record_warehouse_movement(
  p_code text, p_store text, p_type text, p_quantity numeric, p_movement_date date,
  p_department text default null, p_shift text default null
) returns uuid language plpgsql security definer set search_path='' as $$
declare
  available numeric;
  movement_id uuid;
  department_value text := nullif(trim(p_department),'');
  shift_value text := nullif(trim(p_shift),'');
begin
  if p_store is null or p_store not in ('main','plastic')
     or p_type is null or p_type not in ('in','out','opening') or p_movement_date is null then
    raise exception 'INVALID_MOVEMENT';
  end if;
  if not public.warehouse_access(p_store,p_type <> 'out') then
    raise exception 'NOT_AUTHORIZED';
  end if;
  if p_quantity is null or p_quantity::text in ('NaN','Infinity','-Infinity')
     or p_quantity <= 0 or p_quantity <> trunc(p_quantity,6) then
    raise exception 'INVALID_QUANTITY';
  end if;
  if p_type='out' and (department_value is null or department_value not in
     ('التجميع الأولى','التشكيل الحرارى','المكابس','تجميع الوحدات','حقن الكابينه',
      'حقن الباب','التجميع النهائى','التغليف')) then
    raise exception 'RECEIVING_DEPARTMENT_REQUIRED';
  end if;
  if p_type='in' and p_store='plastic' and
     (shift_value is null or shift_value not in ('صباحية','مسائية')) then
    raise exception 'SHIFT_REQUIRED';
  end if;

  perform 1 from public.warehouse_items where code=p_code and store=p_store for update;
  if not found then raise exception 'ITEM_NOT_IN_SELECTED_WAREHOUSE'; end if;

  select coalesce((select quantity from public.warehouse_stock_balances
                   where code=p_code and store=p_store),0) into available;
  if p_type='out' and p_quantity > available then
    raise exception 'INSUFFICIENT_STOCK:%', available;
  end if;

  insert into public.warehouse_movements
    (code,store,movement_type,quantity,movement_date,department,shift,created_at,created_by)
  values
    (p_code,p_store,p_type,p_quantity,p_movement_date,department_value,
     case when p_type='in' and p_store='plastic' then shift_value end,clock_timestamp(),auth.uid())
  returning id into movement_id;
  return movement_id;
end $$;

create or replace function public.record_warehouse_movement_v2(p_code text,p_store text,p_type text,p_quantity numeric,p_movement_date date,p_department text,p_shift text,p_request_id uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_existing public.warehouse_movements%rowtype;
begin
 if auth.uid() is null or not public.is_inventory_member() then raise exception 'NOT_AUTHORIZED'; end if;
 if p_request_id is null then raise exception 'REQUEST_ID_REQUIRED'; end if;
 if p_quantity is null or p_quantity::text in ('NaN','Infinity','-Infinity') or p_quantity <= 0 then raise exception 'INVALID_QUANTITY'; end if;
 if p_type is null or p_type not in ('in','out','opening') or p_movement_date is null then raise exception 'INVALID_MOVEMENT'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(auth.uid()::text || ':' || p_request_id::text,0));
 select * into v_existing from public.warehouse_movements where created_by=auth.uid() and request_id=p_request_id;
 if found then
  if v_existing.movement_kind<>'normal' or v_existing.code is distinct from p_code or v_existing.store is distinct from p_store or v_existing.movement_type is distinct from p_type or v_existing.quantity is distinct from p_quantity or v_existing.movement_date is distinct from p_movement_date or v_existing.department is distinct from nullif(trim(p_department),'') or v_existing.shift is distinct from (case when p_type='in' and p_store='plastic' then nullif(trim(p_shift),'') else null end) then raise exception 'REQUEST_PAYLOAD_MISMATCH'; end if;
  return v_existing.id;
 end if;
 v_id := public.record_warehouse_movement(p_code,p_store,p_type,p_quantity,p_movement_date,p_department,p_shift);
 update public.warehouse_movements set request_id=p_request_id where id=v_id;
 return v_id;
end; $$;
create or replace function public.warehouse_v43_correct(
  p_code text,p_store text,p_reason text,p_request uuid,p_original uuid default null,
  p_expected numeric default null,p_count numeric default null,p_reference text default null
) returns uuid language plpgsql security definer set search_path='' as $$
declare
  actor_id uuid := auth.uid();
  reason_value text := nullif(trim(p_reason),'');
  available numeric;
  delta numeric;
  original public.warehouse_movements%rowtype;
  existing public.warehouse_movements%rowtype;
  result uuid;
begin
  perform 1 from public.inventory_members where user_id=actor_id and active and role='admin'
    and (warehouse_scope='all' or warehouse_scope=p_store) for share;
  if not found or p_store is null or p_store not in ('main','plastic') then raise exception 'NOT_AUTHORIZED'; end if;
  if p_original is null then raise exception 'USE_COUNT_CONFIRMATION'; end if;
  if p_expected is not null or p_count is not null or p_reference is not null then raise exception 'INVALID_REVERSAL'; end if;
  if p_request is null or reason_value is null or length(reason_value)>500 then raise exception 'INVALID_REASON_OR_REQUEST'; end if;

  perform pg_advisory_xact_lock(hashtextextended(actor_id::text||':'||p_request::text,0));
  perform 1 from public.warehouse_items where code=p_code and store=p_store for update;
  if not found then raise exception 'ITEM_NOT_FOUND'; end if;

  select * into existing from public.warehouse_movements where created_by=actor_id and request_id=p_request;
  if found then
    if existing.movement_kind<>'reversal' or existing.code is distinct from p_code
      or existing.store is distinct from p_store or existing.reversed_movement_id is distinct from p_original
      or existing.correction_reason is distinct from reason_value then
      raise exception 'REQUEST_PAYLOAD_MISMATCH';
    end if;
    return existing.id;
  end if;

  select * into original from public.warehouse_movements
  where id=p_original and code=p_code and store=p_store and movement_kind='normal';
  if not found then raise exception 'INVALID_ORIGINAL'; end if;
  if exists(select 1 from public.warehouse_movements where reversed_movement_id=p_original) then
    raise exception 'ALREADY_REVERSED';
  end if;

  select coalesce((select quantity from public.warehouse_stock_balances
                  where code=p_code and store=p_store),0) into available;
  delta := case when original.movement_type='out' then original.quantity else -original.quantity end;
  if available+delta<0 then raise exception 'INSUFFICIENT_STOCK:%', available; end if;

  insert into public.warehouse_movements
    (code,store,movement_type,quantity,movement_date,created_at,created_by,request_id,
     movement_kind,reversed_movement_id,correction_reason)
  values
    (p_code,p_store,case when delta<0 then 'out' else 'in' end,abs(delta),
     (statement_timestamp() at time zone 'Africa/Cairo')::date,clock_timestamp(),actor_id,p_request,
     'reversal',p_original,reason_value)
  returning id into result;
  return result;
end $$;
revoke all on function public.warehouse_v43_correct(text,text,text,uuid,uuid,numeric,numeric,text) from public,anon,authenticated;
grant execute on function public.warehouse_v43_correct(text,text,text,uuid,uuid,numeric,numeric,text) to authenticated;

create or replace function public.warehouse_v43_card(p_code text,p_store text,p_from date default null,p_to date default null,p_offset integer default 0) returns jsonb language sql stable security invoker set search_path='' as $$
with ledger as (select m.*,r.id as reversal_id,case when m.movement_type='out' then -m.quantity else m.quantity end as delta,sum(case when m.movement_type='out' then -m.quantity else m.quantity end) over(order by m.movement_date,m.created_at,m.id rows unbounded preceding) as balance_after from public.warehouse_movements m left join public.warehouse_movements r on r.reversed_movement_id=m.id where m.code=p_code and m.store=p_store), page as (select *,balance_after-delta as balance_before from ledger where (p_from is null or movement_date>=p_from) and (p_to is null or movement_date<=p_to) order by movement_date desc,created_at desc,id desc offset greatest(coalesce(p_offset,0),0) limit 101) select coalesce(jsonb_agg(to_jsonb(page) order by movement_date desc,created_at desc,id desc),'[]'::jsonb) from page;
$$;
revoke all on function public.warehouse_v43_card(text,text,date,date,integer) from public,anon,authenticated;
grant execute on function public.warehouse_v43_card(text,text,date,date,integer) to authenticated;
create or replace function public.warehouse_v4_reports(p_from date default null,p_to date default null,p_offset integer default 0,p_limit integer default 100) returns jsonb
language sql stable security invoker set search_path='' as $$
 with totals as materialized (
 select coalesce(m.department,'بدون قسم') as department,m.store,m.code,count(*) as lines,sum(m.quantity) as qty
 from public.warehouse_movements m where m.movement_type='out' and m.movement_kind='normal' and not exists(select 1 from public.warehouse_movements r where r.reversed_movement_id=m.id and (p_to is null or r.movement_date<=p_to)) and (p_from is null or m.movement_date>=p_from) and (p_to is null or m.movement_date<=p_to)
 group by coalesce(m.department,'بدون قسم'),m.store,m.code
 ), detail as (
 select t.* from totals t order by t.department,t.store,t.code offset greatest(coalesce(p_offset,0),0) limit least(greatest(coalesce(p_limit,100),1),101)
 ), groups as (
 select department,count(distinct code) as items,sum(lines) as lines from totals group by department
 )
 select jsonb_build_object('groups',(select coalesce(jsonb_agg(to_jsonb(g) order by g.department),'[]'::jsonb) from groups g),'details',(select coalesce(jsonb_agg(to_jsonb(d) order by d.department,d.store,d.code),'[]'::jsonb) from detail d),'total',(select count(*) from totals),
 'activity',(select jsonb_build_object(
   'total',count(*),
   'received',count(*) filter (where m.movement_kind='normal' and m.movement_type='in'),
   'issued',count(*) filter (where m.movement_kind='normal' and m.movement_type='out'),
   'adjustments',count(*) filter (where m.movement_kind='adjustment'),
   'reversed',count(*) filter (where m.movement_kind='reversal'),
   'count_differences',count(*) filter (where m.movement_kind='adjustment' and m.count_reference is not null))
   from public.warehouse_movements m
   where (p_from is null or m.movement_date>=p_from) and (p_to is null or m.movement_date<=p_to)));
$$;
create or replace function public.warehouse_v41_stock_export(p_store text default 'all',p_as_of date default null)
returns jsonb language sql stable security invoker set search_path='' as $$
with totals as (
 select code,store,
 coalesce(sum(quantity) filter(where movement_type='opening' and movement_kind='normal'),0) as opening,
 coalesce(sum(quantity) filter(where movement_type='in' and movement_kind='normal'),0) as receiving,
 coalesce(sum(quantity) filter(where movement_type='out' and movement_kind='normal'),0) as issuing,
 coalesce(sum(case when movement_type='out' then -quantity else quantity end) filter(where movement_kind='reversal'),0) as reversals,
 coalesce(sum(case when movement_type='out' then -quantity else quantity end) filter(where movement_kind='adjustment'),0) as adjustments
 from public.warehouse_movements
 where (p_store='all' or store=p_store) and (p_as_of is null or movement_date<=p_as_of)
 group by code,store
), rows as (
 select i.code,i.name_ar,i.name_en,i.name_zh,i.store,i.unit,i.source,
 coalesce(t.opening,0) as opening,coalesce(t.receiving,0) as receiving,coalesce(t.issuing,0) as issuing,
 (coalesce(t.reversals,0)+coalesce(t.adjustments,0)) as corrections, coalesce(t.reversals,0) as reversals, coalesce(t.adjustments,0) as adjustments, coalesce(t.opening,0)+coalesce(t.receiving,0)-coalesce(t.issuing,0)+(coalesce(t.reversals,0)+coalesce(t.adjustments,0)) as balance
 from public.warehouse_items i left join totals t on i.code=t.code and i.store=t.store
 where (p_store='all' or i.store=p_store)
 and (p_as_of is null or (i.created_at at time zone 'Africa/Cairo')::date<=p_as_of or t.code is not null)
)
select jsonb_build_object('access',public.my_warehouse_access(),'exported_at',statement_timestamp(),'as_of',p_as_of,'rows',coalesce((select jsonb_agg(to_jsonb(r) order by r.store,r.code) from rows r),'[]'::jsonb));
$$;
revoke all on function public.warehouse_v41_stock_export(text,date) from public,anon,authenticated;
grant execute on function public.warehouse_v41_stock_export(text,date) to authenticated;

create table public.warehouse_v43_events (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default clock_timestamp(),
  created_by uuid,
  kind text not null check (kind in ('item_added','access_changed','count_matched')),
  code text,
  store text,
  reference text,
  details jsonb not null
);
alter table public.warehouse_v43_events enable row level security;
revoke all on public.warehouse_v43_events from public, anon, authenticated;
grant select on public.warehouse_v43_events to authenticated;
create policy warehouse_v43_event_read on public.warehouse_v43_events for select to authenticated
using (case when kind='access_changed' then (select public.warehouse_can_manage())
            else public.warehouse_access(store,true) end);

create function warehouse_private.audit_v43_event() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if tg_table_name='warehouse_items' then
    insert into public.warehouse_v43_events(created_by,kind,code,store,details)
    values (auth.uid(),'item_added',new.code,new.store,to_jsonb(new));
  elsif tg_op='DELETE' then
    insert into public.warehouse_v43_events(created_by,kind,details)
    values (auth.uid(),'access_changed',jsonb_build_object('before',to_jsonb(old)));
    return old;
  elsif tg_op='INSERT' or new is distinct from old then
    insert into public.warehouse_v43_events(created_by,kind,details)
    values (auth.uid(),'access_changed',jsonb_build_object('before',to_jsonb(old),'after',to_jsonb(new)));
  end if;
  return new;
end $$;
revoke all on function warehouse_private.audit_v43_event() from public,anon,authenticated;
create trigger warehouse_v43_item_event after insert on public.warehouse_items
for each row execute function warehouse_private.audit_v43_event();
create trigger warehouse_v43_access_event after insert or update or delete on public.inventory_members
for each row execute function warehouse_private.audit_v43_event();

create table warehouse_private.count_batches (
  actor uuid not null,
  batch_id uuid not null,
  payload jsonb not null,
  result jsonb not null,
  primary key(actor,batch_id)
);
create table warehouse_private.count_references (
  code text not null,
  store text not null,
  reference text not null,
  primary key(code,store,reference)
);
insert into warehouse_private.count_references
select distinct code,store,trim(count_reference)
from public.warehouse_movements where count_reference is not null;

create function warehouse_private.preview_counts(p_rows jsonb) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare
  result jsonb;
begin
  if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'INVALID_ROWS'; end if;
  if jsonb_array_length(p_rows) not between 1 and 500 then raise exception 'INVALID_ROW_COUNT'; end if;
  with input as (
    select ordinality as position, trim(value->>'code') as code, value->>'store' as store,
           trim(value->>'reference') as reference, trim(value->>'reason') as reason,
           case when value->>'physical_count' ~ '^[0-9]{1,14}([.][0-9]{1,6})?$'
                then (value->>'physical_count')::numeric end as physical_count,
           case when value->>'row' ~ '^[1-9][0-9]{0,6}$'
                then (value->>'row')::integer else ordinality+1 end as row
    from jsonb_array_elements(p_rows) with ordinality
  ), checked as (
    select x.*, coalesce(b.quantity,0) as expected_balance,
           coalesce(b.balance_version,0)::text as balance_version,
           x.physical_count-coalesce(b.quantity,0) as difference,
           case
             when x.store is null or x.store not in ('main','plastic') then 'INVALID_STORE'
             when not public.warehouse_access(x.store,true) then 'NOT_AUTHORIZED'
             when x.physical_count is null or coalesce(length(x.reference),0) not between 1 and 200
               or coalesce(length(x.reason),0) not between 1 and 500 then 'INVALID_COUNT'
             when i.code is null then 'ITEM_NOT_FOUND'
             when count(*) over(partition by x.code,x.store)>1 then 'DUPLICATE_ITEM'
             when cr.code is not null then 'DUPLICATE_REFERENCE'
           end as error
    from input x
    left join public.warehouse_items i on (i.code,i.store)=(x.code,x.store)
       and public.warehouse_access(x.store,true)
    left join public.warehouse_stock_balances b on (b.code,b.store)=(i.code,i.store)
    left join warehouse_private.count_references cr
       on (cr.code,cr.store,cr.reference)=(i.code,i.store,x.reference)
  )
  select jsonb_build_object(
    'rows',jsonb_agg(to_jsonb(checked)-'position' order by position),
    'errors',coalesce(jsonb_agg(jsonb_build_object('row',row,'code',code,'error',error)
      order by position) filter(where error is not null),'[]'::jsonb))
  into result from checked;
  return result;
end $$;
revoke all on function warehouse_private.preview_counts(jsonb) from public,anon,authenticated;

create function public.warehouse_v43_preview_counts(p_rows jsonb) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if coalesce(public.my_warehouse_access()->>'role','') <> 'admin' then raise exception 'NOT_AUTHORIZED'; end if;
  return warehouse_private.preview_counts(p_rows);
end $$;

create function public.warehouse_v43_confirm_counts(p_batch uuid,p_rows jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  actor_id uuid := auth.uid();
  first_result warehouse_private.count_batches%rowtype;
  checked jsonb;
  r record;
  changes integer := 0;
  matches integer := 0;
  result jsonb;
  work_date date := (statement_timestamp() at time zone 'Africa/Cairo')::date;
begin
  perform 1 from public.inventory_members where user_id=actor_id and active and role='admin' for share;
  if not found then raise exception 'NOT_AUTHORIZED'; end if;
  if p_batch is null or jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'INVALID_BATCH'; end if;
  if jsonb_array_length(p_rows) not between 1 and 500 then raise exception 'INVALID_ROW_COUNT'; end if;

  perform pg_advisory_xact_lock(hashtextextended('count:'||actor_id::text||':'||p_batch::text,0));
  if exists (
    select 1 from jsonb_array_elements(p_rows) x
    where x->>'store' is null or x->>'store' not in ('main','plastic')
      or not public.warehouse_access(x->>'store',true)
  ) then raise exception 'NOT_AUTHORIZED'; end if;

  select * into first_result from warehouse_private.count_batches
  where actor=actor_id and batch_id=p_batch;
  if found then
    if first_result.payload is distinct from p_rows then raise exception 'REQUEST_PAYLOAD_MISMATCH'; end if;
    return first_result.result;
  end if;

  perform i.code from public.warehouse_items i
  where exists (select 1 from jsonb_array_elements(p_rows) x
                where (i.code,i.store)=(trim(x->>'code'),x->>'store'))
  order by i.code,i.store for update;

  checked := warehouse_private.preview_counts(p_rows);
  if jsonb_array_length(checked->'errors')>0 then
    return checked||jsonb_build_object('accepted',0);
  end if;
  if exists (
    select 1 from jsonb_array_elements(checked->'rows') with ordinality v(row,n)
    where v.row->>'balance_version' is distinct from (p_rows->((v.n-1)::integer))->>'balance_version'
  ) then raise exception 'STALE_BALANCE'; end if;

  for r in
    select * from jsonb_to_recordset(checked->'rows') as
      x(code text,store text,reference text,reason text,expected_balance numeric,physical_count numeric,difference numeric)
    order by code,store
  loop
    insert into warehouse_private.count_references values(r.code,r.store,r.reference);
    if r.difference=0 then
      insert into public.warehouse_v43_events(created_by,kind,code,store,reference,details)
      values(actor_id,'count_matched',r.code,r.store,r.reference,
             jsonb_build_object('reason',r.reason,'physical_count',r.physical_count,'batch_id',p_batch));
      matches := matches+1;
    else
      insert into public.warehouse_movements
        (code,store,movement_type,quantity,movement_date,created_at,created_by,
         movement_kind,correction_reason,count_reference,expected_balance,physical_count)
      values
        (r.code,r.store,case when r.difference<0 then 'out' else 'in' end,abs(r.difference),
         work_date,clock_timestamp(),actor_id,'adjustment',r.reason,r.reference,r.expected_balance,r.physical_count);
      changes := changes+1;
    end if;
  end loop;
  result := checked||jsonb_build_object('accepted',changes+matches,'adjustments',changes,'matches',matches);
  insert into warehouse_private.count_batches values(actor_id,p_batch,p_rows,result);
  return result;
end $$;

revoke all on function public.warehouse_v43_preview_counts(jsonb),
  public.warehouse_v43_confirm_counts(uuid,jsonb) from public,anon,authenticated;
grant execute on function public.warehouse_v43_preview_counts(jsonb),
  public.warehouse_v43_confirm_counts(uuid,jsonb) to authenticated;

drop function if exists public.warehouse_v43_audit(integer);
create function public.warehouse_v43_audit(
  p_from date default null,p_to date default null,p_store text default null,
  p_kind text default null,p_actor text default null,p_reference text default null,
  p_query text default null,p_before_at timestamptz default null,p_before_id uuid default null
) returns jsonb language sql stable security invoker set search_path='' as $$
  with movement_page as (
    select m.id,m.created_at,m.created_by,m.store,m.code,k.kind,k.reference
    from public.warehouse_movements m
    cross join lateral (select
      case when m.movement_kind='normal' then m.movement_type else m.movement_kind end as kind,
      coalesce(m.count_reference,m.po_number,m.request_id::text) as reference) k
    where ((m.store='main' and (select public.warehouse_access('main',true)))
        or (m.store='plastic' and (select public.warehouse_access('plastic',true))))
      and (p_from is null or m.created_at >= p_from::timestamp at time zone 'Africa/Cairo')
      and (p_to is null or m.created_at < (p_to+1)::timestamp at time zone 'Africa/Cairo')
      and (p_store is null or m.store=p_store)
      and (p_kind is null or k.kind=p_kind)
      and (p_actor is null or strpos(coalesce(m.created_by::text,''),lower(p_actor))>0)
      and (p_reference is null or strpos(lower(coalesce(k.reference,'')),lower(p_reference))>0)
      and (p_query is null or strpos(lower(concat_ws(' ',m.code,k.kind,k.reference,to_jsonb(m)::text)),lower(p_query))>0)
      and (p_before_at is null or (m.created_at,m.id)<(p_before_at,p_before_id))
    order by m.created_at desc,m.id desc limit 101
  ), event_page as (
    select e.*
    from public.warehouse_v43_events e
    where (p_from is null or e.created_at >= p_from::timestamp at time zone 'Africa/Cairo')
      and (p_to is null or e.created_at < (p_to+1)::timestamp at time zone 'Africa/Cairo')
      and (p_store is null or e.store=p_store)
      and (p_kind is null or e.kind=p_kind)
      and (p_actor is null or strpos(coalesce(e.created_by::text,''),lower(p_actor))>0)
      and (p_reference is null or strpos(lower(coalesce(e.reference,'')),lower(p_reference))>0)
      and (p_query is null or strpos(lower(concat_ws(' ',e.code,e.kind,e.reference,e.details::text)),lower(p_query))>0)
      and (p_before_at is null or (e.created_at,e.id)<(p_before_at,p_before_id))
    order by e.created_at desc,e.id desc limit 101
  ), page as (
    select p.*,to_jsonb(m) as details from movement_page p join public.warehouse_movements m using(id)
    union all
    select e.id,e.created_at,e.created_by,e.store,e.code,e.kind,e.reference,e.details from event_page e
    order by created_at desc,id desc limit 101
  )
  select coalesce(jsonb_agg(to_jsonb(page) order by created_at desc,id desc),'[]'::jsonb) from page;
$$;
revoke all on function public.warehouse_v43_audit(date,date,text,text,text,text,text,timestamptz,uuid)
  from public,anon,authenticated;
grant execute on function public.warehouse_v43_audit(date,date,text,text,text,text,text,timestamptz,uuid)
  to authenticated;

create or replace function public.warehouse_v4_movements(p_store text default 'all',p_type text default 'all',p_query text default '',p_before_created timestamptz default null,p_before_id uuid default null,p_limit integer default 100) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare exact_code text; result jsonb; needle text:=lower(left(trim(coalesce(p_query,'')),200));
begin
 if needle<>'' then
 select i.code into exact_code from public.warehouse_items i where lower(i.code)=needle and (p_store='all' or i.store=p_store) limit 1;
 end if;
 if exact_code is not null then
 select coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('reversal_id',(select v.id from public.warehouse_movements v where v.reversed_movement_id=r.id)) order by r.created_at desc,r.id desc),'[]'::jsonb) into result
 from (select m.* from public.warehouse_movements m where m.code=exact_code and (p_store='all' or m.store=p_store) and (p_type='all' or case when m.movement_kind='normal' then m.movement_type else m.movement_kind end=p_type) and (p_before_created is null or (m.created_at,m.id)<(p_before_created,p_before_id)) order by m.created_at desc,m.id desc limit least(greatest(coalesce(p_limit,100),1),1000))r;
 else
 select coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('reversal_id',(select v.id from public.warehouse_movements v where v.reversed_movement_id=r.id)) order by r.created_at desc,r.id desc),'[]'::jsonb) into result
 from (select m.* from public.warehouse_movements m join public.warehouse_items i on i.code=m.code and i.store=m.store where (p_store='all' or m.store=p_store) and (p_type='all' or case when m.movement_kind='normal' then m.movement_type else m.movement_kind end=p_type) and (p_before_created is null or (m.created_at,m.id)<(p_before_created,p_before_id)) and (needle='' or strpos(lower(concat_ws(' ',m.code,i.name_ar,i.name_en,i.name_zh,m.department,m.supplier_name,m.po_number,m.store,case m.store when 'main' then 'المخزن الرئيسي' else 'مخزن البلاستيك' end)),needle)>0) order by m.created_at desc,m.id desc limit least(greatest(coalesce(p_limit,100),1),1000))r;
 end if;
 return result;
end $$;

create function public.warehouse_v43_card_opening(p_code text,p_store text) returns numeric
language sql stable security invoker set search_path='' as $$
  select coalesce(sum(quantity),0) from public.warehouse_movements
  where code=p_code and store=p_store and movement_kind='normal' and movement_type='opening'
$$;
revoke all on function public.warehouse_v43_card_opening(text,text) from public,anon,authenticated;
grant execute on function public.warehouse_v43_card_opening(text,text) to authenticated;

create index if not exists warehouse_v43_card_order
  on public.warehouse_movements(code,store,movement_date,created_at,id);
create index warehouse_v43_event_order on public.warehouse_v43_events(created_at desc,id desc);
commit;
