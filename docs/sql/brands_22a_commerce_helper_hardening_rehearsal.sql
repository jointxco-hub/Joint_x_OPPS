begin;
-- BRANDS-22A: internal helper grants and variant isolation.
-- Preserve existing hostname wrapper signatures and result shapes.
CREATE OR REPLACE FUNCTION public._public_storefront_products_projection(p_tenant_id uuid, p_slug text DEFAULT NULL::text, p_limit integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
  select coalesce(jsonb_agg(
    jsonb_build_object(
      'id', p.id,
      'slug', p.slug,
      'name', p.name,
      'description', p.description,
      'price', p.price,
      'sale_price', p.sale_price,
      'currency', p.currency,
      'primary_image_url', p.primary_image_url,
      'availability', p.availability,
      'variants', coalesce(v.variants, '[]'::jsonb)
    )
    order by p.name asc, p.id asc
  ), '[]'::jsonb)
  from (
    select *
    from commerce.products
    where tenant_id = p_tenant_id
      and status = 'published'
      and (p_slug is null or slug = p_slug)
    order by name asc, id asc
    limit case
      when p_slug is not null then 1
      else greatest(1, least(coalesce(p_limit, 50), 100))
    end
  ) p
  left join lateral (
    select jsonb_agg(
      jsonb_build_object(
        'id', pv.id,
        'sku', pv.sku,
        'title', pv.title,
        'size', pv.size,
        'color', pv.color,
        'price_override', pv.price_override,
        'availability', pv.availability,
        'sort_order', pv.sort_order
      )
      order by pv.sort_order nulls last, pv.id asc
    ) as variants
    from commerce.product_variants pv
    where pv.product_id = p.id
      and pv.tenant_id = p.tenant_id
  ) v on true;
$function$;
revoke execute on function public._public_storefront_products_projection(uuid,text,integer) from public,anon,authenticated;
revoke execute on function public._resolve_public_commerce_tenant(text) from public,anon,authenticated;
revoke execute on function public._public_storefront_catalog_source(uuid) from public,anon,authenticated;

do $fixture$
declare t1 uuid; t2 uuid; p1 uuid; wrong uuid;
begin
 insert into public.tenants(slug,name,status,settings) values('brands-22a-qa-1','Fixture A','active','{}') returning id into t1;
 insert into public.tenants(slug,name,status,settings) values('brands-22a-qa-2','Fixture B','active','{}') returning id into t2;
 insert into public.tenant_domains(tenant_id,hostname,surface,status,is_primary) values(t1,'brands-22a-a.example.invalid','storefront','active',true),(t1,'brands-22a-pending.example.invalid','storefront','pending',false),(t1,'brands-22a-admin.example.invalid','xos_admin','active',false),(t2,'brands-22a-b.example.invalid','storefront','active',true);
 insert into public.tenant_capabilities(tenant_id,capability_key,enabled,config) values(t1,'products',true,'{"storefront_catalog_source":"commerce"}'),(t2,'products',false,'{"storefront_catalog_source":"commerce"}');
 insert into commerce.products(tenant_id,slug,name,price,status) values(t1,'public-tee','Public tee',299,'published') returning id into p1;
 insert into commerce.products(tenant_id,slug,name,price,status) values(t1,'draft-tee','Draft tee',199,'draft'),(t1,'archived-tee','Archived tee',199,'archived'),(t2,'private-tee','Other tee',499,'published');
 insert into commerce.product_variants(tenant_id,product_id,size,color) values(t1,p1,'M','Black');
 insert into commerce.product_variants(tenant_id,product_id,size,color) values(t1,p1,'L','Blue') returning id into wrong;
 update commerce.product_variants set tenant_id=t2 where id=wrong;
 perform set_config('brands.fixture.tenant',t1::text,true);
end $fixture$;
set local role anon;
do $anon$
declare d jsonb; h text;
begin
 if current_user<>'anon' then raise exception 'role simulation failed';end if;
 begin perform public._public_storefront_products_projection(current_setting('brands.fixture.tenant')::uuid,null,50);raise exception 'raw projection accessible';exception when insufficient_privilege then null;end;
 begin perform public._resolve_public_commerce_tenant('brands-22a-a.example.invalid');raise exception 'raw resolver accessible';exception when insufficient_privilege then null;end;
 begin perform public._public_storefront_catalog_source(current_setting('brands.fixture.tenant')::uuid);raise exception 'raw source accessible';exception when insufficient_privilege then null;end;
 d:=public.get_public_storefront_products_for_host('brands-22a-a.example.invalid',50);
 if jsonb_array_length(d)<>1 or d->0->>'slug'<>'public-tee' or jsonb_array_length(d->0->'variants')<>1 or d->0->'variants'->0->>'size'<>'M' then raise exception 'catalogue or variant projection';end if;
 d:=public.get_public_storefront_product_for_host('brands-22a-a.example.invalid','public-tee');
 if d->>'slug'<>'public-tee' or jsonb_array_length(d->'variants')<>1 then raise exception 'detail';end if;
 if public.get_public_storefront_product_for_host('brands-22a-a.example.invalid','draft-tee') is not null or public.get_public_storefront_product_for_host('brands-22a-a.example.invalid','private-tee') is not null then raise exception 'private product';end if;
 foreach h in array array['brands-22a-pending.example.invalid','brands-22a-admin.example.invalid','brands-22a-b.example.invalid','unknown.example.invalid','https://brands-22a-a.example.invalid/path'] loop
 begin perform public.get_public_storefront_products_for_host(h,50);raise exception 'unexpected success' using errcode='22023';exception when raise_exception then null;end;
 end loop;
end $anon$;
reset role;
set local role authenticated;
do $auth$
begin
 if current_user<>'authenticated' then raise exception 'role simulation failed';end if;
 begin perform public._public_storefront_products_projection(current_setting('brands.fixture.tenant')::uuid,null,50);raise exception 'raw projection accessible';exception when insufficient_privilege then null;end;
 if has_function_privilege(current_user,'public._resolve_public_commerce_tenant(text)','execute') or has_function_privilege(current_user,'public._public_storefront_catalog_source(uuid)','execute') then raise exception 'helper grant';end if;
 if jsonb_array_length(public.get_public_storefront_products_for_host('brands-22a-a.example.invalid',50))<>1 then raise exception 'auth wrapper';end if;
end $auth$;
reset role;
update public.tenant_capabilities set config='{"storefront_catalog_source":"legacy_opps"}' where tenant_id=current_setting('brands.fixture.tenant')::uuid and capability_key='products';
set local role anon;
do $legacy$
begin
 if public.get_storefront_catalog_for_host('brands-22a-a.example.invalid',50)<>'[]'::jsonb then raise exception 'legacy empty result';end if;
 begin perform public.get_public_storefront_products_for_host('brands-22a-a.example.invalid',50);raise exception 'wrong source accepted' using errcode='22023';exception when raise_exception then null;end;
end $legacy$;
reset role;
update public.tenant_capabilities set config='{"storefront_catalog_source":"commerce"}' where tenant_id=current_setting('brands.fixture.tenant')::uuid and capability_key='products';
update public.tenants set status='suspended' where id=current_setting('brands.fixture.tenant')::uuid;
set local role anon;
do $suspended$ begin
 begin perform public.get_public_storefront_products_for_host('brands-22a-a.example.invalid',50);raise exception 'suspended exposed' using errcode='22023';exception when raise_exception then null;end;
end $suspended$;
reset role;
select 'PASS: real database role grants, active list/detail, cross-tenant variant exclusion, unpublished and foreign products, inactive host, capability and source gating, legacy wrapper, suspended tenant' as result;
rollback;