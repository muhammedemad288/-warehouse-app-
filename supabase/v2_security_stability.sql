begin;
-- Attendance is denied to API users until a separate HR access policy is approved.
alter table public.workers enable row level security;
alter table public.daily_attendance enable row level security;
create index if not exists daily_attendance_worker_code_idx on public.daily_attendance(worker_code);
alter table public.warehouse_movements add column if not exists created_by uuid;
alter table public.warehouse_movements add column if not exists request_id uuid;
create unique index if not exists warehouse_movements_request_uidx on public.warehouse_movements(created_by,request_id) where request_id is not null;
create or replace function public.audit_warehouse_movement() returns trigger language plpgsql set search_path = '' as $$
begin
 new.created_by := auth.uid();
 return new;
end; $$;
drop trigger if exists audit_warehouse_movement on public.warehouse_movements;
create trigger audit_warehouse_movement before insert on public.warehouse_movements for each row execute function public.audit_warehouse_movement();
create or replace function public.record_warehouse_movement_v2(p_code text,p_store text,p_type text,p_quantity numeric,p_movement_date date,p_department text,p_shift text,p_request_id uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_existing public.warehouse_movements%rowtype;
begin
 if auth.uid() is null or not public.is_inventory_member() then raise exception 'NOT_AUTHORIZED'; end if;
 if p_request_id is null then raise exception 'REQUEST_ID_REQUIRED'; end if;
 if p_quantity is null or p_quantity::text in ('NaN','Infinity','-Infinity') or p_quantity <= 0 then raise exception 'INVALID_QUANTITY'; end if;
 if p_type is null or p_type not in ('in','out','opening') or p_movement_date is null then raise exception 'INVALID_MOVEMENT'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(auth.uid()::text || ':' || p_request_id::text,0));
 select * into v_existing from public.warehouse_movements where created_by=auth.uid() and request_id=p_request_id;
 if found then
  if v_existing.code is distinct from p_code or v_existing.store is distinct from p_store or v_existing.movement_type is distinct from p_type or v_existing.quantity is distinct from p_quantity or v_existing.movement_date is distinct from p_movement_date or v_existing.department is distinct from nullif(trim(p_department),'') or v_existing.shift is distinct from (case when p_type='in' and p_store='plastic' then nullif(trim(p_shift),'') else null end) then raise exception 'REQUEST_PAYLOAD_MISMATCH'; end if;
  return v_existing.id;
 end if;
 v_id := public.record_warehouse_movement(p_code,p_store,p_type,p_quantity,p_movement_date,p_department,p_shift);
 update public.warehouse_movements set request_id=p_request_id where id=v_id;
 return v_id;
end; $$;
revoke all on function public.record_warehouse_movement_v2(text,text,text,numeric,date,text,text,uuid) from public,anon;
grant execute on function public.record_warehouse_movement_v2(text,text,text,numeric,date,text,text,uuid) to authenticated;
revoke execute on function public.record_warehouse_movement(text,text,text,numeric,date,text,text) from public,anon;
revoke execute on function public.is_inventory_member() from public,anon;
commit;
