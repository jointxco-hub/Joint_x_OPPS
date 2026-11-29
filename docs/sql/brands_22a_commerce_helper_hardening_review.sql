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
