-- REVIEW ONLY. Run inside BEGIN/ROLLBACK with the controlled activation fixture.
-- Single order, one supplier, exact mappings, confirmed unit prices, no extra tax/freight.
-- A draft does not authorize supplier dispatch, spending, goods receipt or production.
create table brands_private.rehearsal_purchase_receipts(
 order_id uuid primary key references public.orders(id),
 request_id uuid not null unique references brands_private.manufacturing_requests(id),
 po_id uuid not null unique, tenant_id uuid not null, supplier_id uuid not null,
 actor_id uuid not null, selection jsonb not null, quote_reference text not null,
 items jsonb not null, subtotal numeric(14,2) not null,
 phase text not null default 'creating' check(phase in ('creating','frozen'))
);
alter table brands_private.rehearsal_purchase_receipts enable row level security;
revoke all on brands_private.rehearsal_purchase_receipts from public,anon,authenticated,service_role;
create function brands_private.rehearsal_purchase_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=old.id or r.order_id=old.linked_order_id) then raise exception 'Brands draft purchase held' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.linked_order_id) then
 if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.id and r.order_id=new.linked_order_id and r.tenant_id=new.tenant_id and r.supplier_id=new.supplier_id and r.actor_id=auth.uid() and r.phase='creating' and new.status='draft' and new.items=r.items and new.subtotal=r.subtotal and new.total=r.subtotal and new.total_amount=r.subtotal and new.tax=0 and not new.is_archived and new.received_date is null) then raise exception 'Brands purchase draft authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;
revoke all on function brands_private.rehearsal_purchase_hold() from public,anon,authenticated,service_role;
create trigger brands_rehearsal_purchase_hold before insert or update or delete on public.purchase_orders for each row execute function brands_private.rehearsal_purchase_hold();
create function public.rehearse_brands_draft_purchase(p_request_id uuid,p_order_id uuid,p_supplier_id uuid,p_choices jsonb,p_quote_reference text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; prior brands_private.rehearsal_purchase_receipts; o public.orders; i public.opps_invoices; su public.suppliers; sv public.inventory_supplier_variants; sp public.inventory_supplier_products; d jsonb; x jsonb; choice jsonb; items jsonb:='[]'; count_short int:=0; total numeric:=0; qty numeric; cents numeric; pid uuid; po public.purchase_orders; normalized jsonb; ledger jsonb;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance access required' using errcode='42501';end if;
 perform public.admin_get_brands_stock_preparation(p_request_id);
 if p_supplier_id is null or jsonb_typeof(p_choices) is distinct from 'array' or jsonb_array_length(p_choices) not between 1 and 100 or char_length(btrim(coalesce(p_quote_reference,''))) not between 8 and 160 then raise exception 'Invalid supplier confirmation' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_choices) j where jsonb_typeof(j) is distinct from 'object' or not (j ?& array['variant_id','supplier_variant_id','unit_cost_cents','quantity']) or (select count(*) from jsonb_object_keys(j))<>4) then raise exception 'Invalid choices' using errcode='22023';end if;
 select jsonb_agg(j order by j->>'variant_id') into normalized from jsonb_array_elements(p_choices) j;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found then raise exception 'Activation unavailable' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and status='confirmed' and is_test and excluded_from_reports for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=i.id;
 if ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into prior from brands_private.rehearsal_purchase_receipts where order_id=o.id for update;
 if found then
 select z.* into po from public.purchase_orders z where z.id=prior.po_id and z.linked_order_id=o.id and z.tenant_id=o.tenant_id and z.supplier_id=p_supplier_id and z.status='draft' and not z.is_archived and z.items=prior.items and z.total=prior.subtotal;
 if po.id is null or prior.selection is distinct from normalized or prior.quote_reference is distinct from btrim(p_quote_reference) then raise exception 'Existing draft requires review' using errcode='40001';end if;
 return jsonb_build_object('purchase_order_id',po.id,'po_number',po.po_number,'replayed',true,'approval_enabled',false);
 end if;
 if exists(select 1 from public.purchase_orders where linked_order_id=o.id) or o.linked_po_id is not null then raise exception 'Existing purchasing relationship requires review' using errcode='40001';end if;
 select * into su from public.suppliers where id=p_supplier_id and tenant_id=o.tenant_id and not coalesce(is_archived,false) for share;
 if not found then raise exception 'Supplier unavailable' using errcode='22023';end if;
 perform 1 from public.inventory_variants v join public.order_line_component_snapshots snap on snap.resolved_inventory_variant_id=v.id and snap.tenant_id=v.tenant_id where snap.order_id=o.id and snap.tenant_id=o.tenant_id and snap.is_current order by v.id for update of v;
 d:=public.admin_get_brands_stock_preparation(p_request_id);
 if d->>'order_id' is distinct from o.id::text or jsonb_array_length(d->'blockers')<>0 or exists(select 1 from jsonb_array_elements(d->'rows') j where j->>'status' not in ('purchase_review','stock_available','reserved') or j->>'shortage_qty' is null) then raise exception 'STOCK_REVIEW_REQUIRED' using errcode='23514';end if;
 for x in select value from jsonb_array_elements(d->'rows') where value->>'status'='purchase_review' order by value->>'variant_id' loop
 count_short:=count_short+1;
 if (select count(*) from jsonb_array_elements(normalized) j where j->>'variant_id'=x->>'variant_id')<>1 then raise exception 'Exactly one choice per shortage' using errcode='22023';end if;
 select value into choice from jsonb_array_elements(normalized) where value->>'variant_id'=x->>'variant_id';
 qty:=(x->>'shortage_qty')::numeric;cents:=(choice->>'unit_cost_cents')::numeric;
 if qty<=0 or qty<>trunc(qty) or (choice->>'quantity')::numeric is distinct from qty or cents is null or cents<=0 or cents<>trunc(cents) or cents>=100000000 then raise exception 'Shortage or price changed' using errcode='40001';end if;
 select s.* into sv from public.inventory_supplier_variants s join public.inventory_supplier_products p on p.id=s.inventory_supplier_product_id and p.tenant_id=s.tenant_id join public.inventory_variants v on v.id=s.inventory_variant_id and v.tenant_id=s.tenant_id and v.inventory_product_id=p.inventory_product_id where s.id=(choice->>'supplier_variant_id')::uuid and s.inventory_variant_id=(x->>'variant_id')::uuid and s.tenant_id=o.tenant_id and s.is_active and p.is_active and p.supplier_id=su.id and p.compatibility_status='exact' and p.approved_by is not null and p.approved_at is not null and s.currency_code='ZAR' for share of s,p;
 if not found or sv.unit_cost*100 is distinct from cents then raise exception 'Exact mapping or recorded cost changed' using errcode='40001';end if;
 select * into sp from public.inventory_supplier_products where id=sv.inventory_supplier_product_id;
 items:=items||jsonb_build_array(jsonb_build_object('name',sp.official_product_name||' · '||sv.official_colour_name||' / '||sv.official_size_name,'quantity',qty,'unit','units','unit_price',cents/100,'total',qty*cents/100,'inventory_variant_id',sv.inventory_variant_id,'supplier_variant_id',sv.id,'supplier_variant_version',sv.version,'supplier_product_version',sp.version,'supplier_sku',sv.supplier_sku,'source_order_id',o.id,'source_request_id',p_request_id,'currency','ZAR'));
 total:=total+qty*cents/100;
 end loop;
 if count_short=0 or count_short<>jsonb_array_length(normalized) or total<=0 then raise exception 'Exact shortages required' using errcode='22023';end if;
 pid:=gen_random_uuid();
 insert into brands_private.rehearsal_purchase_receipts(order_id,request_id,po_id,tenant_id,supplier_id,actor_id,selection,quote_reference,items,subtotal) values(o.id,p_request_id,pid,o.tenant_id,su.id,auth.uid(),normalized,btrim(p_quote_reference),items,total);
 insert into public.purchase_orders(id,po_number,tenant_id,supplier_id,supplier_ids,supplier_name,linked_order_id,items,subtotal,tax,total,total_amount,status,notes)
 values(pid,'PO-BR-TEST-'||upper(substr(replace(pid::text,'-',''),1,12)),o.tenant_id,su.id,array[su.id],su.name,o.id,items,total,0,total,total,'draft','Rollback only. Confirmed quote: '||btrim(p_quote_reference)||'. No additional tax or delivery in pilot.') returning * into po;
 update brands_private.rehearsal_purchase_receipts set phase='frozen' where po_id=pid;
 return jsonb_build_object('purchase_order_id',pid,'po_number',po.po_number,'subtotal',total,'replayed',false,'approval_enabled',false,'release_enabled',false);
end $$;
revoke all on function public.rehearse_brands_draft_purchase(uuid,uuid,uuid,jsonb,text) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_draft_purchase(uuid,uuid,uuid,jsonb,text) to authenticated;
