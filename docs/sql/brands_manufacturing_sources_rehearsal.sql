begin;
-- BRANDS-22D2B direct manufacturing sources; no commercial writes.
alter table brands_private.manufacturing_requests alter column draft_revision drop not null;
alter table brands_private.manufacturing_requests add column source_kind text not null default 'brand_draft', add column source_ref uuid;
alter table brands_private.manufacturing_requests add constraint brands_manufacturing_source_check check (
 (source_kind='brand_draft' and draft_revision is not null and source_ref is null) or
 (source_kind in ('catalogue','saved') and draft_revision is null and source_ref is not null) or
 (source_kind='custom' and draft_revision is null and source_ref is null));
create function public.get_my_brands_manufacturing_sources()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare c uuid; t uuid;
begin
 c:=brands_private.verified_workspace_client();select tenant_id into t from public.clients where id=c;
 return jsonb_build_object(
 'catalogue',coalesce((select jsonb_agg(to_jsonb(q) order by q.name,q.id) from (select id,name,category,gsm,fit,material,available_sizes,available_colors,unavailable_sizes,unavailable_colors,updated_at from public.xlab_products where is_active is true and show_in_xlab_shop is true order by name,id limit 500) q),'[]'::jsonb),
 'saved',coalesce((select jsonb_agg(to_jsonb(q) order by q.client_facing_name,q.id) from (select id,client_facing_name,status,available_variants,garment_material,garment_gsm,garment_color,print_method,placement,updated_at from public.client_products where client_id=c and tenant_id=t and visible_in_account and status in ('ready_for_client_review','client_changes_requested','client_approved','ready_to_order','active') order by client_facing_name,id limit 200) q),'[]'::jsonb),
 'prints',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name,id) from public.xlab_print_options where is_active is true),'[]'::jsonb),
 'addons',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name,id) from public.xlab_addons where is_active is true),'[]'::jsonb));
end $$;
create function public.submit_my_brands_direct_manufacturing_request(p_kind text,p_source_ref uuid,p_source_updated_at timestamptz,p_request_key uuid,p_quantity integer,p_deadline date,p_name text,p_notes text,p_print_ids uuid[],p_addon_ids uuid[])
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare c uuid; t uuid; prior brands_private.manufacturing_requests; cp public.client_products; cat public.xlab_products; snap jsonb; rid uuid; req jsonb; bn text;
begin
 c:=brands_private.verified_workspace_client();select tenant_id into t from public.clients where id=c;
 if p_kind is null or p_kind not in ('catalogue','saved','custom') or p_request_key is null or p_quantity is null or p_quantity not between 1 and 10000 or p_name is null or char_length(p_name)>100 or p_notes is null or char_length(p_notes)>1000 or (p_deadline is not null and (p_deadline<current_date or p_deadline>current_date+730)) or p_print_ids is null or p_addon_ids is null or cardinality(p_print_ids)>30 or cardinality(p_addon_ids)>30 then raise exception 'Invalid enquiry' using errcode='22023';end if;
 if (p_kind='custom' and (p_source_ref is not null or p_source_updated_at is not null or char_length(btrim(p_name))=0 or char_length(btrim(p_notes))<10)) or (p_kind<>'custom' and (p_source_ref is null or p_source_updated_at is null or btrim(p_name)<>'')) or (p_kind<>'catalogue' and (cardinality(p_print_ids)>0 or cardinality(p_addon_ids)>0)) then raise exception 'Invalid source selection' using errcode='22023';end if;
 req:=jsonb_build_object('source_updated_at',p_source_updated_at,'name',btrim(p_name),'print_ids',to_jsonb(p_print_ids),'addon_ids',to_jsonb(p_addon_ids));
 perform pg_advisory_xact_lock(hashtextextended('brands_manufacturing:'||c::text,0));
 select * into prior from brands_private.manufacturing_requests where client_id=c and request_key=p_request_key;
 if found then
 if prior.source_kind is distinct from p_kind or prior.source_ref is distinct from p_source_ref or prior.quantity is distinct from p_quantity or prior.deadline is distinct from p_deadline or prior.notes is distinct from btrim(p_notes) or prior.snapshot->'request_selection' is distinct from req then raise exception 'Request key already used' using errcode='22023';end if;
 return jsonb_build_object('id',prior.id,'status',prior.status);end if;
 select brand_name into bn from brands_private.workspace_drafts where client_id=c;
 if p_kind='saved' then
 select * into cp from public.client_products where id=p_source_ref and client_id=c and tenant_id=t and visible_in_account and status in ('ready_for_client_review','client_changes_requested','client_approved','ready_to_order','active') for share;
 if not found then raise exception 'Saved product unavailable' using errcode='42501';end if;
 if cp.updated_at is distinct from p_source_updated_at then raise exception 'Reload product' using errcode='40001';end if;
 snap:=jsonb_build_object('product_name',cp.client_facing_name,'saved_product_id',cp.id,'saved_product_revision',cp.revision,'saved_product_status',cp.status,'available_variants',cp.available_variants,'manufacturing',jsonb_build_object('garmentMaterial',cp.garment_material,'garmentGsm',cp.garment_gsm,'garmentColor',cp.garment_color,'printMethod',cp.print_method,'placement',cp.placement,'printSize',cp.print_size,'printLocations',cp.print_locations));
 elsif p_kind='catalogue' then
 select * into cat from public.xlab_products where id=p_source_ref and is_active is true and show_in_xlab_shop is true for share;
 if not found then raise exception 'Catalogue product unavailable' using errcode='22023';end if;
 if cat.updated_at is distinct from p_source_updated_at then raise exception 'Reload catalogue' using errcode='40001';end if;
 if exists(select 1 from unnest(p_print_ids) x where not exists(select 1 from public.xlab_print_options o where o.id=x and o.is_active is true)) or exists(select 1 from unnest(p_addon_ids) x where not exists(select 1 from public.xlab_addons o where o.id=x and o.is_active is true)) then raise exception 'Catalogue option unavailable' using errcode='22023';end if;
 snap:=jsonb_build_object('product_name',cat.name,'available_sizes',cat.available_sizes,'available_colors',cat.available_colors,'unavailable_sizes',cat.unavailable_sizes,'unavailable_colors',cat.unavailable_colors,'manufacturing',jsonb_build_object('blankId',cat.id,'garmentMaterial',cat.material,'garmentGsm',cat.gsm,'fit',cat.fit,'printIds',p_print_ids,'addonIds',p_addon_ids,'printNames',coalesce((select jsonb_agg(name order by name) from public.xlab_print_options where id=any(p_print_ids)),'[]'::jsonb),'addonNames',coalesce((select jsonb_agg(name order by name) from public.xlab_addons where id=any(p_addon_ids)),'[]'::jsonb)));
 else snap:=jsonb_build_object('product_name',btrim(p_name),'manufacturing',jsonb_build_object('notes',btrim(p_notes)));end if;
 if (select count(*) from brands_private.manufacturing_requests where client_id=c and status<>'closed')>=10 or (select count(*) from brands_private.manufacturing_requests where client_id=c and created_at>now()-interval '24 hours')>=20 then raise exception 'Enquiry limit reached' using errcode='22023';end if;
 insert into brands_private.manufacturing_requests(client_id,draft_revision,product_key,request_key,quantity,deadline,notes,snapshot,source_kind,source_ref)
 values(c,null,coalesce(p_source_ref::text,'custom'),p_request_key,p_quantity,p_deadline,btrim(p_notes),snap||jsonb_build_object('brand_name',bn,'source_kind',p_kind,'request_selection',req),p_kind,p_source_ref) returning id into rid;
 return jsonb_build_object('id',rid,'status','new');
end $$;
revoke all on function public.get_my_brands_manufacturing_sources(),public.submit_my_brands_direct_manufacturing_request(text,uuid,timestamptz,uuid,integer,date,text,text,uuid[],uuid[]) from public,anon,authenticated;
grant execute on function public.get_my_brands_manufacturing_sources(),public.submit_my_brands_direct_manufacturing_request(text,uuid,timestamptz,uuid,integer,date,text,text,uuid[],uuid[]) to authenticated;

do $fixture$
declare u uuid; u2 uuid; c uuid; c2 uuid; t uuid; a uuid; b uuid; cat uuid; hidden uuid;
begin
 select cl.xlab_auth_user_id,cl.id,cl.tenant_id into u,c,t from public.clients cl join public.tenants jt on jt.id=cl.tenant_id and jt.slug='joint-x' join auth.users au on au.id=cl.xlab_auth_user_id where cl.portal_enabled and au.email_confirmed_at is not null and not coalesce(au.is_anonymous,false) and not exists(select 1 from public.users x where x.auth_user_id=au.id and x.is_active is true) limit 1;
 select cl.xlab_auth_user_id,cl.id into u2,c2 from public.clients cl join auth.users au on au.id=cl.xlab_auth_user_id where cl.tenant_id=t and cl.portal_enabled and cl.xlab_auth_user_id<>u and au.email_confirmed_at is not null limit 1;
 if u is null or u2 is null then raise exception 'fixtures unavailable';end if;
 insert into public.client_products(client_id,tenant_id,client_facing_name,status,visible_in_account) values(c,t,'Rehearsal saved','client_approved',true) returning id into a;
 insert into public.client_products(client_id,tenant_id,client_facing_name,status,visible_in_account) values(c2,t,'Rehearsal foreign','client_approved',true) returning id into b;
 insert into public.xlab_products(name,category,is_active,show_in_xlab_shop) values('Rehearsal catalogue','t-shirts',true,true) returning id into cat;
 insert into public.xlab_products(name,category,is_active,show_in_xlab_shop) values('Rehearsal hidden','t-shirts',true,false) returning id into hidden;
 perform set_config('brands.test.own',a::text,true);perform set_config('brands.test.foreign',b::text,true);perform set_config('brands.test.cat',cat::text,true);perform set_config('brands.test.hidden',hidden::text,true);perform set_config('request.jwt.claim.sub',u::text,true);
end $fixture$;
set local role authenticated;
do $test$
declare s jsonb; d jsonb; stamp timestamptz; k uuid:=gen_random_uuid(); a uuid:=current_setting('brands.test.own')::uuid; b uuid:=current_setting('brands.test.foreign')::uuid; cat uuid:=current_setting('brands.test.cat')::uuid; hidden uuid:=current_setting('brands.test.hidden')::uuid;
begin
 s:=public.get_my_brands_manufacturing_sources();
 if exists(select 1 from jsonb_array_elements(s->'saved') x where x->>'id'=b::text) then raise exception 'foreign saved listing';end if;
 if exists(select 1 from jsonb_array_elements(s->'catalogue') x where x->>'id'=hidden::text) then raise exception 'hidden catalogue listing';end if;
 select (x->>'updated_at')::timestamptz into stamp from jsonb_array_elements(s->'saved') x where x->>'id'=a::text;
 if stamp is null then raise exception 'own saved listing';end if;
 begin perform public.submit_my_brands_direct_manufacturing_request('saved',b,stamp,k,10,null,'','',array[]::uuid[],array[]::uuid[]);raise exception 'foreign accepted';exception when insufficient_privilege then null;end;
 begin perform public.submit_my_brands_direct_manufacturing_request('saved',a,stamp-interval '1 day',k,10,null,'','',array[]::uuid[],array[]::uuid[]);raise exception 'stale accepted';exception when serialization_failure then null;end;
 d:=public.submit_my_brands_direct_manufacturing_request('saved',a,stamp,k,10,null,'','',array[]::uuid[],array[]::uuid[]);
 if public.submit_my_brands_direct_manufacturing_request('saved',a,stamp,k,10,null,'','',array[]::uuid[],array[]::uuid[])->>'id'<>d->>'id' then raise exception 'replay';end if;
 begin perform public.submit_my_brands_direct_manufacturing_request('saved',a,stamp,k,11,null,'','',array[]::uuid[],array[]::uuid[]);raise exception 'key mismatch accepted';exception when invalid_parameter_value then null;end;
 select (x->>'updated_at')::timestamptz into stamp from jsonb_array_elements(s->'catalogue') x where x->>'id'=cat::text;
 if stamp is null then raise exception 'catalogue missing';end if;
 begin perform public.submit_my_brands_direct_manufacturing_request('catalogue',hidden,stamp,gen_random_uuid(),5,null,'','',array[]::uuid[],array[]::uuid[]);raise exception 'hidden accepted';exception when invalid_parameter_value then null;end;
 begin perform public.submit_my_brands_direct_manufacturing_request('catalogue',cat,stamp,gen_random_uuid(),5,null,'','',array[gen_random_uuid()],array[]::uuid[]);raise exception 'invalid option accepted';exception when invalid_parameter_value then null;end;
 perform public.submit_my_brands_direct_manufacturing_request('catalogue',cat,stamp,gen_random_uuid(),5,null,'','Black tees',array[]::uuid[],array[]::uuid[]);
 perform public.submit_my_brands_direct_manufacturing_request('custom',null,null,gen_random_uuid(),2,null,'Custom hoodie','Heavyweight custom fit',array[]::uuid[],array[]::uuid[]);
 d:=public.get_my_brands_manufacturing_requests();
 if not exists(select 1 from jsonb_array_elements(d) x where x->'snapshot'->>'source_kind'='saved' and x->'snapshot'->>'saved_product_id'=a::text) or not exists(select 1 from jsonb_array_elements(d) x where x->'snapshot'->>'source_kind'='catalogue') or not exists(select 1 from jsonb_array_elements(d) x where x->'snapshot'->>'source_kind'='custom') then raise exception 'missing sources';end if;
end $test$;
reset role;
set local role anon;
do $anon$ begin begin perform public.get_my_brands_manufacturing_sources();raise exception 'anon accepted';exception when insufficient_privilege then null;end;end $anon$;
reset role;
select 'PASS: catalogue, saved product and custom enquiries, ownership, hidden catalogue exclusion, stale revision, invalid option rejection, replay protection, anonymous denied' result;rollback;