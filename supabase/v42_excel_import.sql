begin;
-- Stage 1: insert only, never overwrite catalog. RLS enforces scoped admin.
create function public.warehouse_v42_import_items(p_rows jsonb,p_preview boolean default true) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare r jsonb; n int:=0; errors jsonb:='[]'; c text; st text; src text; u text;
begin
 if coalesce(public.my_warehouse_access()->>'role','')<>'admin' then raise exception 'NOT_AUTHORIZED'; end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 20000 then raise exception 'INVALID_ROW_COUNT';end if;
 for r in select value from jsonb_array_elements(p_rows) loop
 n:=n+1;c:=trim(coalesce(r->>'code',''));src:=r->>'source';st:=case src when 'internal' then 'plastic' when 'local' then 'main' when 'imported' then 'main' end;u:=coalesce(nullif(r->>'unit',''),'count');
 if c='' or length(c)>60 or trim(coalesce(r->>'name_ar',''))='' or length(r->>'name_ar')>120 or length(r->>'name_en')>120 or length(r->>'name_zh')>120 or st is null or u not in ('count','kg','g','m','other') then errors:=errors||jsonb_build_array(jsonb_build_object('row',n+1,'error','INVALID_ITEM'));
 elsif not public.warehouse_access(st,true) then errors:=errors||jsonb_build_array(jsonb_build_object('row',n+1,'error','NOT_AUTHORIZED'));
 end if;
 end loop;
 -- Case insensitive duplicate detection, including existing catalog.
 with a as (select trim(value->>'code') c,ordinality+1 rn from jsonb_array_elements(p_rows) with ordinality), d as (select lower(a.c) c from a group by lower(a.c) having count(*)>1)
 select errors||coalesce(jsonb_agg(jsonb_build_object('row',a.rn,'error','DUPLICATE_CODE')),'[]') into errors from a where lower(a.c) in(select d.c from d) or exists(select 1 from public.warehouse_items i where lower(i.code)=lower(a.c));
 if jsonb_array_length(errors)>0 or p_preview is distinct from false then return jsonb_build_object('rows',n,'errors',errors,'inserted',0);end if;
 insert into public.warehouse_items(code,name_ar,name_en,name_zh,source,store,unit)
 select trim(v->>'code'),trim(v->>'name_ar'),nullif(trim(v->>'name_en'),''),nullif(trim(v->>'name_zh'),''),v->>'source',case v->>'source' when 'internal' then 'plastic' else 'main' end,coalesce(nullif(v->>'unit',''),'count') from jsonb_array_elements(p_rows) v;
 return jsonb_build_object('rows',n,'errors','[]'::jsonb,'inserted',n);
end $$;
-- Stage 2: reuse existing authoritative movement RPC; savepoints validate preview and roll back.
create function public.warehouse_v42_import_moves(p_rows jsonb,p_preview boolean default true,p_opening_only boolean default false) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare r jsonb; n int:=0; errors jsonb:='[]'; c text; st text; typ text; q numeric; dt date; req uuid; ref text; dep text; sh text; sup text; po text;
begin
 if coalesce(public.my_warehouse_access()->>'role','')<>'admin' then raise exception 'NOT_AUTHORIZED';end if;
 if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 500 then raise exception 'INVALID_ROW_COUNT';end if;
 -- This nested transaction rolls back all simulated writes, or all writes on any error.
 begin
 for r in select value from jsonb_array_elements(p_rows) loop
 n:=n+1;
 begin
 c:=trim(coalesce(r->>'code',''));st:=r->>'store';typ:=r->>'type';ref:=trim(coalesce(r->>'reference',''));
 if c='' or length(c)>60 or st is null or st not in ('main','plastic') or typ is null or typ not in ('in','out','opening') or (p_opening_only and typ<>'opening') or ref='' or length(ref)>100 then raise exception 'INVALID_MOVEMENT';end if;
 if not public.warehouse_access(st,true) then raise exception 'NOT_AUTHORIZED';end if;
 q:=(r->>'quantity')::numeric;dt:=(r->>'date')::date;
 if q is null or q<=0 or q::text in ('NaN','Infinity','-Infinity') or q<>trunc(q,6) or dt is null then raise exception 'INVALID_QUANTITY_OR_DATE';end if;
 dep:=nullif(trim(r->>'department'),'');sh:=nullif(trim(r->>'shift'),'');sup:=nullif(trim(r->>'supplier'),'');po:=nullif(trim(r->>'po'),'');
 if typ='out' and (dep is null or dep not in ('التجميع الأولى','التشكيل الحرارى','المكابس','تجميع الوحدات','حقن الكابينه','حقن الباب','التجميع النهائى','التغليف')) then raise exception 'INVALID_DEPARTMENT';end if;
 if typ='in' and st='plastic' and (sh is null or sh not in ('صباحية','مسائية')) then raise exception 'INVALID_SHIFT';end if;
 if typ<>'out' and dep is not null then raise exception 'DEPARTMENT_NOT_APPLICABLE';end if;
 if not(typ='in' and st='plastic') and sh is not null then raise exception 'SHIFT_NOT_APPLICABLE';end if;
 if not exists(select 1 from public.warehouse_items i where i.code=c and i.store=st) then raise exception 'ITEM_NOT_IN_SELECTED_WAREHOUSE';end if;
 -- Existing RPC idempotency is per caller. Stable reference must be unique for each source transaction.
 req:=md5('REF-WMS-IMPORT:'||st||':'||ref)::uuid;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('REF-WMS-IMPORT:'||req::text,0));
 if exists(select 1 from public.warehouse_movements m where m.request_id=req and m.created_by is distinct from auth.uid()) then raise exception 'REFERENCE_ALREADY_USED';end if;
 perform public.record_warehouse_movement_v21(c,st,typ,q,dt,dep,sh,req,sup,po);
 exception when others then errors:=errors||jsonb_build_array(jsonb_build_object('row',n+1,'error',left(sqlerrm,180)));end;
 end loop;
 if p_preview is distinct from false or jsonb_array_length(errors)>0 then raise exception using errcode='P4242',message='IMPORT_ROLLBACK';end if;
 exception when sqlstate 'P4242' then null;
 end;
 return jsonb_build_object('rows',n,'errors',errors,'accepted',case when p_preview is false and jsonb_array_length(errors)=0 then n else 0 end);
end $$;
revoke all on function public.warehouse_v42_import_items(jsonb,boolean),public.warehouse_v42_import_moves(jsonb,boolean,boolean) from public,anon,authenticated;
grant execute on function public.warehouse_v42_import_items(jsonb,boolean),public.warehouse_v42_import_moves(jsonb,boolean,boolean) to authenticated;
commit;