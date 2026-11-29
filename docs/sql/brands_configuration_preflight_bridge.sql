-- Distinguish saved quantities from unresolved inventory in diagnostics.
do $patch$
declare d text; p text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.admin_get_brands_manufacturing_preflight(uuid)'::regprocedure) is distinct from '7678333fd6661d99b38378ba9d2c149b' then raise exception 'Preflight changed; review migration';end if;
 d:=pg_get_functiondef('public.admin_get_brands_manufacturing_preflight(uuid)'::regprocedure);
 p:=replace(d,$old$(9,'SIZE_COLOUR_SPLIT','blocked','Structured quantities and exact stock variants not yet captured')$old$,$new$(9,'SIZE_COLOUR_SPLIT',case when exists(select 1 from brands_private.manufacturing_configurations where request_id=r.id) then 'review' else 'blocked' end,case when exists(select 1 from brands_private.manufacturing_configurations where request_id=r.id) then 'Structured quantities saved; verify accepted scope and exact stock variants before release' else 'Structured quantities and exact stock variants not yet captured' end)$new$);
 if p=d then raise exception 'Preflight patch anchor missing';end if;execute p;
end $patch$;
