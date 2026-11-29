begin;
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
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; stamp timestamptz:=current_setting('brands.test.map_stamp')::timestamptz; iv uuid:=current_setting('brands.test.iv')::uuid; ip uuid:=current_setting('brands.test.ip')::uuid; rows jsonb:=current_setting('brands.test.rows')::jsonb; d jsonb; q uuid; inv uuid; key text:=gen_random_uuid()::text;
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
 d:=public.admin_get_brands_order_preparation(rid);
 if d->>'preparation_checks_pass'<>'false' or not (d->'blockers' ? 'INVOICE_OR_LEDGER_NOT_RECONCILED') then raise exception 'unpaid preparation passed';end if;
 d:=public.admin_create_brands_manufacturing_invoice(rid,(d->>'accepted_revision_id')::uuid);inv:=(d->>'invoice_id')::uuid;
 perform public.issue_invoice(inv,now()+interval '14 days');
 perform public.record_manual_invoice_payment(inv,1200,'PREP-'||key,now(),'eft','Rollback only',key);
 d:=public.admin_get_brands_order_preparation(rid);
 if d->>'preparation_checks_pass'<>'true' or d->>'release_enabled'<>'false' or d->>'payment_provenance_verified'<>'false' or d->>'stock_reserved'<>'false' or d->>'order_created'<>'false' or d->'proposed_components'->0->>'inventory_variant_id'<>iv::text or d->'proposed_components'->0->>'component_type'<>'blank_garment' or (d->>'accepted_total')::numeric<>1200 or d->>'ledger_entry_count'<>'1' then raise exception 'paid manifest mismatch %',d;end if;
 begin perform public.convert_quote_to_order(q);raise exception 'order released';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_order_preparation(rid);raise exception 'merchant manifest';exception when insufficient_privilege then null;end;

end $test$;
reset role;
do $no_writes$
begin
 if exists(select 1 from public.orders o join brands_private.manufacturing_quote_links l on l.quote_id=o.source_quote_id where l.request_id=current_setting('brands.test.map_rid')::uuid) then raise exception 'order created';end if;
 update public.inventory_variants set is_active=false where id=current_setting('brands.test.iv')::uuid;
end $no_writes$;
set local role authenticated;
do $stale$
declare d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_brands_order_preparation(current_setting('brands.test.map_rid')::uuid);
 if d->>'preparation_checks_pass'<>'false' or not (d->'blockers' ? 'INVENTORY_MAPPING_MISSING_OR_STALE') then raise exception 'inactive variant passed';end if;
end $stale$;
reset role;
set local role anon;
do $anon$ begin begin perform public.admin_get_brands_order_preparation(null);raise exception 'anon read';exception when insufficient_privilege then null;end;end $anon$;
reset role;
select 'PASS: paid blank manifest, unpaid and stale variant blocked, no artwork needed, staff isolation, no order or release' result;rollback;