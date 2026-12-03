-- Minimal isolated PostgreSQL fixture. No production records or credentials.
create role anon nologin;
create role authenticated nologin;
create schema auth;
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
create table public.inventory_members(user_id uuid primary key);
create table public.warehouse_items(code text primary key,store text not null);
create table public.warehouse_movements(id uuid primary key default gen_random_uuid(),code text references public.warehouse_items(code),store text not null,movement_type text not null,quantity numeric not null,movement_date date not null,department text,shift text,created_at timestamptz not null default now());
alter table public.inventory_members enable row level security;
alter table public.warehouse_items enable row level security;
alter table public.warehouse_movements enable row level security;
CREATE OR REPLACE FUNCTION public.is_inventory_member()
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
select exists (
select 1 from public.inventory_members m where m.user_id = auth.uid()
);
$function$;

CREATE OR REPLACE FUNCTION public.record_warehouse_movement(p_code text, p_store text, p_type text, p_quantity numeric, p_movement_date date, p_department text DEFAULT NULL::text, p_shift text DEFAULT NULL::text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
declare
v_item public.warehouse_items%rowtype;
v_balance numeric;
v_id uuid;
v_department text := nullif(trim(p_department), '');
v_shift text := nullif(trim(p_shift), '');
begin
if not public.is_inventory_member() then
raise exception 'NOT_AUTHORIZED';
end if;
if p_quantity is null or p_quantity <= 0 or p_quantity = 'NaN'::numeric or p_quantity <> trunc(p_quantity, 6) then
raise exception 'INVALID_QUANTITY';
end if;
if p_type not in ('in','out','opening') then
raise exception 'INVALID_MOVEMENT_TYPE';
end if;

-- Serialize movements for this item so simultaneous issues cannot overspend stock.
select * into v_item
from public.warehouse_items
where code = p_code
for update;

if not found or v_item.store <> p_store then
raise exception 'ITEM_NOT_IN_SELECTED_WAREHOUSE';
end if;
if p_type = 'out' and v_department is null then
raise exception 'RECEIVING_DEPARTMENT_REQUIRED';
end if;
if p_type = 'in' and p_store = 'plastic' and v_shift is null then
raise exception 'SHIFT_REQUIRED';
end if;

if p_type = 'out' then
select coalesce(sum(case when movement_type = 'out' then -quantity else quantity end), 0)
into v_balance
from public.warehouse_movements
where code = p_code and store = p_store;
if p_quantity > v_balance then
raise exception 'INSUFFICIENT_STOCK:%', v_balance;
end if;
end if;

insert into public.warehouse_movements
(code, store, movement_type, quantity, movement_date, department, shift)
values
(p_code, p_store, p_type, p_quantity, p_movement_date, v_department,
case when p_type = 'in' and p_store = 'plastic' then v_shift else null end)
returning id into v_id;
return v_id;
end;
$function$;
