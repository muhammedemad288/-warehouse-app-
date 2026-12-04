begin;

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
      and (p_actor is null or strpos(lower(coalesce(m.employee_names::text,'')),lower(trim(p_actor)))>0)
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
      and (p_actor is null or strpos(lower(coalesce(e.employee_names::text,'')),lower(trim(p_actor)))>0)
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

create or replace function public.warehouse_v4_overview(p_today date,p_catalog boolean default true,p_codes text[] default null) returns jsonb
language sql stable security invoker set search_path='' as $$
 select jsonb_build_object(
 'access',public.my_warehouse_access(),
 'items',case when p_catalog then (select coalesce(jsonb_agg(to_jsonb(i) order by i.code),'[]'::jsonb) from public.warehouse_items i) else null end,
 'balances',(select coalesce(jsonb_object_agg(b.code,b.quantity),'{}'::jsonb) from public.warehouse_stock_balances b where p_codes is null or b.code=any(p_codes)),
 'recent',(select coalesce(jsonb_agg(to_jsonb(m) order by m.created_at desc,m.id desc),'[]'::jsonb) from (select * from public.warehouse_movements order by created_at desc,id desc limit 6)m),
 'activity',(select coalesce(jsonb_agg(to_jsonb(a) order by a.day),'[]'::jsonb) from (select movement_date as day,count(*) filter(where movement_kind='normal' and movement_type='in') as ins,count(*) filter(where movement_kind='normal' and movement_type='out') as outs,count(*) as total from public.warehouse_movements where movement_date between p_today-6 and p_today group by movement_date)a)
 );
$$;

commit;
