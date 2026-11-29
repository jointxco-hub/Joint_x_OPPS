begin;
-- BRANDS-22D3D4A: staff-confirmed variant mapping and initial quote binding; no inventory movement.
create table brands_private.manufacturing_variant_maps(
 request_id uuid not null, configuration_revision integer not null, mapping_revision integer not null check(mapping_revision>0),
 inventory_product_id uuid not null references public.inventory_products(id) on delete restrict,
 mapping jsonb not null check(jsonb_typeof(mapping)='array'), justification text not null check(char_length(justification) between 10 and 1000),
 created_by uuid references auth.users(id) on delete set null, created_at timestamptz not null default now(),
 primary key(request_id,configuration_revision,mapping_revision),
 foreign key(request_id,configuration_revision) references brands_private.manufacturing_configurations(request_id,revision) on delete restrict
);
alter table brands_private.manufacturing_variant_maps enable row level security;
revoke all on brands_private.manufacturing_variant_maps from public,anon,authenticated,service_role;
create table brands_private.manufacturing_quote_config_bindings(
 request_id uuid primary key references brands_private.manufacturing_quote_links(request_id) on delete restrict,
 quote_revision_id uuid not null references public.opps_quote_revisions(id) on delete restrict,
 configuration_revision integer not null, mapping_revision integer,
 created_at timestamptz not null default now(),
 foreign key(request_id,configuration_revision) references brands_private.manufacturing_configurations(request_id,revision) on delete restrict,
 foreign key(request_id,configuration_revision,mapping_revision) references brands_private.manufacturing_variant_maps(request_id,configuration_revision,mapping_revision) on delete restrict
);
alter table brands_private.manufacturing_quote_config_bindings enable row level security;
revoke all on brands_private.manufacturing_quote_config_bindings from public,anon,authenticated,service_role;
create function public.admin_get_brands_inventory_mapping(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; t uuid; d brands_private.manufacturing_configurations; m brands_private.manufacturing_variant_maps; b brands_private.manufacturing_quote_config_bindings; q public.opps_quotes; candidates jsonb; current_map boolean:=false;
begin
 perform brands_private.require_preparation_reviewer();
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients c on c.id=mr.client_id join public.tenants jt on jt.id=c.tenant_id and jt.slug='joint-x' and jt.status='active' where mr.id=p_request_id and public.can_access_tenant(jt.id);
 if not found then raise exception 'Enquiry unavailable' using errcode='42501';end if;
 select tenant_id into t from public.clients where id=r.client_id;
 select * into d from brands_private.manufacturing_configurations where request_id=r.id order by revision desc limit 1;
 select * into m from brands_private.manufacturing_variant_maps where request_id=r.id and configuration_revision=d.revision order by mapping_revision desc limit 1;
 select * into b from brands_private.manufacturing_quote_config_bindings where request_id=r.id;
 select oq.* into q from brands_private.manufacturing_quote_links l join public.opps_quotes oq on oq.id=l.quote_id and oq.tenant_id=t and oq.customer_id=r.client_id where l.request_id=r.id;
 if m.request_id is not null then
 current_map:=not exists(select 1 from jsonb_array_elements(m.mapping) x where not exists(select 1 from public.inventory_variants iv join public.inventory_products ip on ip.id=iv.inventory_product_id and ip.tenant_id=iv.tenant_id where iv.id=(x->>'variant_id')::uuid and iv.tenant_id=t and ip.id=m.inventory_product_id and ip.is_active and iv.is_active and iv.version=(x->>'variant_version')::integer and ip.version=(x->>'product_version')::integer and lower(btrim(iv.size_name))=lower(x->>'inventory_size_name') and lower(btrim(iv.colour_name))=lower(x->>'inventory_colour_name') and iv.internal_sku=x->>'sku'));
 end if;
 select coalesce(jsonb_agg(to_jsonb(z) order by z.product_name,z.size_name,z.colour_name,z.id),'[]'::jsonb) into candidates from (
 select iv.id,ip.id inventory_product_id,ip.internal_name product_name,iv.internal_sku sku,iv.size_name,iv.size_code,iv.colour_name,iv.colour_code
 from public.inventory_variants iv join public.inventory_products ip on ip.id=iv.inventory_product_id and ip.tenant_id=iv.tenant_id
 where iv.tenant_id=t and iv.is_active and ip.is_active and (r.source_kind<>'saved' or exists(select 1 from public.product_components pc join public.client_products cp on cp.id=pc.client_product_id and cp.tenant_id=pc.tenant_id where cp.id=r.source_ref and cp.client_id=r.client_id and cp.tenant_id=t and pc.is_active and pc.component_type='blank_garment' and pc.inventory_product_id=ip.id))
 order by ip.internal_name,iv.id limit 500) z;
 return jsonb_build_object('configuration_revision',d.revision,'scope',d.scope,'quantities',coalesce(d.quantities,'[]'::jsonb),'mapping_revision',coalesce(m.mapping_revision,0),'mapping',coalesce(m.mapping,'[]'::jsonb),'inventory_product_id',m.inventory_product_id,'justification',coalesce(m.justification,''),'candidates',candidates,'mapping_current',current_map,'locked',r.status<>'reviewing' or q.id is not null,'binding',case when b.request_id is not null then jsonb_build_object('configuration_revision',b.configuration_revision,'mapping_revision',b.mapping_revision,'quote_revision_id',b.quote_revision_id,'accepted_revision_matches',coalesce(q.accepted_revision_id=b.quote_revision_id,false),'current_revision_matches',coalesce(q.current_revision_id=b.quote_revision_id,false)) end,'release_enabled',false);
end $$;
create function public.admin_save_brands_inventory_mapping(p_request_id uuid,p_configuration_revision integer,p_expected_mapping_revision integer,p_inventory_product_id uuid,p_variant_ids uuid[],p_justification text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; d brands_private.manufacturing_configurations; ip public.inventory_products; iv public.inventory_variants; t uuid; n integer; e jsonb; clean jsonb:='[]'; idx integer:=0; base_count integer;
begin
 perform brands_private.require_preparation_reviewer();
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients c on c.id=mr.client_id join public.tenants jt on jt.id=c.tenant_id and jt.slug='joint-x' and jt.status='active' where mr.id=p_request_id and public.can_access_tenant(jt.id) for update of mr;
 if not found then raise exception 'Enquiry unavailable' using errcode='42501';end if;
 select tenant_id into t from public.clients where id=r.client_id;
 if r.status<>'reviewing' or exists(select 1 from brands_private.manufacturing_quote_links where request_id=r.id) then raise exception 'Mapping locked after quotation' using errcode='40001';end if;
 select * into d from brands_private.manufacturing_configurations where request_id=r.id order by revision desc limit 1;
 if d.revision is null or d.revision is distinct from p_configuration_revision then raise exception 'Reload configuration' using errcode='40001';end if;
 if d.scope not in ('blank_only','garment_and_print','garment_and_embroidery','saved_configuration') or r.source_kind not in ('catalogue','saved') then raise exception 'This route requires separate production review' using errcode='22023';end if;
 select coalesce(max(mapping_revision),0) into n from brands_private.manufacturing_variant_maps where request_id=r.id and configuration_revision=d.revision;
 if n is distinct from p_expected_mapping_revision then raise exception 'Mapping changed; reload' using errcode='40001';end if;
 if n>=50 or p_justification is null or char_length(btrim(p_justification)) not between 10 and 1000 or p_variant_ids is null or array_ndims(p_variant_ids) is distinct from 1 or array_lower(p_variant_ids,1)<>1 or cardinality(p_variant_ids)<>jsonb_array_length(d.quantities) then raise exception 'Invalid variant selection or confirmation' using errcode='22023';end if;
 select * into ip from public.inventory_products where id=p_inventory_product_id and tenant_id=t and is_active for share;
 if not found then raise exception 'Inventory product unavailable' using errcode='42501';end if;
 if r.source_kind='catalogue' and not exists(select 1 from public.xlab_products where id=r.source_ref and is_active and show_in_xlab_shop and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz) then raise exception 'Catalogue changed' using errcode='40001';end if;
 if r.source_kind='saved' then
 if not exists(select 1 from public.client_products where id=r.source_ref and client_id=r.client_id and tenant_id=t and visible_in_account and status in ('client_approved','ready_to_order','active') and revision=(r.snapshot->>'saved_product_revision')::integer and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz) then raise exception 'Saved product changed' using errcode='40001';end if;
 select count(*) into base_count from public.product_components where client_product_id=r.source_ref and tenant_id=t and is_active and component_type='blank_garment';
 if base_count<>1 or not exists(select 1 from public.product_components where client_product_id=r.source_ref and tenant_id=t and is_active and component_type='blank_garment' and inventory_product_id=ip.id and fixed_inventory_variant_id is null and garment_variant_id is null and treatment_id is null and quantity_per_unit=1) then raise exception 'Saved base needs manual component review' using errcode='22023';end if;
 end if;
 for e in select value from jsonb_array_elements(d.quantities) loop
 idx:=idx+1;
 select * into iv from public.inventory_variants where id=p_variant_ids[idx] and inventory_product_id=ip.id and tenant_id=t and is_active for share;
 if not found or not (lower(btrim(e->>'size'))=lower(btrim(iv.size_name)) or lower(btrim(e->>'size'))=lower(btrim(coalesce(iv.size_code,'')))) or not (lower(btrim(e->>'colour'))=lower(btrim(iv.colour_name)) or lower(btrim(e->>'colour'))=lower(btrim(coalesce(iv.colour_code,'')))) or exists(select 1 from jsonb_array_elements(clean) x where x->>'variant_id'=iv.id::text) then raise exception 'Exact size and colour variant required' using errcode='22023';end if;
 clean:=clean||jsonb_build_array(e||jsonb_build_object('variant_id',iv.id,'variant_version',iv.version,'product_version',ip.version,'sku',iv.internal_sku,'inventory_size_name',btrim(iv.size_name),'inventory_colour_name',btrim(iv.colour_name)));
 end loop;
 insert into brands_private.manufacturing_variant_maps(request_id,configuration_revision,mapping_revision,inventory_product_id,mapping,justification,created_by) values(r.id,d.revision,n+1,ip.id,clean,btrim(p_justification),auth.uid());
 return public.admin_get_brands_inventory_mapping(r.id);
end $$;
create function brands_private.bind_manufacturing_quote_configuration()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare d brands_private.manufacturing_configurations; m integer;
begin
 select * into d from brands_private.manufacturing_configurations where request_id=new.request_id order by revision desc limit 1;
 if d.revision is null then return new;end if;
 select max(mapping_revision) into m from brands_private.manufacturing_variant_maps where request_id=new.request_id and configuration_revision=d.revision;
 insert into brands_private.manufacturing_quote_config_bindings(request_id,quote_revision_id,configuration_revision,mapping_revision) values(new.request_id,new.initial_revision_id,d.revision,m);
 return new;
end $$;
create trigger brands_bind_quote_configuration after insert on brands_private.manufacturing_quote_links for each row execute function brands_private.bind_manufacturing_quote_configuration();
revoke all on function brands_private.bind_manufacturing_quote_configuration() from public,anon,authenticated;
revoke all on function public.admin_get_brands_inventory_mapping(uuid),public.admin_save_brands_inventory_mapping(uuid,integer,integer,uuid,uuid[],text) from public,anon,authenticated;
grant execute on function public.admin_get_brands_inventory_mapping(uuid),public.admin_save_brands_inventory_mapping(uuid,integer,integer,uuid,uuid[],text) to authenticated;

-- Include the quoted scope and quantities in the customer-visible canonical product line.
do $patch$
declare d text;p text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.admin_create_brands_manufacturing_quote(uuid,timestamptz,integer,integer,integer,integer,integer,date,text)'::regprocedure) is distinct from '000c8d84468d64e46494ca2470dac89a' then raise exception 'Quote bridge changed; review';end if;
 d:=pg_get_functiondef('public.admin_create_brands_manufacturing_quote(uuid,timestamptz,integer,integer,integer,integer,integer,date,text)'::regprocedure);
 p:=replace(d,$old$'item_name',product_name,'quantity',r.quantity$old$,$new$'item_name',product_name,'item_description',(select 'Scope: '||replace(cfg.scope,'_',' ')||chr(10)||coalesce((select string_agg((x->>'size')||' / '||(x->>'colour')||': '||(x->>'quantity'),chr(10) order by ord) from jsonb_array_elements(cfg.quantities) with ordinality a(x,ord)),'') from brands_private.manufacturing_configurations cfg where cfg.request_id=r.id order by cfg.revision desc limit 1),'quantity',r.quantity$new$);
 if p=d then raise exception 'Quote description anchor missing';end if;execute p;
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


do $inventory_fixture$
declare c uuid;t uuid;cat uuid;stamp timestamptz;rid uuid;iv public.inventory_variants;
begin
 select client_id into c from brands_private.manufacturing_requests where id=current_setting('brands.test.rid')::uuid;
 select tenant_id into t from public.clients where id=c;
 select v.* into iv from public.inventory_variants v join public.inventory_products p on p.id=v.inventory_product_id and p.tenant_id=t and p.is_active where v.tenant_id=t and v.is_active limit 1;
 if iv.id is null then raise exception 'inventory fixture unavailable';end if;
 insert into public.xlab_products(name,category,is_active,show_in_xlab_shop) values('Mapping rehearsal blank','t-shirts',true,true) returning id,updated_at into cat,stamp;
 insert into brands_private.manufacturing_requests(client_id,product_key,request_key,quantity,notes,snapshot,status,source_kind,source_ref) values(c,cat::text,gen_random_uuid(),10,'fixture',jsonb_build_object('product_name','Mapping rehearsal','manufacturing',jsonb_build_object('printIds','[]'::jsonb,'addonIds','[]'::jsonb),'request_selection',jsonb_build_object('source_updated_at',stamp)),'reviewing','catalogue',cat) returning id,updated_at into rid,stamp;
 perform set_config('brands.test.map_rid',rid::text,true);perform set_config('brands.test.map_stamp',stamp::text,true);perform set_config('brands.test.iv',iv.id::text,true);perform set_config('brands.test.ip',iv.inventory_product_id::text,true);perform set_config('brands.test.rows',jsonb_build_array(jsonb_build_object('size',iv.size_name,'colour',iv.colour_name,'quantity',10))::text,true);
end $inventory_fixture$;
set local role authenticated;
do $test$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; stamp timestamptz:=current_setting('brands.test.map_stamp')::timestamptz; iv uuid:=current_setting('brands.test.iv')::uuid; ip uuid:=current_setting('brands.test.ip')::uuid; rows jsonb:=current_setting('brands.test.rows')::jsonb; d jsonb; q uuid;
begin
 begin perform public.admin_get_brands_inventory_mapping(rid);raise exception 'merchant read';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 perform public.admin_save_brands_manufacturing_configuration(rid,0,'blank_only',jsonb_build_array(jsonb_build_object('size','Unmatched fixture size','colour',rows->0->>'colour','quantity',10)),'');
 begin perform public.admin_save_brands_inventory_mapping(rid,1,0,ip,array[iv],'Reviewed product equivalence');raise exception 'size mismatch accepted';exception when invalid_parameter_value then null;end;
 perform public.admin_save_brands_manufacturing_configuration(rid,1,'blank_only',rows,'');
 begin perform public.admin_save_brands_inventory_mapping(rid,1,0,ip,array[iv],'Reviewed product equivalence');raise exception 'old config accepted';exception when serialization_failure then null;end;
 d:=public.admin_save_brands_inventory_mapping(rid,2,0,ip,array[iv],'Reviewed product equivalence');
 if d->>'mapping_current'<>'true' or d->>'mapping_revision'<>'1' or d->'mapping'->0->>'variant_id'<>iv::text then raise exception 'mapping failure %',d;end if;
 d:=public.admin_create_brands_manufacturing_quote(rid,stamp,12000,0,0,0,0,current_date+14,'Fixture');q:=(d->>'quote_id')::uuid;
 d:=public.admin_get_brands_inventory_mapping(rid);
 if d->'binding'->>'configuration_revision'<>'2' or d->'binding'->>'mapping_revision'<>'1' or d->>'locked'<>'true' then raise exception 'binding missing';end if;
 begin perform public.admin_save_brands_inventory_mapping(rid,2,1,ip,array[iv],'Reviewed product equivalence');raise exception 'quoted mapping changed';exception when serialization_failure then null;end;
 perform public.mark_quote_sent(q);
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 if not exists(select 1 from jsonb_array_elements(public.get_my_brands_manufacturing_quotes()) x where x->>'quote_id'=q::text and x->'document'->'items'->0->>'item_description' like 'Scope: blank only%') then raise exception 'customer scope missing';end if;
 perform public.respond_my_brands_manufacturing_quote(q,1,'accept','Fixture','');
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_brands_inventory_mapping(rid);
 if d->'binding'->>'accepted_revision_matches'<>'true' or d->>'release_enabled'<>'false' then raise exception 'accepted binding';end if;
end $test$;
reset role;
set local role anon;
do $anon$ begin begin perform public.admin_get_brands_inventory_mapping(null);raise exception 'anon read';exception when insufficient_privilege then null;end;end $anon$;
reset role;
select 'PASS: real variant mapping, mismatch rejection, stale config rejection, frozen quote binding, customer-visible scope, accepted revision match, release held' result;rollback;