-- REVIEW ONLY: run in a staging rollback transaction. This guard changes shared
-- reservation semantics, including legacy callers. Do not install until compatibility,
-- real concurrent sessions, stock adjustments and consumption have been reviewed.
create function brands_private.rehearsal_reservation_capacity()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare v public.inventory_variants; s public.order_line_component_snapshots; o public.orders; target numeric; held numeric; old_id uuid; line_count int;
begin
 if tg_op='UPDATE' then
  if (new.id,new.tenant_id,new.order_id,new.line_id,new.order_line_component_snapshot_id,new.inventory_variant_id) is distinct from (old.id,old.tenant_id,old.order_id,old.line_id,old.order_line_component_snapshot_id,old.inventory_variant_id) then raise exception 'RESERVATION_IDENTITY_IMMUTABLE' using errcode='23514';end if;
  old_id:=old.id;
  if new.status<>'active' or (old.status='active' and new.quantity<=old.quantity) then return new;end if;
 elsif new.status<>'active' then return new;end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'RESERVATION_RETRY_READ_COMMITTED' using errcode='40001';end if;
 -- Every active allocation path must take the same lock. Volatile trigger
 -- queries at READ COMMITTED see committed allocations after waiting.
 select * into v from public.inventory_variants where id=new.inventory_variant_id and tenant_id=new.tenant_id for update;
 if not found or not v.is_active or not exists(select 1 from public.inventory_products where id=v.inventory_product_id and tenant_id=v.tenant_id and is_active) then raise exception 'RESERVATION_VARIANT_UNAVAILABLE' using errcode='23514';end if;
 if v.balance_verified_at is null or v.balance_verified_at>now() or v.balance_verified_at<now()-interval '24 hours' or v.on_hand_qty<0 or v.on_hand_qty<>trunc(v.on_hand_qty) then raise exception 'RESERVATION_STOCK_UNVERIFIED' using errcode='23514';end if;
 select * into s from public.order_line_component_snapshots where id=new.order_line_component_snapshot_id and tenant_id=new.tenant_id and order_id=new.order_id and line_id=new.line_id and is_current and inventory_product_id=v.inventory_product_id and resolved_inventory_variant_id=v.id;
 select * into o from public.orders where id=new.order_id and tenant_id=new.tenant_id and not coalesce(is_archived,false);
 if s.id is null or o.id is null then raise exception 'RESERVATION_SNAPSHOT_MISMATCH' using errcode='23514';end if;
 select count(*),max((x->>'quantity')::numeric*s.quantity_per_unit) into line_count,target from jsonb_array_elements(o.products) x where x->>'line_id'=new.line_id and x->>'line_role'='product';
 if line_count<>1 or target is null or target<=0 or new.quantity<>trunc(new.quantity) or new.quantity<=0 or new.quantity>target then raise exception 'RESERVATION_QUANTITY_MISMATCH' using errcode='23514';end if;
 if exists(select 1 from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active' and r.tenant_id is distinct from v.tenant_id) then raise exception 'RESERVATION_TENANT_REVIEW' using errcode='23514';end if;
 select coalesce(sum(r.quantity),0) into held from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active' and r.id is distinct from old_id;
 if held<>trunc(held) or held+new.quantity>v.on_hand_qty then raise exception 'RESERVATION_CAPACITY_EXCEEDED' using errcode='23514';end if;
 return new;
end $$;
revoke all on function brands_private.rehearsal_reservation_capacity() from public,anon,authenticated,service_role;
create trigger brands_rehearsal_reservation_capacity before insert or update on public.inventory_variant_reservations for each row execute function brands_private.rehearsal_reservation_capacity();
create function public.rehearse_brands_reserve_blank_stock(p_request_id uuid,p_expected_order_id uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; i public.opps_invoices; o public.orders; d jsonb; x jsonb; s public.order_line_component_snapshots; existing public.inventory_variant_reservations; res jsonb; key text; required numeric; created int:=0; before_ledger jsonb; after_ledger jsonb;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance access required' using errcode='42501';end if;
 -- Reuse strict request/tenant authorization before reading activation receipt.
 perform public.admin_get_brands_stock_preparation(p_request_id);
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_expected_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found then raise exception 'Activation unavailable' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and status='confirmed' and is_test and excluded_from_reports for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into before_ledger from public.invoice_payments p where p.invoice_id=i.id;
 if before_ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 -- Lock all variants in deterministic order before refreshing availability.
 perform 1 from public.inventory_variants v join public.order_line_component_snapshots snap on snap.resolved_inventory_variant_id=v.id and snap.tenant_id=v.tenant_id where snap.order_id=o.id and snap.tenant_id=a.tenant_id and snap.is_current order by v.id for update of v;
 d:=public.admin_get_brands_stock_preparation(p_request_id);
 if d->>'order_id' is distinct from o.id::text or d->>'verified_stock_coverage' is distinct from 'true' then raise exception 'STOCK_REVIEW_REQUIRED' using errcode='23514';end if;
 for x in select value from jsonb_array_elements(d->'rows') order by value->>'variant_id' loop
  required:=(x->>'required_qty')::numeric;
  select * into s from public.order_line_component_snapshots where order_id=o.id and tenant_id=o.tenant_id and is_current and resolved_inventory_variant_id=(x->>'variant_id')::uuid and component_type='blank_garment';
  if not found then raise exception 'Snapshot unavailable';end if;
  key:='BRANDS-RESERVE:'||o.id::text||':'||s.id::text;
  select * into existing from public.inventory_variant_reservations where tenant_id=o.tenant_id and idempotency_key=key;
  if found then
   if existing.status<>'active' or existing.order_id<>o.id or existing.order_line_component_snapshot_id<>s.id or existing.inventory_variant_id<>s.resolved_inventory_variant_id or existing.quantity<>required then raise exception 'RESERVATION_REPLAY_REVIEW' using errcode='23514';end if;
  else
   if (x->>'own_reserved_qty')::numeric<>0 then raise exception 'EXISTING_RESERVATION_REVIEW' using errcode='23514';end if;
   res:=public.inventory_reserve_variant(o.tenant_id,o.id,s.line_id,s.id,s.resolved_inventory_variant_id,required,key);
   if res->'reservation'->>'order_id' is distinct from o.id::text or (res->'reservation'->>'quantity')::numeric is distinct from required or res->>'stock_unverified' is distinct from 'false' then raise exception 'Reservation mismatch';end if;
   created:=created+1;
  end if;
 end loop;
 d:=public.admin_get_brands_stock_preparation(p_request_id);
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into after_ledger from public.invoice_payments p where p.invoice_id=i.id;
 if d->>'all_reserved' is distinct from 'true' or before_ledger is distinct from after_ledger or exists(select 1 from public.inventory_movements where related_order_id=o.id) then raise exception 'Final reservation invariant';end if;
 return jsonb_build_object('order_id',o.id,'created_count',created,'all_reserved',true,'stock_deducted',false,'purchase_created',false,'release_enabled',false);
end $$;
revoke all on function public.rehearse_brands_reserve_blank_stock(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_reserve_blank_stock(uuid,uuid) to authenticated;
