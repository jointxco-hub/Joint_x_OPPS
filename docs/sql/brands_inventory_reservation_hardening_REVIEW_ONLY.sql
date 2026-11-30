-- INV-01 REVIEW ONLY. Apply inside rollback rehearsal after shared capacity trigger.
-- Same-variant lock before checking replay. Unique index still arbitrates conflicting cross-variant keys.
-- Do not deploy without independent-session and legacy workflow tests.
do $patch$
declare d text; n text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.inventory_reserve_variant(uuid,uuid,text,uuid,uuid,numeric,text)'::regprocedure) is distinct from 'c23af2dd10b39a3add2eb9aa8173093b' then raise exception 'Reservation source changed; review';end if;
 d:=pg_get_functiondef('public.inventory_reserve_variant(uuid,uuid,text,uuid,uuid,numeric,text)'::regprocedure);
 n:=replace(d,$old$  -- Idempotent replay:$old$,$new$  -- Same-variant writers serialize before re-reading idempotency state.
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'RESERVATION_RETRY_READ_COMMITTED' using errcode='40001';
  end if;
  perform 1 from public.inventory_variants where id=p_inventory_variant_id and tenant_id=p_tenant_id for update;
  if not found then raise exception 'RESERVATION_VARIANT_UNAVAILABLE' using errcode='23514';end if;
  -- Idempotent replay:$new$);
 n:=replace(n,$old$    if found then
      select on_hand_qty, balance_verified_at, reserved_qty, available_qty$old$,$new$    if found then
      if (v_existing.order_id,v_existing.line_id,v_existing.order_line_component_snapshot_id,v_existing.inventory_variant_id,v_existing.quantity,v_existing.status)
          is distinct from (p_order_id,p_line_id,p_snapshot_id,p_inventory_variant_id,p_quantity,'active'::text) then
        raise exception 'RESERVATION_REPLAY_REVIEW' using errcode='40001';
      end if;
      select on_hand_qty, balance_verified_at, reserved_qty, available_qty$new$);
 if n=d or position('RESERVATION_REPLAY_REVIEW' in n)=0 or position('RESERVATION_RETRY_READ_COMMITTED' in n)=0 then raise exception 'Reservation patch anchors missing';end if;
 execute n;
end $patch$;
-- Preserve authenticated and existing service role access; remove anonymous entry points.
revoke execute on function public.inventory_reserve_variant(uuid,uuid,text,uuid,uuid,numeric,text),public.inventory_release_reservation(uuid,uuid,text),public.inventory_consume_reservation(uuid,uuid,numeric,text,text),public.inventory_recalculate_line_reservations(uuid,uuid,text) from public,anon;
-- Inventory shortfalls must be visible, not erased by pretending physical stock exists.
-- This diagnostic is private; no exposure, no automatic inventory changes or release decisions.
create function brands_private.rehearsal_variant_capacity_report(p_variant_id uuid)
returns jsonb language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object('variant_id',v.id,'physical_qty',v.on_hand_qty,'held_qty',coalesce(h.qty,0),'available_qty',v.on_hand_qty-coalesce(h.qty,0),'shortfall',greatest(coalesce(h.qty,0)-v.on_hand_qty,0),'requires_review',coalesce(h.qty,0)>v.on_hand_qty)
 from public.inventory_variants v left join lateral (select sum(r.quantity) qty from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active') h on true
 where v.id=p_variant_id
$$;
revoke all on function brands_private.rehearsal_variant_capacity_report(uuid) from public,anon,authenticated,service_role;
