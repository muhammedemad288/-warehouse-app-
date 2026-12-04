begin;
alter table public.warehouse_movements add column movement_kind text not null default 'normal' check (movement_kind in ('normal','reversal','adjustment')), add column reversed_movement_id uuid unique references public.warehouse_movements(id), add column correction_reason text, add column count_reference text, add column expected_balance numeric, add column physical_count numeric;
create function public.warehouse_v43_correct(p_code text,p_store text,p_reason text,p_request uuid,p_original uuid default null,p_expected numeric default null,p_count numeric default null,p_reference text default null) returns uuid language plpgsql security definer set search_path='' as $$
declare b numeric; d numeric; o public.warehouse_movements%rowtype; e public.warehouse_movements%rowtype; result uuid; k text; 
begin
 if auth.uid() is null or p_store is null or not coalesce(public.warehouse_access(p_store,true),false) then raise exception 'NOT_AUTHORIZED'; end if;
 if p_request is null or nullif(trim(p_reason),'') is null or length(p_reason)>500 then raise exception 'INVALID_REASON_OR_REQUEST'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(auth.uid()::text||':'||p_request::text,0));
 perform 1 from public.warehouse_items where code=p_code and store=p_store for update;
 if not found then raise exception 'ITEM_NOT_FOUND'; end if;
 select * into e from public.warehouse_movements where created_by=auth.uid() and request_id=p_request;
 if found then
 if e.movement_kind='normal' or e.code is distinct from p_code or e.store is distinct from p_store or e.reversed_movement_id is distinct from p_original or e.correction_reason is distinct from trim(p_reason) or e.expected_balance is distinct from p_expected or e.physical_count is distinct from p_count or e.count_reference is distinct from p_reference then raise exception 'REQUEST_PAYLOAD_MISMATCH'; end if;
 return e.id; end if;
 select coalesce((select quantity from public.warehouse_stock_balances where code=p_code and store=p_store),0) into b;
 if p_original is not null then
 if p_expected is not null or p_count is not null or p_reference is not null then raise exception 'INVALID_REVERSAL'; end if;
 select * into o from public.warehouse_movements where id=p_original and code=p_code and store=p_store and movement_kind='normal';
 if not found then raise exception 'INVALID_ORIGINAL'; end if;
 if exists(select 1 from public.warehouse_movements where reversed_movement_id=p_original) then raise exception 'ALREADY_REVERSED'; end if;
 d:=case when o.movement_type='out' then o.quantity else -o.quantity end; k:='reversal';
 else
 if p_expected is null or p_count is null or p_count<0 or p_count::text in ('NaN','Infinity','-Infinity') or p_count<>trunc(p_count,6) or nullif(trim(p_reference),'') is null or length(p_reference)>200 then raise exception 'INVALID_COUNT'; end if;
 if p_expected<>b then raise exception 'STALE_BALANCE'; end if;
 d:=p_count-b; k:='adjustment';
 end if;
 if d=0 then raise exception 'NO_DIFFERENCE'; end if;
 if b+d<0 then raise exception 'INSUFFICIENT_STOCK'; end if;
 insert into public.warehouse_movements(code,store,movement_type,quantity,movement_date,created_by,request_id,movement_kind,reversed_movement_id,correction_reason,count_reference,expected_balance,physical_count)
 values(p_code,p_store,case when d<0 then 'out' else 'in' end,abs(d),(statement_timestamp() at time zone 'Africa/Cairo')::date,auth.uid(),p_request,k,p_original,trim(p_reason),p_reference,p_expected,p_count) returning id into result;
 return result;
end $$;
revoke all on function public.warehouse_v43_correct(text,text,text,uuid,uuid,numeric,numeric,text) from public,anon,authenticated;
grant execute on function public.warehouse_v43_correct(text,text,text,uuid,uuid,numeric,numeric,text) to authenticated;
create function public.warehouse_v43_card(p_code text,p_store text,p_from date default null,p_to date default null,p_offset integer default 0) returns jsonb language sql stable security invoker set search_path='' as $$
with ledger as (select m.*,case when movement_type='out' then -quantity else quantity end as delta,sum(case when movement_type='out' then -quantity else quantity end) over(order by movement_date,created_at,id rows unbounded preceding) as balance_after from public.warehouse_movements m where code=p_code and store=p_store), page as (select *,balance_after-delta as balance_before from ledger where (p_from is null or movement_date>=p_from) and (p_to is null or movement_date<=p_to) order by movement_date desc,created_at desc,id desc offset greatest(coalesce(p_offset,0),0) limit 100) select coalesce(jsonb_agg(to_jsonb(page) order by movement_date desc,created_at desc,id desc),'[]'::jsonb) from page;
$$;
revoke all on function public.warehouse_v43_card(text,text,date,date,integer) from public,anon,authenticated;
grant execute on function public.warehouse_v43_card(text,text,date,date,integer) to authenticated;
commit;