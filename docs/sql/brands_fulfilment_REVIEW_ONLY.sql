-- REVIEW ONLY. Single-parcel fulfilment with manually attested evidence; no bookings or payments.
-- Courier handover != delivery. Collection is a direct ready -> delivered handover.
create table brands_private.rehearsal_fulfilment_events(
 id uuid primary key default gen_random_uuid(), order_id uuid not null references public.orders(id), tenant_id uuid not null, request_id uuid not null,
 actor_id uuid not null, kind text not null check(kind in ('dispatch','collection','delivery')),
 reference text not null, evidence text not null, destination_reference text not null,
 courier text, tracking text, paxi_code text, manifest jsonb not null,
 phase text not null check(phase in ('posting','frozen')), created_at timestamptz not null default clock_timestamp(),
 unique(order_id,kind)
);
create unique index brands_fulfilment_reference on brands_private.rehearsal_fulfilment_events(tenant_id,lower(reference));
create unique index brands_fulfilment_tracking on brands_private.rehearsal_fulfilment_events(tenant_id,courier,lower(tracking)) where kind='dispatch';
alter table brands_private.rehearsal_fulfilment_events enable row level security;
revoke all on brands_private.rehearsal_fulfilment_events from public,anon,authenticated,service_role;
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
  if tg_op='UPDATE' and a.phase='frozen' and exists(select 1 from brands_private.rehearsal_fulfilment_events f where f.order_id=old.id and f.tenant_id=old.tenant_id and f.actor_id=auth.uid() and f.phase='posting') then
   if exists(select 1 from brands_private.rehearsal_fulfilment_events f where f.order_id=old.id and f.phase='posting' and
     ((f.kind='dispatch' and old.status='ready' and old.pipeline_stage='ready' and new.status='shipped' and new.pipeline_stage='dispatched' and new.fulfillment_type='courier' and new.courier=f.courier and new.tracking_number=f.tracking and new.pep_code is not distinct from f.paxi_code)
      or (f.kind='collection' and old.status='ready' and old.pipeline_stage='ready' and new.status='delivered' and new.pipeline_stage='complete' and new.fulfillment_type='collection' and new.courier is null and new.tracking_number is null and new.pep_code is null)
      or (f.kind='delivery' and old.status='shipped' and old.pipeline_stage='dispatched' and new.status='delivered' and new.pipeline_stage='complete' and new.fulfillment_type=old.fulfillment_type and new.courier is not distinct from old.courier and new.tracking_number is not distinct from old.tracking_number and new.pep_code is not distinct from old.pep_code))
     and (to_jsonb(new)-'status'-'pipeline_stage'-'fulfillment_type'-'courier'-'tracking_number'-'pep_code'-'updated_at')=(to_jsonb(old)-'status'-'pipeline_stage'-'fulfillment_type'-'courier'-'tracking_number'-'pep_code'-'updated_at')) then return new;end if;
   if old.status in ('shipped','delivered') and pg_trigger_depth()>1 and (to_jsonb(new)-'current_tags'-'updated_at')=(to_jsonb(old)-'current_tags'-'updated_at') and new.current_tags=(select coalesce(jsonb_agg(distinct role_key),'[]') from public.order_tags where order_id=old.id and resolved_at is null) then return new;end if;
  end if;
  raise exception 'Manufacturing preparation hold' using errcode='42501';
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;



create function public.rehearse_brands_fulfil_order(p_request_id uuid,p_order_id uuid,p_kind text,p_reference text,p_evidence text,p_destination_reference text,p_courier text default null,p_tracking text default null,p_paxi_code text default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare v_manifest jsonb; o public.orders; pk brands_private.rehearsal_packing_records; qc brands_private.rehearsal_quality_inspections; f brands_private.rehearsal_fulfilment_events; prior brands_private.rehearsal_fulfilment_events; fid uuid:=gen_random_uuid(); c text:=nullif(public._normalize_courier_code(p_courier),''); tr text:=nullif(btrim(p_tracking),''); pc text:=nullif(btrim(p_paxi_code),''); target_status text; target_stage text; n bigint; expected public.orders; final public.orders;
begin
 v_manifest:=brands_private.rehearsal_quality_manifest(p_request_id,p_order_id);
 select * into o from public.orders where id=p_order_id;
 select * into qc from brands_private.rehearsal_quality_inspections where order_id=o.id and tenant_id=o.tenant_id and request_id=p_request_id and passed and phase='frozen' and rehearsal_quality_inspections.manifest=v_manifest;
 if not found then raise exception 'Passed quality inspection required' using errcode='23514';end if;
 select * into pk from brands_private.rehearsal_packing_records where order_id=o.id and tenant_id=o.tenant_id and request_id=p_request_id and phase='frozen' and inspector_id=qc.actor_id and parcel_count=1;
 if not found or jsonb_array_length(pk.lines)<>jsonb_array_length(v_manifest) or exists(select 1 from jsonb_array_elements(v_manifest) j where not exists(select 1 from jsonb_array_elements(pk.lines) x where x->>'reservation_id'=j->>'reservation_id' and (x->>'packed_qty')::numeric=(j->>'quantity')::numeric and x->>'packaging_ok'='true')) then raise exception 'Single complete packed parcel required' using errcode='23514';end if;
 if p_kind is null or p_kind not in ('dispatch','collection','delivery') or char_length(btrim(coalesce(p_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 or char_length(btrim(coalesce(p_destination_reference,''))) not between 3 and 160 then raise exception 'Invalid fulfilment confirmation' using errcode='22023';end if;
 if p_kind='dispatch' then
  if c is null or c not in ('pep_paxi','the_courier_guy') or tr is null or char_length(tr) not between 3 and 160 or (c='pep_paxi' and (pc is null or char_length(pc) not between 3 and 160)) or (c<>'pep_paxi' and pc is not null) then raise exception 'Courier tracking or PAXI code required' using errcode='22023';end if;
 elsif p_kind='collection' then
  if c is not null or tr is not null or pc is not null then raise exception 'Collection must not include courier details' using errcode='22023';end if;
 else
  if c is null or tr is null then raise exception 'Existing courier tracking required' using errcode='22023';end if;
 end if;
 select * into f from brands_private.rehearsal_fulfilment_events where order_id=o.id and kind=p_kind for update;
 if found then
  if f.phase<>'frozen' or f.actor_id<>auth.uid() or f.reference<>btrim(p_reference) or f.evidence<>btrim(p_evidence) or f.destination_reference<>btrim(p_destination_reference) or f.courier is distinct from c or f.tracking is distinct from tr or f.paxi_code is distinct from pc or f.manifest is distinct from v_manifest then raise exception 'Existing fulfilment requires review' using errcode='40001';end if;
  return jsonb_build_object('event_id',f.id,'status',o.status,'kind',f.kind,'replayed',true,'historical_event',true);
 end if;
 if o.production_hold_reason is not null or o.payment_status is distinct from 'reconciliation_required' or o.deposit_paid<>0 then raise exception 'Fulfilment hold' using errcode='23514';end if;
 if p_kind in ('dispatch','collection') then
  if o.status<>'ready' or o.pipeline_stage<>'ready' or exists(select 1 from brands_private.rehearsal_fulfilment_events where order_id=o.id) then raise exception 'Ready order required' using errcode='23514';end if;
  if nullif(btrim(o.courier),'') is not null or nullif(btrim(o.tracking_number),'') is not null or nullif(btrim(o.pep_code),'') is not null then raise exception 'Existing shipping details require review' using errcode='23514';end if;
 else
  select * into prior from brands_private.rehearsal_fulfilment_events where order_id=o.id and kind='dispatch' and phase='frozen' and tenant_id=o.tenant_id for update;
  if not found or o.status<>'shipped' or o.pipeline_stage<>'dispatched' or prior.manifest is distinct from v_manifest or prior.courier is distinct from c or prior.tracking is distinct from tr or prior.paxi_code is distinct from pc or prior.destination_reference<>btrim(p_destination_reference) or o.courier is distinct from c or o.tracking_number is distinct from tr or o.pep_code is distinct from pc then raise exception 'Matching dispatched parcel required' using errcode='23514';end if;
  if prior.actor_id=auth.uid() then raise exception 'Independent delivery confirmation required' using errcode='42501';end if;
 end if;
 target_status:=case when p_kind='dispatch' then 'shipped' else 'delivered' end;target_stage:=case when p_kind='dispatch' then 'dispatched' else 'complete' end;
 insert into brands_private.rehearsal_fulfilment_events(id,order_id,tenant_id,request_id,actor_id,kind,reference,evidence,destination_reference,courier,tracking,paxi_code,manifest,phase)
 values(fid,o.id,o.tenant_id,p_request_id,auth.uid(),p_kind,btrim(p_reference),btrim(p_evidence),btrim(p_destination_reference),c,tr,pc,v_manifest,'posting');
 select count(*) into n from public.order_stage_history where order_id=o.id;
 expected:=o;expected.status:=target_status;expected.pipeline_stage:=target_stage;
 if p_kind='dispatch' then expected.fulfillment_type:='courier';expected.courier:=c;expected.tracking_number:=tr;expected.pep_code:=pc;
 elsif p_kind='collection' then expected.fulfillment_type:='collection';expected.courier:=null;expected.tracking_number:=null;expected.pep_code:=null;end if;
 update public.orders set status=expected.status,pipeline_stage=expected.pipeline_stage,fulfillment_type=expected.fulfillment_type,courier=expected.courier,tracking_number=expected.tracking_number,pep_code=expected.pep_code where id=o.id;
 select * into final from public.orders where id=o.id;
 if (to_jsonb(final)-'current_tags'-'updated_at') is distinct from (to_jsonb(expected)-'current_tags'-'updated_at') or (select count(*) from public.order_stage_history where order_id=o.id)<>n+1 then raise exception 'Fulfilment transition invariant';end if;
 update brands_private.rehearsal_fulfilment_events set phase='frozen' where id=fid;
 return jsonb_build_object('event_id',fid,'status',target_status,'kind',p_kind,'replayed',false,'courier_booking_created',false,'payment_changed',false);
end $$;
revoke all on function public.rehearse_brands_fulfil_order(uuid,uuid,text,text,text,text,text,text,text) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_fulfil_order(uuid,uuid,text,text,text,text,text,text,text) to authenticated;
