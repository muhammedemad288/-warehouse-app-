-- Apply after V2, in coordinated deployment. Historical movements remain unchanged.
begin;
alter table public.inventory_members add column role text not null default 'storekeeper' check(role in ('admin','storekeeper'));
alter table public.inventory_members add column warehouse_scope text not null default 'main' check(warehouse_scope in ('main','plastic','all'));
alter table public.inventory_members add column active boolean not null default true;
do $$ begin
 if (select count(*) from public.inventory_members)<>1 then raise exception 'BOOTSTRAP_REQUIRES_EXACTLY_ONE_EXISTING_MEMBER'; end if;
 update public.inventory_members set role='admin',warehouse_scope='all',active=true;
end $$;
alter table public.warehouse_movements add column supplier_name text;
alter table public.warehouse_movements add column po_number text;
create or replace function public.is_inventory_member() returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.inventory_members where user_id=auth.uid() and active);
$$;
create function public.warehouse_access(p_store text,p_admin boolean default false) returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.inventory_members where user_id=auth.uid() and active and (warehouse_scope='all' or warehouse_scope=p_store) and (not p_admin or role='admin'));
$$;
create function public.my_warehouse_access() returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce((select jsonb_build_object('role',role,'scope',warehouse_scope) from public.inventory_members where user_id=auth.uid() and active),'null'::jsonb);
$$;
create function public.warehouse_can_manage() returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.inventory_members where user_id=auth.uid() and active and role='admin' and warehouse_scope='all');
$$;
create function public.warehouse_list_users() returns table(user_id uuid,email text,role text,warehouse_scope text,active boolean) language plpgsql security definer set search_path='' as $$
 begin
 if not public.warehouse_can_manage() then raise exception 'NOT_AUTHORIZED'; end if;
 return query select u.id,u.email::text,m.role,m.warehouse_scope,coalesce(m.active,false) from auth.users u left join public.inventory_members m on m.user_id=u.id order by u.email;
 end;
$$;
create function public.warehouse_set_user(p_user_id uuid,p_role text,p_scope text,p_active boolean) returns void language plpgsql security definer set search_path='' as $$
 begin
 lock table public.inventory_members in share row exclusive mode;
 if not public.warehouse_can_manage() then raise exception 'NOT_AUTHORIZED'; end if;
 if p_user_id=auth.uid() then raise exception 'SELF_CHANGE_NOT_ALLOWED'; end if;
 if p_role is null or p_role not in ('admin','storekeeper') or p_scope is null or p_scope not in ('main','plastic','all') or p_active is null then raise exception 'INVALID_ACCESS'; end if;
 if not exists(select 1 from auth.users where id=p_user_id) then raise exception 'ACCOUNT_NOT_FOUND'; end if;
 insert into public.inventory_members(user_id,role,warehouse_scope,active) values(p_user_id,p_role,p_scope,p_active)
 on conflict(user_id) do update set role=excluded.role,warehouse_scope=excluded.warehouse_scope,active=excluded.active;
 end;
$$;
-- Replace every warehouse policy, not just known names; deny direct movement writes.
do $$ declare p record; begin
 for p in select tablename,policyname from pg_catalog.pg_policies where schemaname='public' and tablename in ('inventory_members','warehouse_items','warehouse_movements') loop
 execute format('drop policy %I on public.%I',p.policyname,p.tablename);
 end loop;
end $$;
alter table public.inventory_members enable row level security;
alter table public.warehouse_items enable row level security;
alter table public.warehouse_movements enable row level security;
create policy scoped_items_read on public.warehouse_items for select to authenticated using(public.warehouse_access(store,false));
create policy admin_items_insert on public.warehouse_items for insert to authenticated with check(public.warehouse_access(store,true));
create policy scoped_movements_read on public.warehouse_movements for select to authenticated using(public.warehouse_access(store,false));
revoke all on public.inventory_members from anon,authenticated;
revoke all on public.warehouse_items,public.warehouse_movements from anon,authenticated;
grant select,insert on public.warehouse_items to authenticated;
grant select on public.warehouse_movements to authenticated;
create function public.record_warehouse_movement_v21(p_code text,p_store text,p_type text,p_quantity numeric,p_movement_date date,p_department text,p_shift text,p_request_id uuid,p_supplier_name text,p_po_number text)
returns uuid language plpgsql security definer set search_path='' as $$
declare v_id uuid; v_existing public.warehouse_movements%rowtype;
 v_supplier text:=nullif(trim(p_supplier_name),''); v_po text:=nullif(trim(p_po_number),'');
begin
 if p_store is null or p_store not in ('main','plastic') or p_type is null or p_type not in ('in','out','opening') then raise exception 'INVALID_MOVEMENT'; end if;
 if not public.warehouse_access(p_store,p_type<>'out') then raise exception 'NOT_AUTHORIZED'; end if;
 if p_request_id is null then raise exception 'REQUEST_ID_REQUIRED'; end if;
 if p_type='in' and p_store='main' then
  if v_supplier is null or v_po is null or length(v_supplier)>200 or length(v_po)>100 then raise exception 'SUPPLIER_PO_REQUIRED'; end if;
 else
  if v_supplier is not null or v_po is not null then raise exception 'SUPPLIER_PO_NOT_APPLICABLE'; end if;
 end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(auth.uid()::text||':'||p_request_id::text,0));
 select * into v_existing from public.warehouse_movements where created_by=auth.uid() and request_id=p_request_id;
 if found and (v_existing.supplier_name is distinct from v_supplier or v_existing.po_number is distinct from v_po) then raise exception 'REQUEST_PAYLOAD_MISMATCH'; end if;
 v_id:=public.record_warehouse_movement_v2(p_code,p_store,p_type,p_quantity,p_movement_date,p_department,p_shift,p_request_id);
 update public.warehouse_movements set supplier_name=v_supplier,po_number=v_po where id=v_id;
 return v_id;
end $$;
revoke all on function public.record_warehouse_movement(text,text,text,numeric,date,text,text),public.record_warehouse_movement_v2(text,text,text,numeric,date,text,text,uuid) from public,anon,authenticated;
revoke all on function public.is_inventory_member(),public.warehouse_access(text,boolean),public.my_warehouse_access(),public.warehouse_can_manage(),public.warehouse_list_users(),public.warehouse_set_user(uuid,text,text,boolean),public.record_warehouse_movement_v21(text,text,text,numeric,date,text,text,uuid,text,text) from public,anon,authenticated;
grant execute on function public.is_inventory_member(),public.warehouse_access(text,boolean),public.my_warehouse_access(),public.warehouse_can_manage(),public.warehouse_list_users(),public.warehouse_set_user(uuid,text,text,boolean),public.record_warehouse_movement_v21(text,text,text,numeric,date,text,text,uuid,text,text) to authenticated;
commit;
