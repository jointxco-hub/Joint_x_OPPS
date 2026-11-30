-- Read-only stock and purchasing requirements for a mapped blank manufacturing request.
-- Existing order preparation remains the authority for quote and invoice validation.
create function public.admin_get_brands_stock_preparation(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; q public.opps_quotes; o public.orders; t uuid; b brands_private.manufacturing_quote_config_bindings; m brands_private.manufacturing_variant_maps; c brands_private.manufacturing_configurations; vm jsonb; prep jsonb; req jsonb; rows jsonb:='[]'; e jsonb; v public.inventory_variants; av record; need numeric; own numeric; free numeric; missing numeric; state text; candidates jsonb; blockers text[]:='{}'; pos int:=0; order_lines jsonb;
begin
 vm:=public.admin_get_brands_inventory_mapping(p_request_id);
 -- Also enforce finance/tenant authorization; no inventory data is returned to customers.
 perform public.admin_get_brands_order_payment_projection(p_request_id);
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients cl on cl.id=mr.client_id join public.tenants jt on jt.id=cl.tenant_id and jt.slug='joint-x' and jt.status='active' where mr.id=p_request_id and public.can_access_tenant(jt.id);
 if not found then raise exception 'Request unavailable' using errcode='42501';end if;
 select tenant_id into t from public.clients where id=r.client_id;
 select oq.* into q from brands_private.manufacturing_quote_links l join public.opps_quotes oq on oq.id=l.quote_id and oq.tenant_id=t and oq.customer_id=r.client_id where l.request_id=r.id;
 select * into b from brands_private.manufacturing_quote_config_bindings where request_id=r.id;
 select * into c from brands_private.manufacturing_configurations where request_id=r.id and revision=b.configuration_revision;
 select * into m from brands_private.manufacturing_variant_maps where request_id=r.id and configuration_revision=b.configuration_revision and mapping_revision=b.mapping_revision;
 if r.source_kind is distinct from 'catalogue' or c.scope is distinct from 'blank_only' or r.snapshot->'manufacturing'->'printIds' is distinct from '[]'::jsonb or r.snapshot->'manufacturing'->'addonIds' is distinct from '[]'::jsonb or r.snapshot->'request_selection'->'print_ids' is distinct from '[]'::jsonb or r.snapshot->'request_selection'->'addon_ids' is distinct from '[]'::jsonb or not exists(select 1 from public.xlab_products where id=r.source_ref and is_active and show_in_xlab_shop and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz) then blockers:=array_append(blockers,'BLANK_CATALOGUE_SCOPE_REQUIRED');end if;
 if q.id is null or q.status not in ('accepted','converted') or q.accepted_revision_id is null or q.accepted_revision_id is distinct from b.quote_revision_id or q.current_revision_id is distinct from b.quote_revision_id or q.published_revision_id is distinct from b.quote_revision_id then blockers:=array_append(blockers,'ACCEPTED_BINDING_REQUIRED');end if;
 if m.request_id is null or vm->>'mapping_current' is distinct from 'true' or c.revision is distinct from (vm->>'configuration_revision')::integer or m.mapping_revision is distinct from (vm->>'mapping_revision')::integer then blockers:=array_append(blockers,'MAPPING_MISSING_OR_STALE');end if;
 if cardinality(blockers)=0 then
 req:=m.mapping;
 if q.converted_order_id is not null then
 select z.* into o from public.orders z join public.opps_invoices i on i.id=z.source_invoice_id and i.source_order_id=z.id and i.source_quote_id=q.id and i.tenant_id=t and i.customer_id=r.client_id where z.id=q.converted_order_id and z.source_quote_id=q.id and z.client_id=r.client_id and z.tenant_id=t and q.converted_invoice_id=i.id and z.status='confirmed' and not coalesce(z.is_archived,false);
 if o.id is null or jsonb_typeof(o.products) is distinct from 'array' then blockers:=array_append(blockers,'ORDER_RELATION_REVIEW');
 else
 -- Exactly one current blank component per product line. No unbound, extra or ambiguous components.
 if jsonb_array_length(o.products)<>jsonb_array_length(req) or (select count(*) from public.order_line_component_snapshots s where s.order_id=o.id and s.is_current)<>jsonb_array_length(req) or exists(select 1 from jsonb_array_elements(o.products) x where x->>'line_role' is distinct from 'product' or x->>'production_scope' is distinct from 'blank_only' or not exists(select 1 from public.order_line_component_snapshots s join public.inventory_variants iv on iv.id=s.resolved_inventory_variant_id and iv.tenant_id=t and iv.inventory_product_id=s.inventory_product_id where s.order_id=o.id and s.tenant_id=t and s.line_id=x->>'line_id' and s.is_current and s.component_type='blank_garment' and s.quantity_per_unit=1 and cardinality(s.artwork_revision_ids)=0 and exists(select 1 from jsonb_array_elements(req) a where a->>'variant_id'=iv.id::text and a->>'quantity'=x->>'quantity' and a->>'size'=x->>'size' and a->>'colour'=x->>'colour'))) or exists(select 1 from jsonb_array_elements(req) a where (select count(*) from public.order_line_component_snapshots s where s.order_id=o.id and s.is_current and s.resolved_inventory_variant_id=(a->>'variant_id')::uuid)<>1) then blockers:=array_append(blockers,'ORDER_SNAPSHOT_REVIEW');end if;
 end if;
 elsif q.status='converted' or exists(select 1 from public.orders z where z.source_quote_id=q.id or z.source_invoice_id=q.converted_invoice_id) then blockers:=array_append(blockers,'ORDER_RELATION_REVIEW');
 end if;
 end if;
 if cardinality(blockers)=0 then
 for e in select value from jsonb_array_elements(req) loop
 need:=(e->>'quantity')::numeric;
 select * into v from public.inventory_variants where id=(e->>'variant_id')::uuid and tenant_id=t and inventory_product_id=m.inventory_product_id and is_active;
 if not found then blockers:=array_append(blockers,'VARIANT_UNAVAILABLE');continue;end if;
 select * into av from public.inventory_variant_availability_v where inventory_variant_id=v.id and tenant_id=t;
 select coalesce(sum(quantity),0) into own from public.inventory_variant_reservations where order_id=o.id and tenant_id=t and inventory_variant_id=v.id and status='active';
 free:=null;missing:=null;state:='stock_unverified';candidates:='[]';
 if av.balance_verified_at is not null and av.balance_verified_at<=now() and av.balance_verified_at>=now()-interval '24 hours' and av.on_hand_qty>=0 and av.on_hand_qty=trunc(av.on_hand_qty) and av.reserved_qty=trunc(av.reserved_qty) and av.available_qty>=0 and own<=need and not exists(select 1 from public.inventory_variant_reservations where inventory_variant_id=v.id and status='active' and tenant_id is distinct from t) and not exists(select 1 from public.inventory_variant_reservations rr where rr.order_id=o.id and rr.inventory_variant_id=v.id and rr.status='active' and not exists(select 1 from public.order_line_component_snapshots s where s.id=rr.order_line_component_snapshot_id and s.order_id=o.id and s.tenant_id=t and s.line_id=rr.line_id and s.is_current and s.resolved_inventory_variant_id=v.id)) then
 free:=av.available_qty;missing:=greatest(need-own-free,0);
 state:=case when missing>0 then 'purchase_review' when own=need then 'reserved' else 'stock_available' end;
 elsif av.balance_verified_at is not null and av.balance_verified_at<now()-interval '24 hours' then state:='stock_count_stale';
 end if;
 if state='purchase_review' then
 select coalesce(jsonb_agg(to_jsonb(z) order by z.supplier_name,z.supplier_sku),'[]') into candidates from (
 select distinct sv.id supplier_variant_id,sp.supplier_id,coalesce(to_jsonb(s)->>'name',to_jsonb(s)->>'vendor') supplier_name,sv.supplier_sku,sv.unit_cost,sv.currency_code,sp.lead_time_days
 from public.inventory_supplier_variants sv join public.inventory_supplier_products sp on sp.id=sv.inventory_supplier_product_id and sp.tenant_id=sv.tenant_id join public.suppliers s on s.id=sp.supplier_id and s.tenant_id=sp.tenant_id
 where sv.inventory_variant_id=v.id and sv.tenant_id=t and sv.is_active and sp.inventory_product_id=v.inventory_product_id and sp.is_active and sp.compatibility_status='exact' and sp.approved_at is not null and sp.approved_by is not null and sv.currency_code='ZAR' order by supplier_name,sv.supplier_sku limit 20) z;
 end if;
 rows:=rows||jsonb_build_array(jsonb_build_object('variant_id',v.id,'sku',v.internal_sku,'size',e->>'size','colour',e->>'colour','required_qty',need,'own_reserved_qty',own,'recorded_on_hand',av.on_hand_qty,'recorded_reserved_qty',av.reserved_qty,'balance_verified_at',av.balance_verified_at,'available_qty',free,'shortage_qty',missing,'status',state,'supplier_candidates',candidates));
 end loop;
 end if;
 return jsonb_build_object('request_id',r.id,'order_id',o.id,'rows',rows,'blockers',to_jsonb(blockers),'verified_stock_coverage',cardinality(blockers)=0 and jsonb_array_length(rows)>0 and not exists(select 1 from jsonb_array_elements(rows) x where x->>'status' not in ('stock_available','reserved')),'all_reserved',o.id is not null and cardinality(blockers)=0 and jsonb_array_length(rows)>0 and not exists(select 1 from jsonb_array_elements(rows) x where x->>'status'<>'reserved'),'balance_max_age_hours',24,'purchase_created',false,'reservation_created',false,'release_enabled',false);
end $$;
revoke all on function public.admin_get_brands_stock_preparation(uuid) from public,anon,authenticated,service_role;
grant execute on function public.admin_get_brands_stock_preparation(uuid) to authenticated;
