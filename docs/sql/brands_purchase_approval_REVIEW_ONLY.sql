-- REVIEW ONLY. Apply after brands_purchase_draft_REVIEW_ONLY.sql inside BEGIN/ROLLBACK.
-- Approval is independent; no supplier dispatch, payment, receipt or production release.
create table brands_private.rehearsal_purchase_approvals(
 po_id uuid primary key references public.purchase_orders(id),
 order_id uuid not null unique references public.orders(id),
 tenant_id uuid not null, approver_id uuid not null,
 draft_actor_id uuid not null check(approver_id<>draft_actor_id),
 quote_reference text not null, approved_total numeric(14,2) not null check(approved_total>0),
 items jsonb not null, reason text not null, approved_at timestamptz not null default clock_timestamp(),
 phase text not null check(phase in ('authorizing','frozen'))
);
alter table brands_private.rehearsal_purchase_approvals enable row level security;
revoke all on brands_private.rehearsal_purchase_approvals from public,anon,authenticated,service_role;

-- Preserve the original hold on every operation except one exact authorized status transition.
create or replace function brands_private.rehearsal_purchase_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=old.id or r.order_id=old.linked_order_id) then
   if tg_op='UPDATE' and old.status='draft' and new.status='approved'
    and (to_jsonb(new)-'status'-'updated_at')=(to_jsonb(old)-'status'-'updated_at')
    and exists(select 1 from brands_private.rehearsal_purchase_approvals ap
      join brands_private.rehearsal_purchase_receipts r on r.po_id=ap.po_id
      where ap.po_id=old.id and ap.order_id=old.linked_order_id and ap.tenant_id=old.tenant_id
      and ap.approver_id=auth.uid() and ap.draft_actor_id=r.actor_id and ap.phase='authorizing'
      and r.phase='frozen' and ap.items=old.items and ap.approved_total=old.total
      and ap.quote_reference=r.quote_reference) then return new;end if;
   raise exception 'Brands purchase held' using errcode='42501';
  end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.linked_order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.id and r.order_id=new.linked_order_id and r.tenant_id=new.tenant_id and r.supplier_id=new.supplier_id and r.actor_id=auth.uid() and r.phase='creating' and new.status='draft' and new.items=r.items and new.subtotal=r.subtotal and new.total=r.subtotal and new.total_amount=r.subtotal and new.tax=0 and not new.is_archived and new.received_date is null) then raise exception 'Brands purchase draft authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;

create function public.rehearse_brands_approve_purchase(p_request_id uuid,p_order_id uuid,p_po_id uuid,p_expected_total numeric,p_quote_reference text,p_reason text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; r brands_private.rehearsal_purchase_receipts; ap brands_private.rehearsal_purchase_approvals; o public.orders; i public.opps_invoices; po public.purchase_orders; su public.suppliers; sv public.inventory_supplier_variants; sp public.inventory_supplier_products; d jsonb; item jsonb; ledger jsonb; n int;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance approval required' using errcode='42501';end if;
 if p_po_id is null or p_expected_total is null or p_expected_total<=0 or char_length(btrim(coalesce(p_quote_reference,''))) not between 8 and 160 or char_length(btrim(coalesce(p_reason,''))) not between 8 and 500 then raise exception 'Invalid approval confirmation' using errcode='22023';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found then raise exception 'Activation unavailable' using errcode='42501';end if;
 if not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant approval required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and status='confirmed' and is_test and excluded_from_reports for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=i.id;
 if ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into r from brands_private.rehearsal_purchase_receipts where order_id=o.id and request_id=p_request_id and po_id=p_po_id and tenant_id=o.tenant_id and phase='frozen' for update;
 if not found or r.actor_id=auth.uid() then raise exception 'Independent approval required' using errcode='42501';end if;
 select z.* into po from public.purchase_orders z where z.id=r.po_id and z.linked_order_id=o.id and z.tenant_id=o.tenant_id and z.supplier_id=r.supplier_id and z.supplier_ids=array[r.supplier_id] and not z.is_archived and z.received_date is null and z.items=r.items and z.total=r.subtotal and z.subtotal=r.subtotal and z.total_amount=r.subtotal and z.tax=0 for update;
 if not found or r.subtotal is distinct from p_expected_total or r.quote_reference is distinct from btrim(p_quote_reference) then raise exception 'Purchase confirmation changed' using errcode='40001';end if;
 select * into ap from brands_private.rehearsal_purchase_approvals where po_id=r.po_id for update;
 if found then
  if ap.phase<>'frozen' or po.status<>'approved' or ap.approver_id<>auth.uid() or ap.reason is distinct from btrim(p_reason) or ap.items is distinct from po.items or ap.approved_total is distinct from po.total or ap.quote_reference is distinct from r.quote_reference then raise exception 'Existing approval requires review' using errcode='40001';end if;
  return jsonb_build_object('purchase_order_id',po.id,'status','approved','replayed',true,'supplier_dispatch_enabled',false,'receiving_enabled',false,'release_enabled',false);
 end if;
 if po.status<>'draft' then raise exception 'Draft required' using errcode='40001';end if;
 select * into su from public.suppliers where id=r.supplier_id and tenant_id=o.tenant_id and not coalesce(is_archived,false) for share;
 if not found then raise exception 'Supplier unavailable' using errcode='40001';end if;
 perform 1 from public.inventory_variants v join public.order_line_component_snapshots snap on snap.resolved_inventory_variant_id=v.id and snap.tenant_id=v.tenant_id where snap.order_id=o.id and snap.tenant_id=o.tenant_id and snap.is_current order by v.id for update of v;
 d:=public.admin_get_brands_stock_preparation(p_request_id);
 if d->>'order_id' is distinct from o.id::text or jsonb_array_length(d->'blockers')<>0 or exists(select 1 from jsonb_array_elements(d->'rows') j where j->>'status' not in ('purchase_review','stock_available','reserved') or j->>'shortage_qty' is null) then raise exception 'Stock review required' using errcode='40001';end if;
 select count(*) into n from jsonb_array_elements(d->'rows') j where j->>'status'='purchase_review';
 if n<>jsonb_array_length(r.items) or n=0 then raise exception 'Shortage changed' using errcode='40001';end if;
 for item in select value from jsonb_array_elements(r.items) order by value->>'inventory_variant_id' loop
  if (select count(*) from jsonb_array_elements(d->'rows') j where j->>'status'='purchase_review' and j->>'variant_id'=item->>'inventory_variant_id' and (j->>'shortage_qty')::numeric=(item->>'quantity')::numeric)<>1 then raise exception 'Shortage changed' using errcode='40001';end if;
  select s.* into sv from public.inventory_supplier_variants s join public.inventory_supplier_products p on p.id=s.inventory_supplier_product_id and p.tenant_id=s.tenant_id join public.inventory_variants v on v.id=s.inventory_variant_id and v.tenant_id=s.tenant_id and v.inventory_product_id=p.inventory_product_id where s.id=(item->>'supplier_variant_id')::uuid and s.inventory_variant_id=(item->>'inventory_variant_id')::uuid and s.tenant_id=o.tenant_id and s.is_active and p.is_active and p.supplier_id=su.id and p.compatibility_status='exact' and p.approved_by is not null and p.approved_at is not null and s.currency_code='ZAR' for share of s,p;
  if not found then raise exception 'Supplier mapping changed' using errcode='40001';end if;
  select * into sp from public.inventory_supplier_products where id=sv.inventory_supplier_product_id;
  if sv.unit_cost is distinct from (item->>'unit_price')::numeric or sv.version::text is distinct from item->>'supplier_variant_version' or sp.version::text is distinct from item->>'supplier_product_version' or sv.supplier_sku is distinct from item->>'supplier_sku' then raise exception 'Supplier mapping or cost changed' using errcode='40001';end if;
 end loop;
 insert into brands_private.rehearsal_purchase_approvals(po_id,order_id,tenant_id,approver_id,draft_actor_id,quote_reference,approved_total,items,reason,phase)
 values(po.id,o.id,o.tenant_id,auth.uid(),r.actor_id,r.quote_reference,r.subtotal,r.items,btrim(p_reason),'authorizing');
 update public.purchase_orders set status='approved',updated_at=clock_timestamp() where id=po.id and status='draft' returning * into po;
 if not found or po.status<>'approved' then raise exception 'Approval transition failed' using errcode='40001';end if;
 update brands_private.rehearsal_purchase_approvals set phase='frozen' where po_id=po.id;
 return jsonb_build_object('purchase_order_id',po.id,'status','approved','replayed',false,'approved_total',r.subtotal,'supplier_dispatch_enabled',false,'receiving_enabled',false,'release_enabled',false);
end $$;
revoke all on function public.rehearse_brands_approve_purchase(uuid,uuid,uuid,numeric,text,text) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_approve_purchase(uuid,uuid,uuid,numeric,text,text) to authenticated;
