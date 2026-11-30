begin;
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

do $setup$
declare jt uuid; bt uuid; prod uuid; vid uuid; actor uuid; n bigint;
begin
 select id into jt from public.tenants where slug='joint-x' and status='active';
 select id into bt from public.tenants where slug='bravo-phd' and status='active';
 if jt is null or bt is null then raise exception 'Tenant fixture missing';end if;
 insert into public.inventory_products(tenant_id,internal_code,internal_name) values(bt,'BR-SEC-TEST','BR-SEC-TEST') returning id into prod;
 insert into public.inventory_variants(tenant_id,inventory_product_id,internal_sku,colour_name,size_name,on_hand_qty,balance_verified_at) values(bt,prod,'BR-SEC-TEST','Black','M',7,now()) returning id into vid;
 perform set_config('br.sec.variant',vid::text,true);perform set_config('br.sec.jt',jt::text,true);
 select count(*) into n from public.inventory_variants where tenant_id=jt;
 if n=0 then raise exception 'Inventory missing';end if;
 perform set_config('br.sec.count',n::text,true);
 select a.id into actor from auth.users a join public.users u on u.auth_user_id=a.id and u.is_active and u.role='admin' join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=jt and m.status='active' where a.email_confirmed_at is not null limit 1;
 if actor is null then raise exception 'Admin missing';end if;perform set_config('br.sec.admin',actor::text,true);
 select a.id into actor from auth.users a join public.users u on u.auth_user_id=a.id and u.is_active and u.role='staff' join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=jt and m.status='active' where a.email_confirmed_at is not null and not exists(select 1 from public.tenant_memberships m2 where m2.auth_user_id=a.id and m2.tenant_id=bt and m2.status='active') limit 1;
 if actor is null then raise exception 'Staff missing';end if;perform set_config('br.sec.staff',actor::text,true);
 select a.id into actor from public.clients c join auth.users a on a.id=c.xlab_auth_user_id where c.tenant_id=jt and not exists(select 1 from public.users u where u.auth_user_id=a.id and coalesce(u.is_active,true)) limit 1;
 if actor is null then raise exception 'Customer missing';end if;perform set_config('br.sec.customer',actor::text,true);
 select a.id into actor from auth.users a where not exists(select 1 from public.tenant_memberships m where m.auth_user_id=a.id and m.status='active') and not exists(select 1 from public.users u where u.auth_user_id=a.id and coalesce(u.is_active,true)) limit 1;
 if actor is null then raise exception 'Nonmember missing';end if;perform set_config('br.sec.nonmember',actor::text,true);
end $setup$;
set local role anon;
do $anon$begin begin perform count(*) from public.inventory_variant_availability_v;raise exception 'Anonymous read allowed';exception when insufficient_privilege then null;end;end $anon$;
reset role;
set local role authenticated;
do $roles$
declare k text; n bigint;
begin
 foreach k in array array['admin','staff','customer','nonmember'] loop
  perform set_config('request.jwt.claim.sub',current_setting('br.sec.'||k),true);
  select count(*) into n from public.inventory_variant_availability_v where tenant_id=current_setting('br.sec.jt')::uuid;
  if k in ('admin','staff') and n<>current_setting('br.sec.count')::bigint then raise exception 'Authorized role % count %',k,n;end if;
  if k in ('customer','nonmember') and n<>0 then raise exception 'Unauthorized role % count %',k,n;end if;
  if k<>'admin' and exists(select 1 from public.inventory_variant_availability_v where inventory_variant_id=current_setting('br.sec.variant')::uuid) then raise exception 'Cross tenant visible %',k;end if;
 end loop;
end $roles$;
reset role;
set local role service_role;
do $service$begin if not exists(select 1 from public.inventory_variant_availability_v where inventory_variant_id=current_setting('br.sec.variant')::uuid and on_hand_qty=7) then raise exception 'Service read missing';end if;end $service$;
reset role;
select 'PASS: anon, customer and nonmember denied; admin/staff retained; cross-tenant sentinel hidden from nonadmin; service read retained' as result;
rollback;