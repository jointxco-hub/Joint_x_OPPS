-- SEC-01 isolated migration body. Apply only using approved migration tooling after target validation.
-- Do not run an unrestricted db push from this branch: migration ledgers diverge.
-- No production apply or manufacturing activation.
-- Recheck view identity and RLS before any DDL.
do $preflight$
begin
 if current_setting('server_version_num')::int<150000 then raise exception 'Postgres 15+ required';end if;
 if md5(pg_get_viewdef('public.inventory_variant_availability_v'::regclass,true))<>'458ed3f538869da8b4dc4a13d269560a' then raise exception 'Unexpected inventory availability definition';end if;
 if (select count(*) from pg_class where oid in ('public.inventory_variants'::regclass,'public.inventory_variant_reservations'::regclass) and relrowsecurity)<>2 then raise exception 'Underlying inventory RLS not enabled';end if;
 if not has_table_privilege('authenticated','public.inventory_variant_availability_v','SELECT') or not has_table_privilege('service_role','public.inventory_variant_availability_v','SELECT') then raise exception 'Expected read grant missing';end if;
end $preflight$;
 alter view public.inventory_variant_availability_v set (security_invoker=true);
 revoke all on public.inventory_variant_availability_v from anon,public;
 do $postflight$
 begin
 if not exists(select 1 from pg_class where oid='public.inventory_variant_availability_v'::regclass and 'security_invoker=true'=any(reloptions)) or has_table_privilege('anon','public.inventory_variant_availability_v','SELECT') or not has_table_privilege('authenticated','public.inventory_variant_availability_v','SELECT') or not has_table_privilege('service_role','public.inventory_variant_availability_v','SELECT') then raise exception 'Inventory view security postcondition failed';end if;
 if md5(pg_get_viewdef('public.inventory_variant_availability_v'::regclass,true))<>'458ed3f538869da8b4dc4a13d269560a' then raise exception 'Inventory availability math changed';end if;
 end $postflight$;
