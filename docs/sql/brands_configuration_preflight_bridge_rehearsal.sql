begin;
-- Distinguish saved quantities from unresolved inventory in diagnostics.
do $patch$
declare d text; p text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.admin_get_brands_manufacturing_preflight(uuid)'::regprocedure) is distinct from '7678333fd6661d99b38378ba9d2c149b' then raise exception 'Preflight changed; review migration';end if;
 d:=pg_get_functiondef('public.admin_get_brands_manufacturing_preflight(uuid)'::regprocedure);
 p:=replace(d,$old$(9,'SIZE_COLOUR_SPLIT','blocked','Structured quantities and exact stock variants not yet captured')$old$,$new$(9,'SIZE_COLOUR_SPLIT',case when exists(select 1 from brands_private.manufacturing_configurations where request_id=r.id) then 'review' else 'blocked' end,case when exists(select 1 from brands_private.manufacturing_configurations where request_id=r.id) then 'Structured quantities saved; verify accepted scope and exact stock variants before release' else 'Structured quantities and exact stock variants not yet captured' end)$new$);
 if p=d then raise exception 'Preflight patch anchor missing';end if;execute p;
end $patch$;

do $fixture$
declare u uuid; c uuid; t uuid; staff uuid; rid uuid; stamp timestamptz;
begin
 select cl.xlab_auth_user_id,cl.id,cl.tenant_id into u,c,t from public.clients cl join public.tenants jt on jt.id=cl.tenant_id and jt.slug='joint-x' join auth.users a on a.id=cl.xlab_auth_user_id where cl.portal_enabled and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and not exists(select 1 from public.users x where x.auth_user_id=a.id and x.is_active is true) limit 1;
 select a.id into staff from auth.users a join public.users x on x.auth_user_id=a.id and x.is_active and x.role in ('admin','manager','finance_admin','finance') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) limit 1;
 if u is null or staff is null then raise exception 'fixtures unavailable';end if;
 insert into brands_private.manufacturing_requests(client_id,product_key,request_key,quantity,notes,snapshot,status,source_kind) values(c,'custom',gen_random_uuid(),10,'fixture',jsonb_build_object('product_name','Quote rehearsal','source_kind','custom'),'reviewing','custom') returning id,updated_at into rid,stamp;
 perform set_config('brands.test.customer',u::text,true);perform set_config('brands.test.rid',rid::text,true);perform set_config('brands.test.stamp',stamp::text,true);perform set_config('brands.test.staff',staff::text,true);perform set_config('request.jwt.claim.sub',u::text,true);
end $fixture$;

set local role authenticated;
do $test$
declare rid uuid:=current_setting('brands.test.rid')::uuid; stamp timestamptz:=current_setting('brands.test.stamp')::timestamptz; d jsonb; rows jsonb:='[{"size":"M","colour":"Black","quantity":4},{"size":"L","colour":"Black","quantity":6}]';
begin
 begin perform public.admin_save_brands_manufacturing_configuration(rid,0,'custom',rows,'Custom fabric and fit');raise exception 'merchant write';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 begin perform public.admin_save_brands_manufacturing_configuration(rid,0,'blank_only',rows,'');raise exception 'custom blank accepted';exception when invalid_parameter_value then null;end;
 begin perform public.admin_save_brands_manufacturing_configuration(rid,0,'custom','[{"size":"M","colour":"Black","quantity":9}]','Custom fabric and fit');raise exception 'sum accepted';exception when invalid_parameter_value then null;end;
 begin perform public.admin_save_brands_manufacturing_configuration(rid,0,'custom','[{"size":"M","colour":"Black","quantity":5},{"size":"m","colour":"black","quantity":5}]','Custom fabric and fit');raise exception 'duplicate accepted';exception when invalid_parameter_value then null;end;
 d:=public.admin_save_brands_manufacturing_configuration(rid,0,'custom',rows,'Custom fabric and fit');
 if d->>'revision'<>'1' or d->'quantities'<>rows or d->>'release_enabled'<>'false' then raise exception 'save failed';end if;
 begin perform public.admin_save_brands_manufacturing_configuration(rid,0,'custom',rows,'Custom fabric and fit');raise exception 'stale accepted';exception when serialization_failure then null;end;
 d:=public.admin_save_brands_manufacturing_configuration(rid,1,'custom',rows,'Revised custom fit');
 if d->>'revision'<>'2' then raise exception 'revision';end if;
 d:=public.admin_get_brands_manufacturing_preflight(rid);
 if d->>'release_enabled'<>'false' or not exists(select 1 from jsonb_array_elements(d->'checks') x where x->>'code'='SIZE_COLOUR_SPLIT' and x->>'status'='review') then raise exception 'preflight config review missing';end if;
 perform public.admin_create_brands_manufacturing_quote(rid,stamp,12000,14900,0,0,0,current_date+14,'Fixture only');
 if public.admin_get_brands_manufacturing_configuration(rid)->>'locked'<>'true' then raise exception 'not locked';end if;
 begin perform public.admin_save_brands_manufacturing_configuration(rid,2,'custom',rows,'Changed after quote');raise exception 'quoted changed';exception when serialization_failure then null;end;
end $test$;
reset role;
do $blank_fixture$
declare cat uuid; stamp timestamptz; c uuid; rid uuid; decorated uuid;
begin
 select client_id into c from brands_private.manufacturing_requests where id=current_setting('brands.test.rid')::uuid;
 insert into public.xlab_products(name,category,is_active,show_in_xlab_shop) values('Configuration rehearsal blank','t-shirts',true,true) returning id,updated_at into cat,stamp;
 insert into brands_private.manufacturing_requests(client_id,product_key,request_key,quantity,notes,snapshot,status,source_kind,source_ref)
 values(c,cat::text,gen_random_uuid(),10,'fixture',jsonb_build_object('product_name','Fixture blank','manufacturing',jsonb_build_object('printIds','[]'::jsonb,'addonIds','[]'::jsonb),'request_selection',jsonb_build_object('source_updated_at',stamp)),'reviewing','catalogue',cat) returning id into rid;
 insert into brands_private.manufacturing_requests(client_id,product_key,request_key,quantity,notes,snapshot,status,source_kind,source_ref)
 values(c,cat::text,gen_random_uuid(),10,'fixture',jsonb_build_object('product_name','Fixture decorated','manufacturing',jsonb_build_object('printIds',jsonb_build_array(gen_random_uuid()),'addonIds','[]'::jsonb),'request_selection',jsonb_build_object('source_updated_at',stamp)),'reviewing','catalogue',cat) returning id into decorated;
 perform set_config('brands.test.blank',rid::text,true);perform set_config('brands.test.decorated',decorated::text,true);
end $blank_fixture$;
set local role authenticated;
do $blank$
declare d jsonb; rows jsonb:='[{"size":"M","colour":"Black","quantity":10}]';
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_save_brands_manufacturing_configuration(current_setting('brands.test.blank')::uuid,0,'blank_only',rows,'');
 if d->>'scope'<>'blank_only' or d->>'inventory_resolved'<>'false' or d->>'release_enabled'<>'false' then raise exception 'blank configuration';end if;
 begin perform public.admin_save_brands_manufacturing_configuration(current_setting('brands.test.decorated')::uuid,0,'blank_only',rows,'');raise exception 'decorated blank accepted';exception when invalid_parameter_value then null;end;
end $blank$;
reset role;
set local role anon;
do $anon$ begin begin perform public.admin_get_brands_manufacturing_configuration(null);raise exception 'anon read';exception when insufficient_privilege then null;end;end $anon$;
reset role;
select 'PASS: scope validation, exact quantities, staff isolation, stale revision, quote lock, genuine blank accepted without artwork, decorated blank rejected, no release' result;rollback;