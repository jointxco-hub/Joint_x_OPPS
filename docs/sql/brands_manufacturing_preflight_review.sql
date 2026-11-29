-- BRANDS-22D3D1: diagnostic only; no release or order writes.
create function public.admin_get_brands_manufacturing_preflight(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; q public.opps_quotes; v public.opps_quote_revisions; i public.opps_invoices; cp public.client_products; t uuid; customer_auth uuid; checks jsonb; financial_ok boolean:=false; invoice_ok boolean:=false; line_tenant_ok boolean:=false; paid numeric; route text; cp_ok boolean:=false; has_base boolean:=false; has_print boolean:=false; artwork_ok boolean:=false; source_ok boolean:=false;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance access required' using errcode='42501';end if;
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients cl on cl.id=mr.client_id join public.tenants jt on jt.id=cl.tenant_id and jt.slug='joint-x' and jt.status='active' where mr.id=p_request_id and public.can_access_tenant(jt.id);
 if not found then raise exception 'Enquiry unavailable' using errcode='42501';end if;
 select tenant_id,xlab_auth_user_id into t,customer_auth from public.clients where id=r.client_id;
 select oq.* into q from brands_private.manufacturing_quote_links l join public.opps_quotes oq on oq.id=l.quote_id and oq.tenant_id=t and oq.customer_id=r.client_id where l.request_id=r.id;
 if q.status='accepted' and q.accepted_revision_id is not null and q.accepted_actor_user_id=customer_auth and q.accepted_actor_kind='customer' then
 select * into v from public.opps_quote_revisions where id=q.accepted_revision_id and quote_id=q.id and tenant_id=t;
 end if;
 if v.id is not null then
 select * into i from public.opps_invoices where id=q.converted_invoice_id and tenant_id=t and customer_id=r.client_id and source_quote_id=q.id and source_order_id is null;
 if i.id is not null and i.status in ('approved','partially_paid','paid','overdue','exported','imported_to_zoho') and i.currency_code='ZAR' and v.snapshot->>'currency_code'='ZAR' and i.total>0 and i.total=(v.snapshot->>'total')::numeric and q.converted_order_id is null then
 line_tenant_ok:=not exists(select 1 from public.opps_invoice_items where invoice_id=i.id and tenant_id is distinct from t);
 invoice_ok:=not exists(
 (select ii.line_number,ii.item_name,ii.quantity,ii.rate,ii.discount,ii.tax_percentage,ii.item_total from public.opps_invoice_items ii where ii.invoice_id=i.id
 except all select (x->>'line_number')::integer,x->>'item_name',(x->>'quantity')::numeric,(x->>'rate')::numeric,(x->>'discount')::numeric,(x->>'tax_percentage')::numeric,(x->>'item_total')::numeric from jsonb_array_elements(v.snapshot->'items') x)
 union all
 (select (x->>'line_number')::integer,x->>'item_name',(x->>'quantity')::numeric,(x->>'rate')::numeric,(x->>'discount')::numeric,(x->>'tax_percentage')::numeric,(x->>'item_total')::numeric from jsonb_array_elements(v.snapshot->'items') x
 except all select ii.line_number,ii.item_name,ii.quantity,ii.rate,ii.discount,ii.tax_percentage,ii.item_total from public.opps_invoice_items ii where ii.invoice_id=i.id))
;
 if invoice_ok then
 select coalesce(sum(ip.amount),0) into paid from public.invoice_payments ip where ip.invoice_id=i.id and ip.tenant_id=t and ip.order_id is null;
 financial_ok:=line_tenant_ok and paid=i.total and not exists(select 1 from public.invoice_payments ip where ip.invoice_id=i.id and (ip.tenant_id is distinct from t or ip.order_id is not null or ip.amount<=0)) and public.invoice_balance_due(i.id)=0;
 end if;
 end if;
 end if;
 route:=case when r.source_kind='saved' then 'saved_product' when r.source_kind='catalogue' and jsonb_array_length(coalesce(r.snapshot->'manufacturing'->'printIds','[]'))=0 and jsonb_array_length(coalesce(r.snapshot->'manufacturing'->'addonIds','[]'))=0 then 'catalogue_blank_candidate' when r.source_kind='catalogue' then 'catalogue_decorated' when r.source_kind='custom' then 'custom' else 'brand_draft' end;
 if r.source_kind='saved' then
 select * into cp from public.client_products where id=r.source_ref and client_id=r.client_id and tenant_id=t and visible_in_account and status in ('client_approved','ready_to_order','active') and revision=(r.snapshot->>'saved_product_revision')::integer and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz;
 source_ok:=cp.id is not null;
 if source_ok then
 cp_ok:=public._client_product_has_current_approval(cp.id,cp.revision) and not coalesce(cp.requires_quote,true);
 select coalesce(bool_or(component_type='blank_garment'),false),coalesce(bool_or(component_type='print_service'),false) into has_base,has_print from public.product_components where client_product_id=cp.id and tenant_id=t and is_active;
 artwork_ok:=coalesce((public._compute_artwork_readiness(cp.id)->>'ready')::boolean,false) and cp.required_artwork_placements is not null and (not has_print or cardinality(cp.required_artwork_placements)>0);
 end if;
 elsif r.source_kind='catalogue' then
 source_ok:=exists(select 1 from public.xlab_products where id=r.source_ref and is_active and show_in_xlab_shop and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz);
 end if;
 select jsonb_agg(jsonb_build_object('code',code,'status',status,'message',msg) order by n) into checks from (values
 (1,'ACCEPTED_REVISION',case when v.id is not null then 'pass' else 'blocked' end,'Verified customer acceptance of canonical quotation revision'),
 (2,'INVOICE_MATCH',case when invoice_ok then 'pass' else 'blocked' end,'Issued invoice belongs to customer and matches accepted commercial line items and total'),
 (2.5,'INVOICE_LINE_TENANT',case when line_tenant_ok then 'pass' else 'blocked' end,'All invoice lines must explicitly belong to the invoice tenant; repair missing or mismatched tenant IDs before release'),
 (3,'LEDGER_BALANCE',case when financial_ok then 'pass' else 'blocked' end,'Exact ledger settlement; payment provenance still requires review'),
 (4,'PAYMENT_PROVENANCE','review','Verify payment origin, environment and refund/dispute status'),
 (5,'SOURCE_CURRENT',case when source_ok then 'pass' else 'blocked' end,'Current authorised source; custom and draft sources require approved production record'),
 (6,'PRODUCT_APPROVAL',case when cp_ok then 'pass' else 'blocked' end,'Approved Accounts product revision and resolved commercial state'),
 (7,'COMPOSITION',case when has_base then 'review' else 'blocked' end,case when route='catalogue_blank_candidate' then 'Confirm genuine blank-only scope and exact stock variant; do not invent print components' else 'Verify actual base and components; freeze exact order-line snapshots' end),
 (8,'ARTWORK',case when artwork_ok then 'review' else 'blocked' end,'Verify required artwork, treatments and placement or explicit blank-only exemption'),
 (9,'SIZE_COLOUR_SPLIT','blocked','Structured quantities and exact stock variants not yet captured'),
 (10,'ORDER_RELEASE','blocked','Production release disabled; no order may be created by this report')
 ) as a(n,code,status,msg);
 return jsonb_build_object('request_id',r.id,'route',route,'quantity',r.quantity,'invoice_id',i.id,'ledger_amount_paid',paid,'ledger_total',i.total,'financial_checks_pass',financial_ok,'release_enabled',false,'checks',checks);
end $$;
revoke all on function public.admin_get_brands_manufacturing_preflight(uuid) from public,anon,authenticated;
grant execute on function public.admin_get_brands_manufacturing_preflight(uuid) to authenticated;
