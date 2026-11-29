-- BRANDS-22D3D4B1: read-only proposed order manifest, deliberately restricted to genuine catalogue blanks.
-- Never creates an order, component, payment, stock reservation or purchasing record.
create function public.admin_get_brands_order_preparation(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; t uuid; q public.opps_quotes; v public.opps_quote_revisions; i public.opps_invoices; b brands_private.manufacturing_quote_config_bindings; cfg brands_private.manufacturing_configurations; mp brands_private.manufacturing_variant_maps; pf jsonb; vm jsonb; blockers text[]:='{}'; lines jsonb:='[]'; ops jsonb:='[]'; pay_count int:=0; e jsonb; cat_ok boolean:=false; valid_lines boolean:=false;
begin
 -- Existing finance and tenant guards are enforced by preflight before any data is returned.
 pf:=public.admin_get_brands_manufacturing_preflight(p_request_id);
 vm:=public.admin_get_brands_inventory_mapping(p_request_id);
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients c on c.id=mr.client_id join public.tenants jt on jt.id=c.tenant_id and jt.slug='joint-x' and jt.status='active' where mr.id=p_request_id and public.can_access_tenant(jt.id);
 if not found then raise exception 'Enquiry unavailable' using errcode='42501';end if;
 select tenant_id into t from public.clients where id=r.client_id;
 select oq.* into q from brands_private.manufacturing_quote_links l join public.opps_quotes oq on oq.id=l.quote_id and oq.tenant_id=t and oq.customer_id=r.client_id where l.request_id=r.id;
 select * into b from brands_private.manufacturing_quote_config_bindings where request_id=r.id;
 select * into cfg from brands_private.manufacturing_configurations where request_id=r.id and revision=b.configuration_revision;
 select * into mp from brands_private.manufacturing_variant_maps where request_id=r.id and configuration_revision=b.configuration_revision and mapping_revision=b.mapping_revision;
 if r.source_kind='catalogue' and cfg.scope='blank_only' then
 cat_ok:=exists(select 1 from public.xlab_products x where x.id=r.source_ref and x.is_active and x.show_in_xlab_shop and x.updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz) and jsonb_array_length(coalesce(r.snapshot->'manufacturing'->'printIds','[]'))=0 and jsonb_array_length(coalesce(r.snapshot->'manufacturing'->'addonIds','[]'))=0;
 end if;
 if not cat_ok then blockers:=array_append(blockers,'BLANK_CATALOGUE_SCOPE_REQUIRED');end if;
 if r.status<>'reviewing' then blockers:=array_append(blockers,'ENQUIRY_NOT_REVIEWING');end if;
 if q.id is null or q.status<>'accepted' or q.accepted_revision_id is null or b.quote_revision_id is distinct from q.accepted_revision_id or q.current_revision_id is distinct from q.accepted_revision_id or q.published_revision_id is distinct from q.accepted_revision_id then blockers:=array_append(blockers,'ACCEPTED_BINDING_MISSING_OR_CHANGED');
 else select * into v from public.opps_quote_revisions where id=q.accepted_revision_id and quote_id=q.id and tenant_id=t;end if;
 if v.id is null then blockers:=array_append(blockers,'ACCEPTED_SNAPSHOT_MISSING');
 else
 lines:=coalesce(v.snapshot->'items','[]'::jsonb);
 valid_lines:=jsonb_typeof(lines)='array' and jsonb_array_length(lines)>0
 and (select count(*) from jsonb_array_elements(lines) x where x->>'role'='product')=1
 and not exists(select 1 from jsonb_array_elements(lines) x where coalesce(x->>'role','') not in ('product','shipping') or coalesce((x->>'discount')::numeric,0)<>0)
 and exists(select 1 from jsonb_array_elements(lines) x where x->>'role'='product' and (x->>'quantity')::numeric=r.quantity and (x->>'rate')::numeric>0);
 if not valid_lines then blockers:=array_append(blockers,'COMMERCIAL_LINES_REQUIRE_REVIEW');end if;
 end if;
 if coalesce((pf->>'financial_checks_pass')::boolean,false) is not true then blockers:=array_append(blockers,'INVOICE_OR_LEDGER_NOT_RECONCILED');end if;
 select * into i from public.opps_invoices where id=q.converted_invoice_id and tenant_id=t and customer_id=r.client_id and source_quote_id=q.id and source_order_id is null;
 if i.id is not null then select count(*) into pay_count from public.invoice_payments where invoice_id=i.id and tenant_id=t and order_id is null;end if;
 if q.converted_order_id is not null or exists(select 1 from public.orders o where o.source_quote_id=q.id or o.source_invoice_id=i.id) then blockers:=array_append(blockers,'EXISTING_ORDER_REQUIRES_RECONCILIATION');end if;
 if mp.request_id is null or cfg.revision is distinct from (vm->>'configuration_revision')::int or mp.mapping_revision is distinct from (vm->>'mapping_revision')::int or coalesce((vm->>'mapping_current')::boolean,false) is not true then blockers:=array_append(blockers,'INVENTORY_MAPPING_MISSING_OR_STALE');
 elsif cat_ok then
 for e in select value from jsonb_array_elements(mp.mapping) loop
 ops:=ops||jsonb_build_array(jsonb_build_object('size',e->>'size','colour',e->>'colour','quantity',e->'quantity','inventory_product_id',mp.inventory_product_id,'inventory_variant_id',e->>'variant_id','sku',e->>'sku','component_type','blank_garment','quantity_per_unit',1,'artwork_revision_ids','[]'::jsonb));
 end loop;
 if (select coalesce(sum((x->>'quantity')::int),0) from jsonb_array_elements(ops) x)<>r.quantity then blockers:=array_append(blockers,'MAPPING_QUANTITY_MISMATCH');end if;
 end if;
 -- Preparation completeness is NOT payment provenance, stock availability or release authority.
 return jsonb_build_object('request_id',r.id,'scope',cfg.scope,'quote_id',q.id,'accepted_revision_id',v.id,'invoice_id',i.id,'invoice_number',i.invoice_number,'currency','ZAR','accepted_total',v.snapshot->'total','ledger_amount_paid',pf->'ledger_amount_paid','ledger_entry_count',pay_count,'commercial_lines',lines,'proposed_components',ops,'preparation_checks_pass',cardinality(blockers)=0,'blockers',to_jsonb(blockers),'payment_provenance_verified',false,'stock_reserved',false,'order_created',false,'release_enabled',false);
end $$;
revoke all on function public.admin_get_brands_order_preparation(uuid) from public,anon,authenticated,service_role;
grant execute on function public.admin_get_brands_order_preparation(uuid) to authenticated;
