begin;
create function public.warehouse_v41_stock_export(p_store text default 'all',p_as_of date default null)
returns jsonb language sql stable security invoker set search_path='' as $$
with totals as (
 select code,store,
 coalesce(sum(quantity) filter(where movement_type='opening'),0) as opening,
 coalesce(sum(quantity) filter(where movement_type='in'),0) as receiving,
 coalesce(sum(quantity) filter(where movement_type='out'),0) as issuing
 from public.warehouse_movements
 where (p_store='all' or store=p_store) and (p_as_of is null or movement_date<=p_as_of)
 group by code,store
), rows as (
 select i.code,i.name_ar,i.name_en,i.name_zh,i.store,i.unit,i.source,
 coalesce(t.opening,0) as opening,coalesce(t.receiving,0) as receiving,coalesce(t.issuing,0) as issuing,
 coalesce(t.opening,0)+coalesce(t.receiving,0)-coalesce(t.issuing,0) as balance
 from public.warehouse_items i left join totals t on i.code=t.code and i.store=t.store
 where (p_store='all' or i.store=p_store)
 and (p_as_of is null or (i.created_at at time zone 'Africa/Cairo')::date<=p_as_of or t.code is not null)
)
select jsonb_build_object('access',public.my_warehouse_access(),'exported_at',statement_timestamp(),'as_of',p_as_of,'rows',coalesce((select jsonb_agg(to_jsonb(r) order by r.store,r.code) from rows r),'[]'::jsonb));
$$;
revoke all on function public.warehouse_v41_stock_export(text,date) from public,anon,authenticated;
grant execute on function public.warehouse_v41_stock_export(text,date) to authenticated;
commit;
