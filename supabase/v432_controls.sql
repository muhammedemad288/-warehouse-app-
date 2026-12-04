begin;

alter table public.warehouse_movements
  add column transaction_reference text,
  add column external_reference text,
  add column physical_count_reference text,
  add column notes text,
  add column employee_role text;
alter table public.warehouse_v43_events add column employee_role text;
alter table public.warehouse_items add column active boolean not null default true;

create table warehouse_private.reference_counters (
  prefix text not null, work_date date not null, last_number bigint not null,
  primary key(prefix,work_date)
);
create function warehouse_private.reference_text(p_prefix text,p_date date,p_number bigint)
returns text language sql immutable set search_path='' as $$
  select p_prefix||'-'||to_char(p_date,'YYYYMMDD')||'-'||lpad(p_number::text,greatest(4,length(p_number::text)),'0');
$$;
create function warehouse_private.next_reference(p_prefix text,p_date date)
returns text language plpgsql set search_path='' as $$
declare n bigint;
begin
  insert into warehouse_private.reference_counters values(p_prefix,p_date,1)
  on conflict(prefix,work_date) do update set last_number=warehouse_private.reference_counters.last_number+1
  returning last_number into n;
  return warehouse_private.reference_text(p_prefix,p_date,n);
end $$;

-- Backfill under the migration's table lock before enabling allocation.
-- Preserve historical business dates, IDs, amounts and original references.
with source as (
  select id,movement_date,case movement_kind
    when 'reversal' then 'REV' when 'adjustment' then 'ADJ'
    else case movement_type when 'opening' then 'OPN' when 'in' then 'REC' else 'ISS' end end prefix,
    created_at
  from public.warehouse_movements
), numbered as (
  select *,row_number() over(partition by prefix,movement_date order by created_at,id) n from source
), assigned as (
  update public.warehouse_movements m
  set transaction_reference=warehouse_private.reference_text(s.prefix,s.movement_date,s.n),
      external_reference=coalesce(m.count_reference,m.po_number)
  from numbered s where m.id=s.id returning s.prefix,s.movement_date,s.n
)
insert into warehouse_private.reference_counters
select prefix,movement_date,max(n) from assigned group by prefix,movement_date;

alter table public.warehouse_movements alter column transaction_reference set not null;
create unique index warehouse_v432_reference on public.warehouse_movements(transaction_reference);
create unique index warehouse_v432_count_reference on public.warehouse_movements(physical_count_reference)
where physical_count_reference is not null;
create index warehouse_v432_external on public.warehouse_movements(lower(external_reference) text_pattern_ops);
create index warehouse_v432_opening_lookup on public.warehouse_movements(code,store)
where movement_kind='normal' and movement_type='opening';

create table public.warehouse_v432_periods (
  id uuid primary key default gen_random_uuid(),
  store text not null check(store in ('main','plastic')),
  from_date date not null,
  to_date date not null check(to_date>=from_date),
  closed_at timestamptz not null default clock_timestamp(),
  closed_by uuid not null,
  employee_names jsonb,
  reopened_at timestamptz,
  reopened_by uuid,
  reopen_reason text
);
alter table public.warehouse_v432_periods enable row level security;
revoke all on public.warehouse_v432_periods from public,anon,authenticated;
grant select on public.warehouse_v432_periods to authenticated;
create policy warehouse_v432_period_scope on public.warehouse_v432_periods for select to authenticated
using(public.warehouse_can_manage() and public.warehouse_access(store,true));
create index warehouse_v432_closed_range on public.warehouse_v432_periods(store,from_date,to_date)
where reopened_at is null;

create function warehouse_private.require_open_date(p_store text,p_date date) returns void
language plpgsql security definer set search_path='' as $$
begin
  if p_date is null or p_date>(statement_timestamp() at time zone 'Africa/Cairo')::date then
    raise exception 'FUTURE_MOVEMENT_DATE';
  end if;
  -- Shared among posting transactions, exclusive during a period transition.
  perform pg_advisory_xact_lock_shared(432,1);
  if exists(select 1 from public.warehouse_v432_periods p
    where p.store=p_store and p.reopened_at is null and p_date between p.from_date and p.to_date) then
    raise exception 'PERIOD_CLOSED';
  end if;
end $$;

create function warehouse_private.control_movement() returns trigger
language plpgsql security definer set search_path='' as $$
declare prefix text;
begin
  perform warehouse_private.require_open_date(new.store,new.movement_date);
  if new.movement_kind='normal' then
    if exists(select 1 from public.warehouse_items where code=new.code and store=new.store and not active) then
      raise exception 'MATERIAL_INACTIVE';
    end if;
    if new.movement_type='opening' and exists(select 1 from public.warehouse_movements m
      where m.code=new.code and m.store=new.store and m.movement_kind='normal' and m.movement_type='opening'
        and not exists(select 1 from public.warehouse_movements rev where rev.reversed_movement_id=m.id)) then
      raise exception 'OPENING_ALREADY_POSTED';
    end if;
  end if;
  select m.role into new.employee_role from public.inventory_members m where m.user_id=auth.uid();
  prefix := case new.movement_kind when 'adjustment' then 'ADJ' when 'reversal' then 'REV'
    else case new.movement_type when 'opening' then 'OPN' when 'in' then 'REC' else 'ISS' end end;
  new.transaction_reference := warehouse_private.next_reference(prefix,new.movement_date);
  new.external_reference := coalesce(new.external_reference,new.count_reference,new.po_number);
  return new;
end $$;
create trigger warehouse_v432_control_movement before insert on public.warehouse_movements
for each row execute function warehouse_private.control_movement();

alter table public.warehouse_v43_events drop constraint warehouse_v43_events_kind_check,
 add constraint warehouse_v43_events_kind_check check(kind in
 ('item_added','access_changed','count_matched','item_changed','item_activation','employee_name_changed','period_closed','period_reopened'));

create function warehouse_private.v432_event_role() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 select role into new.employee_role from public.inventory_members where user_id=new.created_by;
 return new;
end $$;
create trigger warehouse_v432_event_role before insert on public.warehouse_v43_events
for each row execute function warehouse_private.v432_event_role();
alter policy warehouse_v43_event_read on public.warehouse_v43_events using(
 case when kind in ('access_changed','employee_name_changed') then (select public.warehouse_can_manage())
 else public.warehouse_access(store,true) end
);

create or replace function warehouse_private.audit_v43_event() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if tg_table_name='warehouse_items' then
    if tg_op='INSERT' then
      insert into public.warehouse_v43_events(created_by,kind,code,store,details)
      values(auth.uid(),'item_added',new.code,new.store,to_jsonb(new));
    elsif new is distinct from old then
      insert into public.warehouse_v43_events(created_by,kind,code,store,details)
      values(auth.uid(),case when new.active<>old.active then 'item_activation' else 'item_changed' end,
        new.code,new.store,jsonb_build_object('before',to_jsonb(old),'after',to_jsonb(new)));
    end if;
  elsif tg_op='DELETE' then
    insert into public.warehouse_v43_events(created_by,kind,details)
    values(auth.uid(),'access_changed',jsonb_build_object('before',to_jsonb(old)));
    return old;
  elsif tg_op='INSERT' then
    insert into public.warehouse_v43_events(created_by,kind,details)
    values(auth.uid(),'access_changed',jsonb_build_object('after',to_jsonb(new)));
  elsif new is distinct from old then
    insert into public.warehouse_v43_events(created_by,kind,details)
    values(auth.uid(),case when new.employee_names is distinct from old.employee_names
      and (new.role,new.warehouse_scope,new.active) is not distinct from (old.role,old.warehouse_scope,old.active)
      then 'employee_name_changed' else 'access_changed' end,
      jsonb_build_object('before',to_jsonb(old),'after',to_jsonb(new)));
  end if;
  return new;
end $$;
create trigger warehouse_v432_item_update after update on public.warehouse_items
for each row execute function warehouse_private.audit_v43_event();

create function public.warehouse_v432_update_item(p_code text,p_store text,p_ar text,p_en text,p_zh text,p_active boolean)
returns void language plpgsql security definer set search_path='' as $$
begin
 if not public.warehouse_access(p_store,true) then raise exception 'NOT_AUTHORIZED'; end if;
 if nullif(trim(p_ar),'') is null or p_active is null
    or greatest(length(p_ar),length(p_en),length(p_zh))>160 then raise exception 'INVALID_ITEM'; end if;
 update public.warehouse_items set name_ar=trim(p_ar),name_en=nullif(trim(p_en),''),name_zh=nullif(trim(p_zh),''),
   active=p_active where code=p_code and store=p_store;
 if not found then raise exception 'ITEM_NOT_FOUND'; end if;
end $$;

create function public.warehouse_v432_period_review(p_store text,p_from date,p_to date)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;
begin
 if not public.warehouse_can_manage() or not public.warehouse_access(p_store,true) then raise exception 'NOT_AUTHORIZED'; end if;
 if p_store not in ('main','plastic') or p_from is null or p_to is null or p_to<p_from
    or p_to>(statement_timestamp() at time zone 'Africa/Cairo')::date then raise exception 'INVALID_PERIOD'; end if;
 select jsonb_build_object('count',count(*),'signature',md5(p_store||':'||p_from::text||':'||p_to::text||':'||coalesce(string_agg(id::text,'' order by id),'')),
   'from',p_from,'to',p_to,'store',p_store)
 into result from public.warehouse_movements where store=p_store and movement_date between p_from and p_to;
 return result;
end $$;
create function public.warehouse_v432_close_period(p_store text,p_from date,p_to date,p_signature text)
returns uuid language plpgsql security definer set search_path='' as $$
declare review jsonb; closed public.warehouse_v432_periods%rowtype;
begin
 if not public.warehouse_can_manage() or not public.warehouse_access(p_store,true) then raise exception 'NOT_AUTHORIZED'; end if;
 perform pg_advisory_xact_lock(432,1);
 review:=public.warehouse_v432_period_review(p_store,p_from,p_to);
 if p_signature is distinct from review->>'signature' then raise exception 'STALE_PERIOD_REVIEW'; end if;
 if exists(select 1 from public.warehouse_v432_periods p where p.store=p_store and p.reopened_at is null
   and daterange(p.from_date,p.to_date,'[]')&&daterange(p_from,p_to,'[]')) then raise exception 'PERIOD_OVERLAP'; end if;
 insert into public.warehouse_v432_periods(store,from_date,to_date,closed_by,employee_names)
 values(p_store,p_from,p_to,auth.uid(),(select employee_names from public.inventory_members where user_id=auth.uid()))
 returning * into closed;
 insert into public.warehouse_v43_events(created_by,kind,store,reference,details)
 values(auth.uid(),'period_closed',p_store,closed.id::text,jsonb_build_object('period',to_jsonb(closed),'review',review));
 return closed.id;
end $$;
create function public.warehouse_v432_reopen_period(p_id uuid,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare reopened public.warehouse_v432_periods%rowtype;
begin
 if not public.warehouse_can_manage() then raise exception 'NOT_AUTHORIZED'; end if;
 if coalesce(length(trim(p_reason)),0) not between 1 and 500 then raise exception 'REOPEN_REASON_REQUIRED'; end if;
 perform pg_advisory_xact_lock(432,1);
 update public.warehouse_v432_periods set reopened_at=clock_timestamp(),reopened_by=auth.uid(),reopen_reason=trim(p_reason)
 where id=p_id and reopened_at is null returning * into reopened;
 if not found then raise exception 'PERIOD_NOT_CLOSED'; end if;
 insert into public.warehouse_v43_events(created_by,kind,store,reference,details)
 values(auth.uid(),'period_reopened',reopened.store,p_id::text,to_jsonb(reopened));
end $$;

revoke all on function public.warehouse_v432_update_item(text,text,text,text,text,boolean),
 public.warehouse_v432_period_review(text,date,date),public.warehouse_v432_close_period(text,date,date,text),
 public.warehouse_v432_reopen_period(uuid,text) from public,anon,authenticated;
grant execute on function public.warehouse_v432_update_item(text,text,text,text,text,boolean),
 public.warehouse_v432_period_review(text,date,date),public.warehouse_v432_close_period(text,date,date,text),
 public.warehouse_v432_reopen_period(uuid,text) to authenticated;
create or replace function warehouse_private.preview_counts(p_rows jsonb) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare
  result jsonb;
begin
  if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'INVALID_ROWS'; end if;
  if jsonb_array_length(p_rows) not between 1 and 500 then raise exception 'INVALID_ROW_COUNT'; end if;
  with input as (
    select ordinality as position, trim(value->>'code') as code, value->>'store' as store,
           nullif(trim(coalesce(value->>'external_reference',value->>'reference')),'') as reference,
           trim(value->>'reason') as reason, nullif(trim(value->>'notes'),'') as notes,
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
             when x.physical_count is null or coalesce(length(x.reference),0)>200 or coalesce(length(x.notes),0)>500
               or (x.reason='other' and x.notes is null)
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

create or replace function public.warehouse_v43_preview_counts(p_rows jsonb) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if coalesce(public.my_warehouse_access()->>'role','') <> 'admin' then raise exception 'NOT_AUTHORIZED'; end if;
  return warehouse_private.preview_counts(p_rows)||jsonb_build_object('employee_names',
   (select employee_names from public.inventory_members where user_id=auth.uid()));
end $$;

create or replace function public.warehouse_v43_confirm_counts(p_batch uuid,p_rows jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  actor_id uuid := auth.uid();
  first_result warehouse_private.count_batches%rowtype;
  checked jsonb;
  r record;
  changes integer := 0;
  matches integer := 0;
  result jsonb;
  count_ref text;
  adjustment_ref text;
  refs jsonb := '[]'::jsonb;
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
      x(code text,store text,reference text,reason text,notes text,expected_balance numeric,physical_count numeric,difference numeric)
    order by code,store
  loop
    perform warehouse_private.require_open_date(r.store,work_date);
    count_ref:=warehouse_private.next_reference('CNT',work_date);
    adjustment_ref:=null;
    if r.reference is not null then
      insert into warehouse_private.count_references values(r.code,r.store,r.reference);
    end if;
    if r.difference=0 then
      insert into public.warehouse_v43_events(created_by,kind,code,store,reference,details)
      values(actor_id,'count_matched',r.code,r.store,r.reference,
             jsonb_build_object('reason',r.reason,'notes',r.notes,'physical_count',r.physical_count,'batch_id',p_batch,'count_reference',count_ref));
      matches := matches+1;
    else
      insert into public.warehouse_movements
        (code,store,movement_type,quantity,movement_date,created_at,created_by,
         movement_kind,correction_reason,count_reference,expected_balance,physical_count,physical_count_reference,notes)
      values
        (r.code,r.store,case when r.difference<0 then 'out' else 'in' end,abs(r.difference),
         work_date,clock_timestamp(),actor_id,'adjustment',r.reason,r.reference,r.expected_balance,r.physical_count,count_ref,r.notes) returning transaction_reference into adjustment_ref;
      changes := changes+1;
    end if;
    refs:=refs||jsonb_build_array(jsonb_build_object('code',r.code,'count_reference',count_ref,'transaction_reference',adjustment_ref));
  end loop;
  result := checked||jsonb_build_object('accepted',changes+matches,'adjustments',changes,'matches',matches,'references',refs);
  insert into warehouse_private.count_batches values(actor_id,p_batch,p_rows,result);
  return result;
end $$;

revoke all on function public.warehouse_v43_preview_counts(jsonb),
  public.warehouse_v43_confirm_counts(uuid,jsonb) from public,anon,authenticated;
grant execute on function public.warehouse_v43_preview_counts(jsonb),
  public.warehouse_v43_confirm_counts(uuid,jsonb) to authenticated;


create function public.warehouse_v432_record(
  p_code text,p_store text,p_type text,p_quantity numeric,p_movement_date date,p_department text,
  p_shift text,p_request_id uuid,p_supplier_name text,p_po_number text,p_external text
) returns uuid language plpgsql security definer set search_path='' as $$
declare existing public.warehouse_movements%rowtype; result uuid;
begin
 if not public.warehouse_access(p_store,p_type<>'out') or p_request_id is null then raise exception 'NOT_AUTHORIZED'; end if;
 if coalesce(length(trim(p_external)),0)>200 then raise exception 'INVALID_EXTERNAL_REFERENCE'; end if;
 perform pg_advisory_xact_lock(hashtextextended(auth.uid()::text||':'||p_request_id::text,0));
 select * into existing from public.warehouse_movements where created_by=auth.uid() and request_id=p_request_id;
 if found and existing.external_reference is distinct from coalesce(nullif(trim(p_external),''),nullif(trim(p_po_number),'')) then
   raise exception 'REQUEST_PAYLOAD_MISMATCH';
 end if;
 result:=public.record_warehouse_movement_v21(p_code,p_store,p_type,p_quantity,p_movement_date,p_department,p_shift,p_request_id,p_supplier_name,p_po_number);
 if existing.id is null and nullif(trim(p_external),'') is not null then
   update public.warehouse_movements set external_reference=trim(p_external) where id=result;
 end if;
 return result;
end $$;
revoke all on function public.warehouse_v432_record(text,text,text,numeric,date,text,text,uuid,text,text,text) from public,anon,authenticated;
grant execute on function public.warehouse_v432_record(text,text,text,numeric,date,text,text,uuid,text,text,text) to authenticated;
commit;
