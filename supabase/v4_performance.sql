-- V4: additive migration; existing V3 RPCs and ledger remain compatible.
begin;
lock table public.warehouse_movements in share row exclusive mode;
create table public.warehouse_stock_balances(
 code text not null, store text not null,
 quantity numeric not null default 0,
 primary key(code,store),
 foreign key(code,store) references public.warehouse_items(code,store)
);
alter table public.warehouse_stock_balances enable row level security;
revoke all on public.warehouse_stock_balances from public,anon,authenticated;
grant select on public.warehouse_stock_balances to authenticated;
create policy warehouse_balance_scoped_read on public.warehouse_stock_balances for select to authenticated using(((store='main' and (select public.warehouse_access('main',false))) or (store='plastic' and (select public.warehouse_access('plastic',false)))));
-- Evaluate authorization once per store per statement, not once per ledger row.
alter policy scoped_items_read on public.warehouse_items using(((store='main' and (select public.warehouse_access('main',false))) or (store='plastic' and (select public.warehouse_access('plastic',false)))));
alter policy scoped_movements_read on public.warehouse_movements using(((store='main' and (select public.warehouse_access('main',false))) or (store='plastic' and (select public.warehouse_access('plastic',false)))));
insert into public.warehouse_stock_balances(code,store,quantity)
select code,store,sum(case when movement_type='out' then -quantity else quantity end)
from public.warehouse_movements group by code,store;
-- Internal trigger is not a client-callable endpoint. Metadata-only updates do not touch balances.
create schema if not exists warehouse_private;
revoke all on schema warehouse_private from public,anon,authenticated;
create function warehouse_private.update_stock_balance() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op='UPDATE' and (old.code,old.store,old.movement_type,old.quantity) is not distinct from (new.code,new.store,new.movement_type,new.quantity) then return new; end if;
 if tg_op in ('DELETE','UPDATE') then
  insert into public.warehouse_stock_balances(code,store,quantity)
  values(old.code,old.store,case when old.movement_type='out' then old.quantity else -old.quantity end)
  on conflict(code,store) do update set quantity=public.warehouse_stock_balances.quantity+excluded.quantity;
 end if;
 if tg_op in ('INSERT','UPDATE') then
  insert into public.warehouse_stock_balances(code,store,quantity)
  values(new.code,new.store,case when new.movement_type='out' then -new.quantity else new.quantity end)
  on conflict(code,store) do update set quantity=public.warehouse_stock_balances.quantity+excluded.quantity;
 end if;
 if tg_op='DELETE' then return old; else return new; end if;
end $$;
revoke all on function warehouse_private.update_stock_balance() from public,anon,authenticated;
create trigger warehouse_v4_balance_delta after insert or update or delete on public.warehouse_movements for each row execute function warehouse_private.update_stock_balance();
create index warehouse_v4_movement_order on public.warehouse_movements(created_at desc,id desc);
create index warehouse_v4_store_movement_order on public.warehouse_movements(store,created_at desc,id desc);
create index warehouse_v4_code_movement_order on public.warehouse_movements(code,created_at desc,id desc);
-- All read RPCs use caller privileges and existing RLS.
create function public.warehouse_v4_overview(p_today date,p_catalog boolean default true,p_codes text[] default null) returns jsonb
language sql stable security invoker set search_path='' as $$
 select jsonb_build_object(
 'access',public.my_warehouse_access(),
 'items',case when p_catalog then (select coalesce(jsonb_agg(to_jsonb(i) order by i.code),'[]'::jsonb) from public.warehouse_items i) else null end,
 'balances',(select coalesce(jsonb_object_agg(b.code,b.quantity),'{}'::jsonb) from public.warehouse_stock_balances b where p_codes is null or b.code=any(p_codes)),
 'recent',(select coalesce(jsonb_agg(to_jsonb(m) order by m.created_at desc,m.id desc),'[]'::jsonb) from (select * from public.warehouse_movements order by created_at desc,id desc limit 6)m),
 'activity',(select coalesce(jsonb_agg(to_jsonb(a) order by a.day),'[]'::jsonb) from (select movement_date as day,count(*) filter(where movement_type='in') as ins,count(*) filter(where movement_type='out') as outs,count(*) as total from public.warehouse_movements where movement_date between p_today-6 and p_today group by movement_date)a)
 );
$$;
create function public.warehouse_v4_movements(p_store text default 'all',p_type text default 'all',p_query text default '',p_before_created timestamptz default null,p_before_id uuid default null,p_limit integer default 100) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare exact_code text; result jsonb; needle text:=lower(left(trim(coalesce(p_query,'')),200));
begin
 if needle<>'' then
 select i.code into exact_code from public.warehouse_items i where lower(i.code)=needle and (p_store='all' or i.store=p_store) limit 1;
 end if;
 if exact_code is not null then
 select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id desc),'[]'::jsonb) into result
 from (select m.* from public.warehouse_movements m where m.code=exact_code and (p_store='all' or m.store=p_store) and (p_type='all' or m.movement_type=p_type) and (p_before_created is null or (m.created_at,m.id)<(p_before_created,p_before_id)) order by m.created_at desc,m.id desc limit least(greatest(coalesce(p_limit,100),1),1000))r;
 else
 select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id desc),'[]'::jsonb) into result
 from (select m.* from public.warehouse_movements m join public.warehouse_items i on i.code=m.code and i.store=m.store where (p_store='all' or m.store=p_store) and (p_type='all' or m.movement_type=p_type) and (p_before_created is null or (m.created_at,m.id)<(p_before_created,p_before_id)) and (needle='' or strpos(lower(concat_ws(' ',m.code,i.name_ar,i.name_en,i.name_zh,m.department,m.supplier_name,m.po_number,m.store,case m.store when 'main' then 'المخزن الرئيسي' else 'مخزن البلاستيك' end)),needle)>0) order by m.created_at desc,m.id desc limit least(greatest(coalesce(p_limit,100),1),1000))r;
 end if;
 return result;
end $$;
create function public.warehouse_v4_reports(p_from date default null,p_to date default null,p_offset integer default 0,p_limit integer default 100) returns jsonb
language sql stable security invoker set search_path='' as $$
 with totals as materialized (
 select coalesce(m.department,'بدون قسم') as department,m.store,m.code,count(*) as lines,sum(m.quantity) as qty
 from public.warehouse_movements m where m.movement_type='out' and (p_from is null or m.movement_date>=p_from) and (p_to is null or m.movement_date<=p_to)
 group by coalesce(m.department,'بدون قسم'),m.store,m.code
 ), detail as (
 select t.* from totals t order by t.department,t.store,t.code offset greatest(coalesce(p_offset,0),0) limit least(greatest(coalesce(p_limit,100),1),101)
 ), groups as (
 select department,count(distinct code) as items,sum(lines) as lines from totals group by department
 )
 select jsonb_build_object('groups',(select coalesce(jsonb_agg(to_jsonb(g) order by g.department),'[]'::jsonb) from groups g),'details',(select coalesce(jsonb_agg(to_jsonb(d) order by d.department,d.store,d.code),'[]'::jsonb) from detail d),'total',(select count(*) from totals));
$$;
revoke all on function public.warehouse_v4_overview(date,boolean,text[]),public.warehouse_v4_movements(text,text,text,timestamptz,uuid,integer),public.warehouse_v4_reports(date,date,integer,integer) from public,anon,authenticated;
grant execute on function public.warehouse_v4_overview(date,boolean,text[]),public.warehouse_v4_movements(text,text,text,timestamptz,uuid,integer),public.warehouse_v4_reports(date,date,integer,integer) to authenticated;
commit;
