begin;

-- Replan with bound values so optional predicates are pruned. The statement
-- text is fixed and the caller's RLS policies still apply.
create or replace function public.warehouse_v432_inventory(
 p_codes text[] default null,p_search text default null,p_store text default null,p_source text default null,
 p_from date default null,p_to date default null,p_mode text default 'inquiry',p_days integer default 90,
 p_after_store text default null,p_after_code text default null,p_limit integer default 101
) returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;
begin
 execute $query$
with items as (
  select i.*,coalesce(b.quantity,0) as live_balance
  from public.warehouse_items i left join public.warehouse_stock_balances b using(code,store)
  where ($1 is null or i.code=any($1)) and ($3 is null or i.store=$3)
    and ($4 is null or i.source=$4)
    and (nullif(trim($2),'') is null or strpos(lower(concat_ws(' ',i.code,i.name_ar,i.name_en,i.name_zh)),lower(left(trim($2),200)))>0)
    and ($10 is null or (i.store,i.code)>($9,$10))
    and ($7<>'zero' or coalesce(b.quantity,0)=0)
    and ($7<>'slow' or not exists (
      select 1 from public.warehouse_movements m where (m.code,m.store)=(i.code,i.store)
        and m.movement_kind='normal' and m.movement_type in ('in','out')
        and m.movement_date between coalesce($6,(statement_timestamp() at time zone 'Africa/Cairo')::date)
            - greatest(1,least(coalesce($8,90),36500)) and coalesce($6,(statement_timestamp() at time zone 'Africa/Cairo')::date)
    ))
  order by i.store,i.code limit greatest(1,least(coalesce($11,101),501))
 ), rows as (
  select i.*,coalesce(a.beginning,0) beginning,coalesce(a.opening,0) opening,
   coalesce(a.receipts,0) receipts,coalesce(a.issues,0) issues,coalesce(a.reversals,0) reversals,
   coalesce(a.positive_adjustments,0) positive_adjustments,coalesce(a.negative_adjustments,0) negative_adjustments,
   coalesce(a.closing,0) closing,a.last_receipt,a.last_issue,a.last_movement,a.last_operational,
   case when a.last_movement is null then 'no_history' when $7='slow' then 'no_recent_operational' end as movement_status
  from items i cross join lateral (
   select
    sum(case when m.movement_type='out' then -m.quantity else m.quantity end) filter(where $5 is not null and m.movement_date<$5) beginning,
    sum(m.quantity) filter(where ($5 is null or m.movement_date>=$5) and m.movement_kind='normal' and m.movement_type='opening') opening,
    sum(m.quantity) filter(where ($5 is null or m.movement_date>=$5) and m.movement_kind='normal' and m.movement_type='in') receipts,
    sum(m.quantity) filter(where ($5 is null or m.movement_date>=$5) and m.movement_kind='normal' and m.movement_type='out') issues,
    sum(case when m.movement_type='out' then -m.quantity else m.quantity end)
      filter(where ($5 is null or m.movement_date>=$5) and m.movement_kind='reversal') reversals,
    sum(m.quantity) filter(where ($5 is null or m.movement_date>=$5) and m.movement_kind='adjustment' and m.movement_type='in') positive_adjustments,
    sum(m.quantity) filter(where ($5 is null or m.movement_date>=$5) and m.movement_kind='adjustment' and m.movement_type='out') negative_adjustments,
    sum(case when m.movement_type='out' then -m.quantity else m.quantity end) closing,
    max(m.movement_date) filter(where m.movement_kind='normal' and m.movement_type='in') last_receipt,
    max(m.movement_date) filter(where m.movement_kind='normal' and m.movement_type='out') last_issue,
    max(m.movement_date) last_movement,
    max(m.movement_date) filter(where m.movement_kind='normal' and m.movement_type in ('in','out')) last_operational
   from public.warehouse_movements m where (m.code,m.store)=(i.code,i.store)
     and ($6 is null or m.movement_date<=$6)
  ) a
 )
 select coalesce(jsonb_agg(to_jsonb(rows) order by store,code),'[]'::jsonb) from rows
 $query$ into result using p_codes,p_search,p_store,p_source,p_from,p_to,p_mode,p_days,p_after_store,p_after_code,p_limit;
 return result;
end $$;

create or replace function public.warehouse_v432_movements(
 p_codes text[] default null,p_query text default null,p_store text default null,p_type text default null,
 p_from date default null,p_to date default null,p_before_created timestamptz default null,p_before_id uuid default null,
 p_limit integer default 101,p_discrepancies boolean default false
) returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;
begin
 execute $query$
with page as (
  select m.* from public.warehouse_movements m
  join public.warehouse_items i using(code,store)
  where ($1 is null or m.code=any($1)) and ($3 is null or m.store=$3)
   and ($4 is null or $4=case when m.movement_kind='normal' then m.movement_type else m.movement_kind end)
   and ($5 is null or m.movement_date>=$5) and ($6 is null or m.movement_date<=$6)
   and (not $10 or (m.movement_kind='adjustment' and m.physical_count is not null))
   and ($7 is null or (m.created_at,m.id)<($7,$8))
   and (nullif(trim($2),'') is null or case
     when trim($2) ~* '^(REC|ISS|ADJ|REV|CNT|OPN)-[0-9]{8}-[0-9]{4,}$' then
       m.transaction_reference=upper(trim($2)) or m.physical_count_reference=upper(trim($2))
       or lower(m.external_reference)=lower(trim($2))
     else strpos(lower(concat_ws(' ',m.code,i.name_ar,i.name_en,i.name_zh,m.transaction_reference,m.external_reference,
       m.physical_count_reference,m.count_reference,m.po_number,m.supplier_name,m.department,m.employee_names::text)),
       lower(left(trim($2),200)))>0 end)
  order by m.created_at desc,m.id desc limit greatest(1,least(coalesce($9,101),1000))
 )
 select coalesce(jsonb_agg(to_jsonb(p)||jsonb_build_object('reversal_id',r.id,'original_movement_type',o.movement_type)
  order by p.created_at desc,p.id desc),'[]') from page p
 left join public.warehouse_movements r on r.reversed_movement_id=p.id
 left join public.warehouse_movements o on o.id=p.reversed_movement_id
 $query$ into result using p_codes,p_query,p_store,p_type,p_from,p_to,p_before_created,p_before_id,p_limit,p_discrepancies;
 return result;
end $$;

commit;
