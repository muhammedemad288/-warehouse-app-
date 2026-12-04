begin;

create function public.warehouse_v432_inventory(
 p_codes text[] default null,p_search text default null,p_store text default null,p_source text default null,
 p_from date default null,p_to date default null,p_mode text default 'inquiry',p_days integer default 90,
 p_after_store text default null,p_after_code text default null,p_limit integer default 101
) returns jsonb language sql stable security invoker set search_path='' as $$
 with items as (
  select i.*,coalesce(b.quantity,0) as live_balance
  from public.warehouse_items i left join public.warehouse_stock_balances b using(code,store)
  where (p_codes is null or i.code=any(p_codes)) and (p_store is null or i.store=p_store)
    and (p_source is null or i.source=p_source)
    and (nullif(trim(p_search),'') is null or strpos(lower(concat_ws(' ',i.code,i.name_ar,i.name_en,i.name_zh)),lower(left(trim(p_search),200)))>0)
    and (p_after_code is null or (i.store,i.code)>(p_after_store,p_after_code))
    and (p_mode<>'zero' or coalesce(b.quantity,0)=0)
    and (p_mode<>'slow' or not exists (
      select 1 from public.warehouse_movements m where (m.code,m.store)=(i.code,i.store)
        and m.movement_kind='normal' and m.movement_type in ('in','out')
        and m.movement_date between coalesce(p_to,(statement_timestamp() at time zone 'Africa/Cairo')::date)
            - greatest(1,least(coalesce(p_days,90),36500)) and coalesce(p_to,(statement_timestamp() at time zone 'Africa/Cairo')::date)
    ))
  order by i.store,i.code limit greatest(1,least(coalesce(p_limit,101),501))
 ), rows as (
  select i.*,coalesce(a.beginning,0) beginning,coalesce(a.opening,0) opening,
   coalesce(a.receipts,0) receipts,coalesce(a.issues,0) issues,coalesce(a.reversals,0) reversals,
   coalesce(a.positive_adjustments,0) positive_adjustments,coalesce(a.negative_adjustments,0) negative_adjustments,
   coalesce(a.closing,0) closing,a.last_receipt,a.last_issue,a.last_movement,a.last_operational,
   case when a.last_movement is null then 'no_history' when p_mode='slow' then 'no_recent_operational' end as movement_status
  from items i cross join lateral (
   select
    sum(case when m.movement_type='out' then -m.quantity else m.quantity end) filter(where p_from is not null and m.movement_date<p_from) beginning,
    sum(m.quantity) filter(where (p_from is null or m.movement_date>=p_from) and m.movement_kind='normal' and m.movement_type='opening') opening,
    sum(m.quantity) filter(where (p_from is null or m.movement_date>=p_from) and m.movement_kind='normal' and m.movement_type='in') receipts,
    sum(m.quantity) filter(where (p_from is null or m.movement_date>=p_from) and m.movement_kind='normal' and m.movement_type='out') issues,
    sum(case when m.movement_type='out' then -m.quantity else m.quantity end)
      filter(where (p_from is null or m.movement_date>=p_from) and m.movement_kind='reversal') reversals,
    sum(m.quantity) filter(where (p_from is null or m.movement_date>=p_from) and m.movement_kind='adjustment' and m.movement_type='in') positive_adjustments,
    sum(m.quantity) filter(where (p_from is null or m.movement_date>=p_from) and m.movement_kind='adjustment' and m.movement_type='out') negative_adjustments,
    sum(case when m.movement_type='out' then -m.quantity else m.quantity end) closing,
    max(m.movement_date) filter(where m.movement_kind='normal' and m.movement_type='in') last_receipt,
    max(m.movement_date) filter(where m.movement_kind='normal' and m.movement_type='out') last_issue,
    max(m.movement_date) last_movement,
    max(m.movement_date) filter(where m.movement_kind='normal' and m.movement_type in ('in','out')) last_operational
   from public.warehouse_movements m where (m.code,m.store)=(i.code,i.store)
     and (p_to is null or m.movement_date<=p_to)
  ) a
 )
 select coalesce(jsonb_agg(to_jsonb(rows) order by store,code),'[]'::jsonb) from rows;
$$;

create function public.warehouse_v432_movements(
 p_codes text[] default null,p_query text default null,p_store text default null,p_type text default null,
 p_from date default null,p_to date default null,p_before_created timestamptz default null,p_before_id uuid default null,
 p_limit integer default 101,p_discrepancies boolean default false
) returns jsonb language sql stable security invoker set search_path='' as $$
 with page as (
  select m.* from public.warehouse_movements m
  join public.warehouse_items i using(code,store)
  where (p_codes is null or m.code=any(p_codes)) and (p_store is null or m.store=p_store)
   and (p_type is null or p_type=case when m.movement_kind='normal' then m.movement_type else m.movement_kind end)
   and (p_from is null or m.movement_date>=p_from) and (p_to is null or m.movement_date<=p_to)
   and (not p_discrepancies or (m.movement_kind='adjustment' and m.physical_count is not null))
   and (p_before_created is null or (m.created_at,m.id)<(p_before_created,p_before_id))
   and (nullif(trim(p_query),'') is null or
     strpos(lower(concat_ws(' ',m.code,i.name_ar,i.name_en,i.name_zh,m.transaction_reference,m.external_reference,
       m.physical_count_reference,m.count_reference,m.po_number,m.supplier_name,m.department,m.employee_names::text)),
       lower(left(trim(p_query),200)))>0)
  order by m.created_at desc,m.id desc limit greatest(1,least(coalesce(p_limit,101),1000))
 )
 select coalesce(jsonb_agg(to_jsonb(p)||jsonb_build_object('reversal_id',r.id,'original_movement_type',o.movement_type)
  order by p.created_at desc,p.id desc),'[]') from page p
 left join public.warehouse_movements r on r.reversed_movement_id=p.id
 left join public.warehouse_movements o on o.id=p.reversed_movement_id;
$$;

create function public.warehouse_v432_activity(
 p_mode text,p_store text default null,p_from date default null,p_to date default null,
 p_codes text[] default null,p_offset integer default 0,p_limit integer default 101
) returns jsonb language sql stable security invoker set search_path='' as $$
 with filtered as (
  select m.* from public.warehouse_movements m
  where (p_store is null or m.store=p_store) and (p_from is null or m.movement_date>=p_from)
   and (p_to is null or m.movement_date<=p_to) and (p_codes is null or m.code=any(p_codes))
 ), daily as (
  select movement_date as day,store,count(*) as total,
   count(*) filter(where movement_kind='normal' and movement_type='opening') opening,
   count(*) filter(where movement_kind='normal' and movement_type='in') receipts,
   count(*) filter(where movement_kind='normal' and movement_type='out') issues,
   count(*) filter(where movement_kind='reversal') reversals,
   count(*) filter(where movement_kind='adjustment' and movement_type='in') positive_adjustments,
   count(*) filter(where movement_kind='adjustment' and movement_type='out') negative_adjustments
  from filtered where p_mode='daily' group by movement_date,store
 ), totals as (
  select m.code,m.store,i.unit,i.name_ar,i.name_en,i.name_zh,
   case when p_mode='department' then m.department end department,sum(m.quantity) quantity,count(*) issues
  from filtered m join public.warehouse_items i using(code,store)
  where p_mode in ('ranking','department') and m.movement_kind='normal' and m.movement_type='out'
   and not exists(select 1 from public.warehouse_movements r where r.reversed_movement_id=m.id
    and (p_to is null or r.movement_date<=p_to))
  group by m.code,m.store,i.unit,i.name_ar,i.name_en,i.name_zh,case when p_mode='department' then m.department end
 ), rows as (
  select to_jsonb(d) payload,d.day,null::text unit,null::numeric quantity,d.store,null::text code,null::text department
  from daily d
  union all
  select to_jsonb(t)||jsonb_build_object('rank',dense_rank() over(partition by t.unit,case when t.unit='other' then t.code end order by t.quantity desc)),
   null::date,t.unit,t.quantity,t.store,t.code,t.department from totals t
 ), page as (
  select * from rows order by day desc,unit,quantity desc,store,code,department
  offset greatest(coalesce(p_offset,0),0) limit greatest(1,least(coalesce(p_limit,101),501))
 )
 select coalesce(jsonb_agg(payload order by day desc,unit,quantity desc,store,code,department),'[]') from page;
$$;

-- Only requested codes are reconstructed, using all movements for those codes.
create function public.warehouse_v432_running_balances(p_codes text[])
returns jsonb language sql stable security invoker set search_path='' as $$
 with ledger as (
  select id,case when movement_type='out' then -quantity else quantity end delta,
   sum(case when movement_type='out' then -quantity else quantity end) over(
    partition by store,code order by movement_date,created_at,id rows unbounded preceding) balance_after
  from public.warehouse_movements where code=any(p_codes)
 )
 select coalesce(jsonb_object_agg(id,jsonb_build_array(balance_after-delta,balance_after)),'{}') from ledger;
$$;

revoke all on function public.warehouse_v432_inventory(text[],text,text,text,date,date,text,integer,text,text,integer),
 public.warehouse_v432_movements(text[],text,text,text,date,date,timestamptz,uuid,integer,boolean),
 public.warehouse_v432_activity(text,text,date,date,text[],integer,integer),
 public.warehouse_v432_running_balances(text[]) from public,anon,authenticated;
grant execute on function public.warehouse_v432_inventory(text[],text,text,text,date,date,text,integer,text,text,integer),
 public.warehouse_v432_movements(text[],text,text,text,date,date,timestamptz,uuid,integer,boolean),
 public.warehouse_v432_activity(text,text,date,date,text[],integer,integer),
 public.warehouse_v432_running_balances(text[]) to authenticated;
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
      coalesce(m.transaction_reference,m.count_reference,m.po_number,m.request_id::text) as reference) k
    where ((m.store='main' and (select public.warehouse_access('main',true)))
        or (m.store='plastic' and (select public.warehouse_access('plastic',true))))
      and (p_from is null or m.created_at >= p_from::timestamp at time zone 'Africa/Cairo')
      and (p_to is null or m.created_at < (p_to+1)::timestamp at time zone 'Africa/Cairo')
      and (p_store is null or m.store=p_store)
      and (p_kind is null or k.kind=p_kind)
      and (p_actor is null or strpos(lower(coalesce(m.employee_names::text,'')),lower(trim(p_actor)))>0)
      and (p_reference is null or strpos(lower(concat_ws(' ',k.reference,m.external_reference,m.count_reference,m.physical_count_reference,m.po_number)),lower(p_reference))>0)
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
      and (p_reference is null or strpos(lower(concat_ws(' ',e.reference,e.details->>'count_reference')),lower(p_reference))>0)
      and (p_query is null or strpos(lower(concat_ws(' ',e.code,e.kind,e.reference,e.employee_names,e.employee_role,e.details::text)),lower(p_query))>0)
      and (p_before_at is null or (e.created_at,e.id)<(p_before_at,p_before_id))
    order by e.created_at desc,e.id desc limit 101
  ), page as (
    select p.*,m.employee_names,m.employee_role,to_jsonb(m)||jsonb_build_object('reversal_id',r.id) as details from movement_page p join public.warehouse_movements m using(id)
    left join public.warehouse_movements r on r.reversed_movement_id=m.id
    union all
    select e.id,e.created_at,e.created_by,e.store,e.code,e.kind,e.reference,e.employee_names,e.employee_role,e.details from event_page e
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
 from (select m.* from public.warehouse_movements m join public.warehouse_items i on i.code=m.code and i.store=m.store where (p_store='all' or m.store=p_store) and (p_type='all' or case when m.movement_kind='normal' then m.movement_type else m.movement_kind end=p_type) and (p_before_created is null or (m.created_at,m.id)<(p_before_created,p_before_id)) and (needle='' or strpos(lower(concat_ws(' ',m.code,i.name_ar,i.name_en,i.name_zh,m.transaction_reference,m.external_reference,m.physical_count_reference,m.employee_names::text,m.correction_reason,m.count_reference,m.department,m.supplier_name,m.po_number,m.store,case m.store when 'main' then 'المخزن الرئيسي' else 'مخزن البلاستيك' end)),needle)>0) order by m.created_at desc,m.id desc limit least(greatest(coalesce(p_limit,100),1),1000))r;
 end if;
 return result;
end $$;


commit;
