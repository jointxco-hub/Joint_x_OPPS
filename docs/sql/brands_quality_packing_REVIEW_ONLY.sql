-- REVIEW ONLY. After picking, within BEGIN/ROLLBACK. Blank garments only.
-- Failed inspection is an immutable hold; no defect replacement or reinspection path yet.
create table brands_private.rehearsal_quality_inspections(
 order_id uuid primary key references public.orders(id), tenant_id uuid not null, request_id uuid not null,
 actor_id uuid not null, inspection_reference text not null, evidence text not null,
 lines jsonb not null, manifest jsonb not null, passed boolean not null,
 phase text not null check(phase in ('posting','frozen')), created_at timestamptz not null default clock_timestamp()
);
create table brands_private.rehearsal_packing_records(
 order_id uuid primary key references public.orders(id), tenant_id uuid not null, request_id uuid not null,
 actor_id uuid not null, inspector_id uuid not null check(actor_id<>inspector_id),
 packing_reference text not null, evidence text not null, lines jsonb not null,
 parcel_count integer not null check(parcel_count between 1 and 1000),
 phase text not null check(phase in ('posting','frozen')), created_at timestamptz not null default clock_timestamp()
);
alter table brands_private.rehearsal_quality_inspections enable row level security;
alter table brands_private.rehearsal_packing_records enable row level security;
revoke all on brands_private.rehearsal_quality_inspections,brands_private.rehearsal_packing_records from public,anon,authenticated,service_role;
create or replace function brands_private.rehearsal_freeze_activated_order()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts;
begin
 select * into a from brands_private.rehearsal_activation_receipts where order_id=old.id;
 if found then
  if tg_op='UPDATE' and a.phase='creating' and a.actor_id=auth.uid() and (to_jsonb(new)-'current_tags'-'updated_at')=(to_jsonb(old)-'current_tags'-'updated_at') then return new;end if;
  if tg_op='UPDATE' and a.phase='frozen' and exists(select 1 from brands_private.rehearsal_production_releases pr where pr.order_id=old.id and pr.tenant_id=old.tenant_id and pr.actor_id=auth.uid() and pr.phase='releasing') then
   if old.status='confirmed' and old.pipeline_stage='received' and new.status='in_production' and new.pipeline_stage='preflight' and new.production_detail_stage='preflight' and new.production_hold_reason is null
    and (to_jsonb(new)-'status'-'pipeline_stage'-'production_hold_reason'-'updated_at')=(to_jsonb(old)-'status'-'pipeline_stage'-'production_hold_reason'-'updated_at') then return new;end if;
   -- The existing stage trigger updates only its derived tag cache.
   if old.status='in_production' and new.status='in_production' and pg_trigger_depth()>1
    and (to_jsonb(new)-'current_tags'-'updated_at')=(to_jsonb(old)-'current_tags'-'updated_at')
    and new.current_tags=(select coalesce(jsonb_agg(distinct role_key),'[]') from public.order_tags where order_id=old.id and resolved_at is null) then return new;end if;
  end if;
  if tg_op='UPDATE' and a.phase='frozen' and exists(select 1 from brands_private.rehearsal_quality_inspections qc where qc.order_id=old.id and qc.tenant_id=old.tenant_id and qc.actor_id=auth.uid() and qc.phase='posting') then
   if old.status='in_production' and old.pipeline_stage='preflight' and new.status='in_production' and new.pipeline_stage in ('qa','qa_failed') and new.production_detail_stage='quality_check'
    and exists(select 1 from brands_private.rehearsal_quality_inspections qc where qc.order_id=old.id and qc.phase='posting' and new.pipeline_stage=case when qc.passed then 'qa' else 'qa_failed' end and new.production_hold_reason is not distinct from case when qc.passed then null::text else 'Quality inspection failed — remediation required' end)
    and (to_jsonb(new)-'pipeline_stage'-'production_detail_stage'-'production_hold_reason'-'updated_at')=(to_jsonb(old)-'pipeline_stage'-'production_detail_stage'-'production_hold_reason'-'updated_at') then return new;end if;
   if old.status='in_production' and old.pipeline_stage in ('qa','qa_failed') and pg_trigger_depth()>1 and (to_jsonb(new)-'current_tags'-'updated_at')=(to_jsonb(old)-'current_tags'-'updated_at') and new.current_tags=(select coalesce(jsonb_agg(distinct role_key),'[]') from public.order_tags where order_id=old.id and resolved_at is null) then return new;end if;
  end if;
  if tg_op='UPDATE' and a.phase='frozen' and exists(select 1 from brands_private.rehearsal_packing_records pk where pk.order_id=old.id and pk.tenant_id=old.tenant_id and pk.actor_id=auth.uid() and pk.phase='posting') then
   if old.status='in_production' and old.pipeline_stage='qa' and new.status='ready' and new.pipeline_stage='ready' and new.production_detail_stage='packing' and new.production_hold_reason is null
    and (to_jsonb(new)-'status'-'pipeline_stage'-'production_detail_stage'-'updated_at')=(to_jsonb(old)-'status'-'pipeline_stage'-'production_detail_stage'-'updated_at') then return new;end if;
   if old.status='ready' and old.pipeline_stage='ready' and pg_trigger_depth()>1 and (to_jsonb(new)-'current_tags'-'updated_at')=(to_jsonb(old)-'current_tags'-'updated_at') and new.current_tags=(select coalesce(jsonb_agg(distinct role_key),'[]') from public.order_tags where order_id=old.id and resolved_at is null) then return new;end if;
  end if;
  raise exception 'Manufacturing preparation hold' using errcode='42501';
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;


-- Shared validation locks the order and verifies exact picked quantities and their movements.
create function brands_private.rehearsal_quality_manifest(p_request_id uuid,p_order_id uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; o public.orders; i public.opps_invoices; al brands_private.rehearsal_customer_allocations; pr brands_private.rehearsal_production_releases; rr public.inventory_variant_reservations; j jsonb; manifest jsonb:='[]'; qty numeric; ids uuid[]; ledger jsonb;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Quality authority required' using errcode='42501';end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'Quality retry read committed' using errcode='40001';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant quality authority required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and is_test and excluded_from_reports and not coalesce(is_archived,false) for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=i.id;
 if ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into pr from brands_private.rehearsal_production_releases where order_id=o.id and request_id=p_request_id and tenant_id=o.tenant_id and accepted_revision_id=a.accepted_revision_id and phase='frozen' for update;
 if not found then raise exception 'Production release required' using errcode='23514';end if;
 select * into al from brands_private.rehearsal_customer_allocations where order_id=o.id and request_id=p_request_id and tenant_id=o.tenant_id and po_id=pr.po_id and phase='frozen' and reservation_ids=pr.reservation_ids for update;
 if not found or cardinality(al.reservation_ids)=0 then raise exception 'Allocation required' using errcode='23514';end if;
 if exists(select 1 from jsonb_array_elements(o.products) x where x->>'production_scope' is distinct from 'blank_only' or nullif(x->>'inventory_item_id','') is not null) then raise exception 'Blank scope required' using errcode='23514';end if;
 select coalesce(array_agg(r.id order by r.id),'{}') into ids from public.inventory_variant_reservations r where r.order_id=o.id;
 if ids is distinct from al.reservation_ids then raise exception 'Reservation set changed' using errcode='40001';end if;
 for rr in select * from public.inventory_variant_reservations where order_id=o.id order by id for update loop
  if rr.tenant_id<>o.tenant_id or rr.status<>'consumed' then raise exception 'Complete stock picking required' using errcode='23514';end if;
  select value into j from jsonb_array_elements(al.plan) where value->>'snapshot_id'=rr.order_line_component_snapshot_id::text and value->>'variant_id'=rr.inventory_variant_id::text and value->>'line_id'=rr.line_id and value->>'key'=rr.idempotency_key and (value->>'quantity')::numeric=rr.quantity;
  if not found or not exists(select 1 from public.order_line_component_snapshots s where s.id=rr.order_line_component_snapshot_id and s.order_id=o.id and s.tenant_id=o.tenant_id and s.is_current and s.component_type='blank_garment' and s.resolved_inventory_variant_id=rr.inventory_variant_id and cardinality(s.artwork_revision_ids)=0) then raise exception 'Frozen specification changed' using errcode='40001';end if;
  select coalesce(sum(p.quantity),0) into qty from brands_private.rehearsal_stock_picks p where p.reservation_id=rr.id and p.order_id=o.id and p.tenant_id=o.tenant_id and p.phase='frozen';
  if qty is distinct from rr.quantity or exists(select 1 from brands_private.rehearsal_stock_picks p where p.reservation_id=rr.id and (p.phase<>'frozen' or p.order_id<>o.id or p.tenant_id<>o.tenant_id or p.variant_id<>rr.inventory_variant_id or not exists(select 1 from public.inventory_movements m where m.id=p.movement_id and m.related_reservation_id=rr.id and m.related_order_id=o.id and m.tenant_id=o.tenant_id and m.inventory_variant_id=rr.inventory_variant_id and m.movement_type='order_pick' and m.quantity_delta=-p.quantity and m.quantity_before=p.before_qty and m.quantity_after=p.after_qty and m.created_by=p.actor_id)))
  or exists(select 1 from public.inventory_movements m where m.related_reservation_id=rr.id and not exists(select 1 from brands_private.rehearsal_stock_picks p where p.movement_id=m.id and p.reservation_id=rr.id and p.phase='frozen')) then raise exception 'Picked material ledger mismatch' using errcode='23514';end if;
  manifest:=manifest||jsonb_build_array(jsonb_build_object('reservation_id',rr.id,'variant_id',rr.inventory_variant_id,'quantity',rr.quantity));
 end loop;
 if jsonb_array_length(manifest)<>jsonb_array_length(al.plan) then raise exception 'Manifest incomplete' using errcode='23514';end if;
 return manifest;
end $$;
revoke all on function brands_private.rehearsal_quality_manifest(uuid,uuid) from public,anon,authenticated,service_role;

create function public.rehearse_brands_inspect_quality(p_request_id uuid,p_order_id uuid,p_reference text,p_evidence text,p_lines jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare manifest jsonb; normalized jsonb; o public.orders; qc brands_private.rehearsal_quality_inspections; matched jsonb; x jsonb; ok boolean:=true; target text; n bigint;
begin
 manifest:=brands_private.rehearsal_quality_manifest(p_request_id,p_order_id);
 select * into o from public.orders where id=p_order_id;
 if char_length(btrim(coalesce(p_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 or jsonb_typeof(p_lines) is distinct from 'array' then raise exception 'Invalid inspection evidence' using errcode='22023';end if;
 if jsonb_array_length(p_lines)<>jsonb_array_length(manifest) or exists(select 1 from jsonb_array_elements(p_lines) j where jsonb_typeof(j) is distinct from 'object') then raise exception 'Complete inspection lines required' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j where not (j ?& array['reservation_id','accepted_qty','rejected_qty','identity_ok','condition_ok']) or (select count(*) from jsonb_object_keys(j))<>5 or jsonb_typeof(j->'reservation_id') is distinct from 'string' or jsonb_typeof(j->'accepted_qty') is distinct from 'number' or jsonb_typeof(j->'rejected_qty') is distinct from 'number' or jsonb_typeof(j->'identity_ok') is distinct from 'boolean' or jsonb_typeof(j->'condition_ok') is distinct from 'boolean') then raise exception 'Invalid inspection fields' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j group by (j->>'reservation_id')::uuid having count(*)>1) then raise exception 'Duplicate inspection line' using errcode='22023';end if;
 select jsonb_agg(j order by (j->>'reservation_id')::uuid) into normalized from jsonb_array_elements(p_lines) j;
 for x in select value from jsonb_array_elements(normalized) loop
  select value into matched from jsonb_array_elements(manifest) where (value->>'reservation_id')::uuid=(x->>'reservation_id')::uuid;
  if not found or (x->>'accepted_qty')::numeric<0 or (x->>'rejected_qty')::numeric<0 or (x->>'accepted_qty')::numeric<>trunc((x->>'accepted_qty')::numeric) or (x->>'rejected_qty')::numeric<>trunc((x->>'rejected_qty')::numeric) or (x->>'accepted_qty')::numeric+(x->>'rejected_qty')::numeric<>(matched->>'quantity')::numeric then raise exception 'Inspection quantity mismatch' using errcode='22023';end if;
  if (x->>'rejected_qty')::numeric>0 or x->>'identity_ok'<>'true' or x->>'condition_ok'<>'true' then ok:=false;end if;
 end loop;
 select * into qc from brands_private.rehearsal_quality_inspections where order_id=o.id for update;
 if found then
  if qc.phase<>'frozen' or qc.actor_id<>auth.uid() or qc.inspection_reference<>btrim(p_reference) or qc.evidence<>btrim(p_evidence) or qc.lines is distinct from normalized or qc.manifest is distinct from manifest then raise exception 'Existing inspection requires review' using errcode='40001';end if;
  return jsonb_build_object('order_id',o.id,'passed',qc.passed,'replayed',true,'packing_allowed',qc.passed and o.pipeline_stage='qa');
 end if;
 if o.status<>'in_production' or o.pipeline_stage<>'preflight' then raise exception 'Inspection stage required' using errcode='23514';end if;
 target:=case when ok then 'qa' else 'qa_failed' end;
 insert into brands_private.rehearsal_quality_inspections(order_id,tenant_id,request_id,actor_id,inspection_reference,evidence,lines,manifest,passed,phase) values(o.id,o.tenant_id,p_request_id,auth.uid(),btrim(p_reference),btrim(p_evidence),normalized,manifest,ok,'posting');
 select count(*) into n from public.order_stage_history where order_id=o.id;
 update public.orders set pipeline_stage=target,production_detail_stage='quality_check',production_hold_reason=case when ok then null else 'Quality inspection failed — remediation required' end where id=o.id;
 if not exists(select 1 from public.orders z where z.id=o.id and z.status='in_production' and z.pipeline_stage=target and z.production_detail_stage='quality_check' and (to_jsonb(z)-'pipeline_stage'-'production_detail_stage'-'production_hold_reason'-'current_tags'-'updated_at')=(to_jsonb(o)-'pipeline_stage'-'production_detail_stage'-'production_hold_reason'-'current_tags'-'updated_at')) or (select count(*) from public.order_stage_history where order_id=o.id)<>n+1 then raise exception 'Quality transition invariant';end if;
 update brands_private.rehearsal_quality_inspections set phase='frozen' where order_id=o.id;
 return jsonb_build_object('order_id',o.id,'passed',ok,'pipeline_stage',target,'packing_allowed',ok,'replayed',false,'dispatch_enabled',false);
end $$;
revoke all on function public.rehearse_brands_inspect_quality(uuid,uuid,text,text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_inspect_quality(uuid,uuid,text,text,jsonb) to authenticated;

create function public.rehearse_brands_pack_ready(p_request_id uuid,p_order_id uuid,p_reference text,p_evidence text,p_parcel_count integer,p_lines jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare manifest jsonb; normalized jsonb; o public.orders; qc brands_private.rehearsal_quality_inspections; pk brands_private.rehearsal_packing_records; matched jsonb; x jsonb; n bigint;
begin
 manifest:=brands_private.rehearsal_quality_manifest(p_request_id,p_order_id);
 select * into o from public.orders where id=p_order_id;
 select * into qc from brands_private.rehearsal_quality_inspections where order_id=o.id and tenant_id=o.tenant_id and request_id=p_request_id and phase='frozen' for update;
 if not found or not qc.passed or qc.manifest is distinct from manifest then raise exception 'Passed quality inspection required' using errcode='23514';end if;
 if qc.actor_id=auth.uid() then raise exception 'Independent packing confirmation required' using errcode='42501';end if;
 if char_length(btrim(coalesce(p_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 or p_parcel_count is null or p_parcel_count not between 1 and 1000 or jsonb_typeof(p_lines) is distinct from 'array' then raise exception 'Invalid packing evidence' using errcode='22023';end if;
 if jsonb_array_length(p_lines)<>jsonb_array_length(manifest) or exists(select 1 from jsonb_array_elements(p_lines) j where jsonb_typeof(j) is distinct from 'object') then raise exception 'Complete packing lines required' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j where not (j ?& array['reservation_id','packed_qty','packaging_ok']) or (select count(*) from jsonb_object_keys(j))<>3 or jsonb_typeof(j->'reservation_id') is distinct from 'string' or jsonb_typeof(j->'packed_qty') is distinct from 'number' or j->'packaging_ok' is distinct from 'true'::jsonb) then raise exception 'Invalid packing fields' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j group by (j->>'reservation_id')::uuid having count(*)>1) then raise exception 'Duplicate packing line' using errcode='22023';end if;
 select jsonb_agg(j order by (j->>'reservation_id')::uuid) into normalized from jsonb_array_elements(p_lines) j;
 for x in select value from jsonb_array_elements(normalized) loop
  select value into matched from jsonb_array_elements(manifest) where (value->>'reservation_id')::uuid=(x->>'reservation_id')::uuid;
  if not found or (x->>'packed_qty')::numeric is distinct from (matched->>'quantity')::numeric then raise exception 'Packing quantity mismatch' using errcode='22023';end if;
 end loop;
 select * into pk from brands_private.rehearsal_packing_records where order_id=o.id for update;
 if found then
  if pk.phase<>'frozen' or pk.actor_id<>auth.uid() or pk.packing_reference<>btrim(p_reference) or pk.evidence<>btrim(p_evidence) or pk.lines is distinct from normalized or pk.parcel_count<>p_parcel_count or o.status<>'ready' then raise exception 'Existing packing requires review' using errcode='40001';end if;
  return jsonb_build_object('order_id',o.id,'status','ready','replayed',true,'dispatch_enabled',false);
 end if;
 if o.status<>'in_production' or o.pipeline_stage<>'qa' or o.production_hold_reason is not null then raise exception 'Packing stage required' using errcode='23514';end if;
 insert into brands_private.rehearsal_packing_records(order_id,tenant_id,request_id,actor_id,inspector_id,packing_reference,evidence,lines,parcel_count,phase) values(o.id,o.tenant_id,p_request_id,auth.uid(),qc.actor_id,btrim(p_reference),btrim(p_evidence),normalized,p_parcel_count,'posting');
 select count(*) into n from public.order_stage_history where order_id=o.id;
 update public.orders set status='ready',pipeline_stage='ready',production_detail_stage='packing' where id=o.id;
 if not exists(select 1 from public.orders z where z.id=o.id and z.status='ready' and z.pipeline_stage='ready' and z.production_detail_stage='packing' and (to_jsonb(z)-'status'-'pipeline_stage'-'production_detail_stage'-'current_tags'-'updated_at')=(to_jsonb(o)-'status'-'pipeline_stage'-'production_detail_stage'-'current_tags'-'updated_at')) or (select count(*) from public.order_stage_history where order_id=o.id)<>n+1 then raise exception 'Packing transition invariant';end if;
 update brands_private.rehearsal_packing_records set phase='frozen' where order_id=o.id;
 return jsonb_build_object('order_id',o.id,'status','ready','parcel_count',p_parcel_count,'replayed',false,'dispatch_enabled',false);
end $$;
revoke all on function public.rehearse_brands_pack_ready(uuid,uuid,text,text,integer,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_pack_ready(uuid,uuid,text,text,integer,jsonb) to authenticated;
