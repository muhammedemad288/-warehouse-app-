begin;

create or replace function public.warehouse_v432_running_balances(p_codes text[])
returns jsonb language sql stable security invoker set search_path='' as $$
 with ledger as (
  select id,code,store,case when movement_type='out' then -quantity else quantity end delta,
   sum(case when movement_type='out' then -quantity else quantity end) over(
    partition by store,code order by movement_date,created_at,id rows unbounded preceding) balance_after
   ,sum(case when movement_type='out' then -quantity else quantity end)
     over(partition by store,code) as ledger_total
  from public.warehouse_movements where code=any(p_codes)
 )
 select coalesce(jsonb_object_agg(id,jsonb_build_array(balance_after-delta,balance_after)),'{}') from ledger l left join public.warehouse_stock_balances b using(code,store)
 where l.ledger_total=coalesce(b.quantity,0);
$$;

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
               or (lower(x.reason) in ('other','أخرى','其他') and x.notes is null)
               or coalesce(length(x.reason),0) not between 1 and 500 then 'INVALID_COUNT'
             when i.code is null then 'ITEM_NOT_FOUND'
             when exists(select 1 from public.warehouse_v432_periods p where p.store=x.store
               and p.reopened_at is null and (statement_timestamp() at time zone 'Africa/Cairo')::date
               between p.from_date and p.to_date) then 'PERIOD_CLOSED'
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

commit;
