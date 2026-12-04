begin;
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
 select jsonb_build_object('groups',(select coalesce(jsonb_agg(to_jsonb(g) order by g.department),'[]'::jsonb) from groups g),'details',(select coalesce(jsonb_agg(to_jsonb(d) order by d.department,d.store,d.code),'[]'::jsonb) from detail d),'total',(select count(*) from totals));
$$;
create or replace function public.warehouse_v41_stock_export(p_store text default 'all',p_as_of date default null)
returns jsonb language sql stable security invoker set search_path='' as $$
with totals as (
 select code,store,
 coalesce(sum(quantity) filter(where movement_type='opening' and movement_kind='normal'),0) as opening,
 coalesce(sum(quantity) filter(where movement_type='in' and movement_kind='normal'),0) as receiving,
 coalesce(sum(quantity) filter(where movement_type='out' and movement_kind='normal'),0) as issuing,
 coalesce(sum(case when movement_type='out' then -quantity else quantity end) filter(where movement_kind<>'normal'),0) as corrections
 from public.warehouse_movements
 where (p_store='all' or store=p_store) and (p_as_of is null or movement_date<=p_as_of)
 group by code,store
), rows as (
 select i.code,i.name_ar,i.name_en,i.name_zh,i.store,i.unit,i.source,
 coalesce(t.opening,0) as opening,coalesce(t.receiving,0) as receiving,coalesce(t.issuing,0) as issuing,
 coalesce(t.corrections,0) as corrections, coalesce(t.opening,0)+coalesce(t.receiving,0)-coalesce(t.issuing,0)+coalesce(t.corrections,0) as balance
 from public.warehouse_items i left join totals t on i.code=t.code and i.store=t.store
 where (p_store='all' or i.store=p_store)
 and (p_as_of is null or (i.created_at at time zone 'Africa/Cairo')::date<=p_as_of or t.code is not null)
)
select jsonb_build_object('access',public.my_warehouse_access(),'exported_at',statement_timestamp(),'as_of',p_as_of,'rows',coalesce((select jsonb_agg(to_jsonb(r) order by r.store,r.code) from rows r),'[]'::jsonb));
$$;
revoke all on function public.warehouse_v41_stock_export(text,date) from public,anon,authenticated;
grant execute on function public.warehouse_v41_stock_export(text,date) to authenticated;

create function public.warehouse_v43_audit(p_offset integer default 0) returns jsonb language sql stable security invoker set search_path='' as $$ select coalesce(jsonb_agg(to_jsonb(m) order by created_at desc,id desc),'[]'::jsonb) from (select * from public.warehouse_movements where public.warehouse_access(store,true) order by created_at desc,id desc offset greatest(coalesce(p_offset,0),0) limit 100)m; $$;
revoke all on function public.warehouse_v43_audit(integer) from public,anon,authenticated;
grant execute on function public.warehouse_v43_audit(integer) to authenticated;
create function public.warehouse_v43_counts(p_rows jsonb,p_preview boolean default true) returns jsonb language plpgsql security invoker set search_path='' as $$
declare r jsonb; n integer:=0; results jsonb:='[]'; errors jsonb:='[]'; b numeric; actual numeric; req uuid; c text; s text; ref text;
begin
 if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'INVALID_ROWS'; end if;
 if jsonb_array_length(p_rows) not between 1 and 500 then raise exception 'INVALID_ROW_COUNT'; end if;
 begin
 for r in select value from jsonb_array_elements(p_rows) order by value->>'code',value->>'store' loop
 n:=n+1;
 begin
 c:=r->>'code'; s:=r->>'store'; ref:=r->>'reference'; actual:=(r->>'physical_count')::numeric;
 if not coalesce(public.warehouse_access(s,true),false) then raise exception 'NOT_AUTHORIZED'; end if;
 if c is null or s is null or nullif(trim(ref),'') is null or nullif(trim(r->>'reason'),'') is null or actual is null or actual<0 or actual::text in ('NaN','Infinity','-Infinity') or actual<>trunc(actual,6) then raise exception 'INVALID_COUNT'; end if;
 if (select count(*) from jsonb_array_elements(p_rows) x where x->>'code'=c and x->>'store'=s)>1 then raise exception 'DUPLICATE_ITEM'; end if;
 if not exists(select 1 from public.warehouse_items where code=c and store=s) then raise exception 'ITEM_NOT_FOUND'; end if;
 select coalesce((select quantity from public.warehouse_stock_balances where code=c and store=s),0) into b;
 if not p_preview then
 if r->>'expected_balance' is null or (r->>'expected_balance')::numeric<>b then raise exception 'STALE_BALANCE'; end if;
 if b<>actual then req:=md5('V43COUNT:'||s||':'||c||':'||ref)::uuid; perform public.warehouse_v43_correct(c,s,r->>'reason',req,null,b,actual,ref); end if;
 end if;
 results:=results||jsonb_build_array(r||jsonb_build_object('expected_balance',b,'difference',actual-b));
 exception when others then errors:=errors||jsonb_build_array(jsonb_build_object('row',n,'code',c,'error',sqlerrm)); end;
 end loop;
 if jsonb_array_length(errors)>0 then raise exception 'BATCH_ROLLBACK'; end if;
 exception when raise_exception then if sqlerrm<>'BATCH_ROLLBACK' then raise; end if; end;
 return jsonb_build_object('rows',results,'errors',errors,'accepted',case when jsonb_array_length(errors)>0 then 0 else n end);
end $$;
revoke all on function public.warehouse_v43_counts(jsonb,boolean) from public,anon,authenticated;
grant execute on function public.warehouse_v43_counts(jsonb,boolean) to authenticated;
commit;