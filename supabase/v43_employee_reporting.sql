begin;

alter table public.inventory_members add column employee_names jsonb not null default '{}'::jsonb;
alter table public.warehouse_movements
  add column employee_names jsonb,
  add column posted_balance_before numeric,
  add column posted_balance_after numeric;
alter table public.warehouse_v43_events add column employee_names jsonb;

-- Only snapshots captured at posting time are presented as historical names.
create function warehouse_private.capture_employee() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  select m.employee_names into new.employee_names
  from public.inventory_members m where m.user_id=new.created_by;
  if tg_table_name='warehouse_movements' then
    select b.quantity into new.posted_balance_before
    from public.warehouse_stock_balances b where (b.code,b.store)=(new.code,new.store);
    new.posted_balance_before := coalesce(new.posted_balance_before,0);
    new.posted_balance_after := new.posted_balance_before +
      case when new.movement_type='out' then -new.quantity else new.quantity end;
  end if;
  return new;
end $$;
revoke all on function warehouse_private.capture_employee() from public,anon,authenticated;
create trigger warehouse_snapshot_employee before insert on public.warehouse_movements
for each row execute function warehouse_private.capture_employee();
create trigger warehouse_snapshot_employee before insert on public.warehouse_v43_events
for each row execute function warehouse_private.capture_employee();

create function public.warehouse_v43_employees()
returns table(user_id uuid,role text,warehouse_scope text,active boolean,employee_names jsonb)
language plpgsql stable security definer set search_path='' as $$
begin
  if not public.warehouse_can_manage() then raise exception 'NOT_AUTHORIZED'; end if;
  return query select m.user_id,m.role,m.warehouse_scope,m.active,m.employee_names
  from public.inventory_members m order by m.employee_names->>'ar',m.employee_names->>'en',m.user_id;
end $$;

create function public.warehouse_v43_set_employee(p_user_id uuid,p_ar text,p_en text,p_zh text)
returns void language plpgsql security definer set search_path='' as $$
declare names jsonb;
begin
  lock table public.inventory_members in share row exclusive mode;
  if not public.warehouse_can_manage() then raise exception 'NOT_AUTHORIZED'; end if;
  if greatest(length(p_ar),length(p_en),length(p_zh))>120 then raise exception 'INVALID_NAME'; end if;
  names := jsonb_strip_nulls(jsonb_build_object(
    'ar',nullif(trim(p_ar),''),'en',nullif(trim(p_en),''),'zh',nullif(trim(p_zh),'')
  ));
  update public.inventory_members set employee_names=names where user_id=p_user_id;
  if not found then raise exception 'ACCOUNT_NOT_FOUND'; end if;
end $$;
revoke all on function public.warehouse_v43_employees(),public.warehouse_v43_set_employee(uuid,text,text,text)
from public,anon,authenticated;
grant execute on function public.warehouse_v43_employees(),public.warehouse_v43_set_employee(uuid,text,text,text)
to authenticated;

create function public.warehouse_v43_card_filtered(
  p_code text,p_store text,p_from date default null,p_to date default null,
  p_offset integer default 0,p_kind text default null,p_query text default null
) returns jsonb language sql stable security invoker set search_path='' as $$
  with ledger as (
    select m.*,case when m.movement_type='out' then -m.quantity else m.quantity end as delta,
      sum(case when m.movement_type='out' then -m.quantity else m.quantity end)
        over(order by m.movement_date,m.created_at,m.id rows unbounded preceding) as balance_after
    from public.warehouse_movements m where m.code=p_code and m.store=p_store
  ), page as (
    select l.*,l.balance_after-l.delta as balance_before
    from ledger l
    where (p_from is null or l.movement_date>=p_from) and (p_to is null or l.movement_date<=p_to)
      and (p_kind is null or p_kind=case when l.movement_kind='normal' then l.movement_type else l.movement_kind end)
      and (nullif(trim(p_query),'') is null or strpos(lower(concat_ws(' ',l.code,l.employee_names::text,
        l.department,l.shift,l.supplier_name,l.po_number,l.correction_reason,l.count_reference)),lower(left(trim(p_query),200)))>0)
    order by l.movement_date desc,l.created_at desc,l.id desc
    offset greatest(coalesce(p_offset,0),0) limit 101
  )
  select coalesce(jsonb_agg(to_jsonb(p)||jsonb_build_object(
    'reversal_id',r.id,'original_movement_type',o.movement_type
  ) order by p.movement_date desc,p.created_at desc,p.id desc),'[]'::jsonb)
  from page p
  left join public.warehouse_movements r on r.reversed_movement_id=p.id
  left join public.warehouse_movements o on o.id=p.reversed_movement_id;
$$;

create function public.warehouse_v43_card_totals(p_code text,p_store text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select jsonb_build_object(
    'opening',coalesce(sum(quantity) filter(where movement_kind='normal' and movement_type='opening'),0),
    'receipts',coalesce(sum(quantity) filter(where movement_kind='normal' and movement_type='in'),0),
    'issues',coalesce(sum(quantity) filter(where movement_kind='normal' and movement_type='out'),0),
    'reversals',coalesce(sum(case when movement_type='out' then -quantity else quantity end) filter(where movement_kind='reversal'),0),
    'adjustments',coalesce(sum(case when movement_type='out' then -quantity else quantity end) filter(where movement_kind='adjustment'),0),
    'balance',coalesce((select b.quantity from public.warehouse_stock_balances b where b.code=p_code and b.store=p_store),0)
  ) from public.warehouse_movements where code=p_code and store=p_store;
$$;
revoke all on function public.warehouse_v43_card_filtered(text,text,date,date,integer,text,text),
  public.warehouse_v43_card_totals(text,text) from public,anon,authenticated;
grant execute on function public.warehouse_v43_card_filtered(text,text,date,date,integer,text,text),
  public.warehouse_v43_card_totals(text,text) to authenticated;

create or replace function public.warehouse_v43_audit(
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
      and (p_actor is null or strpos(coalesce(m.employee_names::text,''),lower(p_actor))>0)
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
      and (p_actor is null or strpos(coalesce(e.employee_names::text,''),lower(p_actor))>0)
      and (p_reference is null or strpos(lower(coalesce(e.reference,'')),lower(p_reference))>0)
      and (p_query is null or strpos(lower(concat_ws(' ',e.code,e.kind,e.reference,e.employee_names,e.details::text)),lower(p_query))>0)
      and (p_before_at is null or (e.created_at,e.id)<(p_before_at,p_before_id))
    order by e.created_at desc,e.id desc limit 101
  ), page as (
    select p.*,m.employee_names,to_jsonb(m)||jsonb_build_object('reversal_id',r.id) as details from movement_page p join public.warehouse_movements m using(id)
    left join public.warehouse_movements r on r.reversed_movement_id=m.id
    union all
    select e.id,e.created_at,e.created_by,e.store,e.code,e.kind,e.reference,e.employee_names,e.details from event_page e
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
 select coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('reversal_id',(select v.id from public.warehouse_movements v where v.reversed_movement_id=r.id),'original_movement_type',(select o.movement_type from public.warehouse_movements o where o.id=r.reversed_movement_id)) order by r.created_at desc,r.id desc),'[]'::jsonb) into result
 from (select m.* from public.warehouse_movements m where m.code=exact_code and (p_store='all' or m.store=p_store) and (p_type='all' or case when m.movement_kind='normal' then m.movement_type else m.movement_kind end=p_type) and (p_before_created is null or (m.created_at,m.id)<(p_before_created,p_before_id)) order by m.created_at desc,m.id desc limit least(greatest(coalesce(p_limit,100),1),1000))r;
 else
 select coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('reversal_id',(select v.id from public.warehouse_movements v where v.reversed_movement_id=r.id),'original_movement_type',(select o.movement_type from public.warehouse_movements o where o.id=r.reversed_movement_id)) order by r.created_at desc,r.id desc),'[]'::jsonb) into result
 from (select m.* from public.warehouse_movements m join public.warehouse_items i on i.code=m.code and i.store=m.store where (p_store='all' or m.store=p_store) and (p_type='all' or case when m.movement_kind='normal' then m.movement_type else m.movement_kind end=p_type) and (p_before_created is null or (m.created_at,m.id)<(p_before_created,p_before_id)) and (needle='' or strpos(lower(concat_ws(' ',m.code,i.name_ar,i.name_en,i.name_zh,m.employee_names::text,m.correction_reason,m.count_reference,m.department,m.supplier_name,m.po_number,m.store,case m.store when 'main' then 'المخزن الرئيسي' else 'مخزن البلاستيك' end)),needle)>0) order by m.created_at desc,m.id desc limit least(greatest(coalesce(p_limit,100),1),1000))r;
 end if;
 return result;
end $$;

create function public.warehouse_v43_day_metrics(p_date date)
returns jsonb language sql stable security invoker set search_path='' as $$
  select jsonb_build_object(
    'opening', count(*) filter(where movement_kind='normal' and movement_type='opening'),
    'receipts',count(*) filter(where movement_kind='normal' and movement_type='in'),
    'issues',count(*) filter(where movement_kind='normal' and movement_type='out'),
    'positive',count(*) filter(where movement_kind='adjustment' and movement_type='in'),
    'negative',count(*) filter(where movement_kind='adjustment' and movement_type='out'),
    'reversals',count(*) filter(where movement_kind='reversal'),
    'discrepancies',count(*) filter(where movement_kind='adjustment' and count_reference is not null)
  ) from public.warehouse_movements where movement_date=p_date;
$$;
revoke all on function public.warehouse_v43_day_metrics(date) from public,anon,authenticated;
grant execute on function public.warehouse_v43_day_metrics(date) to authenticated;
create or replace function public.warehouse_v4_reports(p_from date default null,p_to date default null,p_offset integer default 0,p_limit integer default 100) returns jsonb
language sql stable security invoker set search_path='' as $$
 with totals as materialized (
 select coalesce(m.department,'بدون قسم') as department,m.store,m.code,count(*) as lines,sum(m.quantity) as qty, jsonb_agg(distinct coalesce(m.employee_names,'{}'::jsonb)) as employees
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

commit;
