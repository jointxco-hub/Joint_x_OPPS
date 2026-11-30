-- REVIEW ONLY. Explicitly enrolled variants only; no global legacy change.
-- Install after goods receiving and stock picking candidates in rollback rehearsal.
create table brands_private.rehearsal_ledger_variants(variant_id uuid primary key references public.inventory_variants(id),tenant_id uuid not null);
create table brands_private.rehearsal_stock_counts(
 id uuid primary key default gen_random_uuid(),variant_id uuid not null references public.inventory_variants(id),tenant_id uuid not null,
 actor_id uuid not null,reference text not null,evidence text not null,before_qty numeric not null,after_qty numeric not null check(after_qty>=0),
 verified_at timestamptz not null,movement_id uuid not null unique,phase text not null check(phase in ('posting','frozen')),
 unique(tenant_id,reference)
);
alter table brands_private.rehearsal_ledger_variants enable row level security;
alter table brands_private.rehearsal_stock_counts enable row level security;
revoke all on brands_private.rehearsal_ledger_variants,brands_private.rehearsal_stock_counts from public,anon,authenticated,service_role;

create function brands_private.rehearsal_balance_guard() returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if not exists(select 1 from brands_private.rehearsal_ledger_variants e where e.variant_id=old.id) then
  if tg_op='DELETE' then return old;end if;return new;
 end if;
 if tg_op='DELETE' then raise exception 'Enrolled variant deletion held' using errcode='42501';end if;
 if (new.id,new.tenant_id,new.inventory_product_id) is distinct from (old.id,old.tenant_id,old.inventory_product_id) then raise exception 'Enrolled variant identity held' using errcode='42501';end if;
 if (new.on_hand_qty,new.balance_verified_at) is not distinct from (old.on_hand_qty,old.balance_verified_at) then return new;end if;
 if exists(select 1 from brands_private.rehearsal_stock_counts c where c.variant_id=old.id and c.tenant_id=old.tenant_id and c.actor_id=auth.uid() and c.phase='posting' and c.before_qty=old.on_hand_qty and c.after_qty=new.on_hand_qty and c.verified_at=new.balance_verified_at) then return new;end if;
 if new.balance_verified_at is not distinct from old.balance_verified_at and (
 exists(select 1 from brands_private.rehearsal_stock_picks p where p.variant_id=old.id and p.tenant_id=old.tenant_id and p.actor_id=auth.uid() and p.phase='posting' and p.before_qty=old.on_hand_qty and p.after_qty=new.on_hand_qty)
 or exists(select 1 from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where l.variant_id=old.id and g.tenant_id=old.tenant_id and g.actor_id=auth.uid() and g.phase='posting' and l.accepted_qty>0 and l.before_qty=old.on_hand_qty and l.after_qty=new.on_hand_qty)) then return new;end if;
 raise exception 'Stock balance requires ledger authority' using errcode='42501';
end $$;
revoke all on function brands_private.rehearsal_balance_guard() from public,anon,authenticated,service_role;
create trigger brands_rehearsal_balance_guard before update or delete on public.inventory_variants for each row execute function brands_private.rehearsal_balance_guard();

create function brands_private.rehearsal_variant_movement_guard() returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare protected boolean:=false;
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_ledger_variants e where e.variant_id=old.inventory_variant_id) then raise exception 'Enrolled movement immutable' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 select exists(select 1 from brands_private.rehearsal_ledger_variants e where e.variant_id=new.inventory_variant_id) into protected;
 if not protected then return new;end if;
 if tg_op<>'INSERT' then raise exception 'Enrolled movement immutable' using errcode='42501';end if;
 if new.inventory_id is not null or new.created_by is distinct from auth.uid() or new.quantity_after-new.quantity_before is distinct from new.quantity_delta or not exists(select 1 from public.inventory_variants v where v.id=new.inventory_variant_id and v.tenant_id=new.tenant_id and v.inventory_product_id=new.inventory_product_id and v.on_hand_qty=new.quantity_after) then raise exception 'Movement balance mismatch' using errcode='42501';end if;
 if exists(select 1 from brands_private.rehearsal_stock_counts c where c.movement_id=new.id and c.variant_id=new.inventory_variant_id and c.tenant_id=new.tenant_id and c.actor_id=auth.uid() and c.phase='posting' and new.movement_type='count' and new.quantity_before=c.before_qty and new.quantity_after=c.after_qty and new.reason='Brands count '||c.id::text and new.related_order_id is null and new.related_purchase_order_id is null and new.related_reservation_id is null and new.inventory_supplier_product_id is null and new.inventory_supplier_variant_id is null) then return new;end if;
 if exists(select 1 from brands_private.rehearsal_stock_picks p where p.variant_id=new.inventory_variant_id and p.tenant_id=new.tenant_id and p.actor_id=auth.uid() and p.phase='posting' and new.movement_type='order_pick' and new.related_order_id=p.order_id and new.related_reservation_id=p.reservation_id and new.related_purchase_order_id is null and new.quantity_before=p.before_qty and new.quantity_after=p.after_qty and new.reason='Brands pick '||p.id::text and new.inventory_supplier_product_id is null and new.inventory_supplier_variant_id is null) then return new;end if;
 if exists(select 1 from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where l.movement_id=new.id and l.variant_id=new.inventory_variant_id and g.tenant_id=new.tenant_id and g.actor_id=auth.uid() and g.phase='posting' and new.movement_type='receive' and new.related_order_id=g.order_id and new.related_purchase_order_id=g.po_id and new.related_reservation_id is null and new.quantity_before=l.before_qty and new.quantity_after=l.after_qty and new.inventory_supplier_product_id=l.supplier_product_id and new.inventory_supplier_variant_id=l.supplier_variant_id) then return new;end if;
 raise exception 'Movement requires ledger authority' using errcode='42501';
end $$;
revoke all on function brands_private.rehearsal_variant_movement_guard() from public,anon,authenticated,service_role;
create trigger brands_rehearsal_variant_movement_guard before insert or update or delete on public.inventory_movements for each row execute function brands_private.rehearsal_variant_movement_guard();

create function public.rehearse_brands_count_stock(p_variant_id uuid,p_reference text,p_evidence text,p_count numeric,p_expected_balance numeric)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare v public.inventory_variants; c brands_private.rehearsal_stock_counts; cid uuid:=gen_random_uuid(); mid uuid:=gen_random_uuid(); stamp timestamptz:=clock_timestamp(); held numeric; ref text:=lower(btrim(p_reference));
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') or current_setting('transaction_isolation')<>'read committed' then raise exception 'Stock count authority required' using errcode='42501';end if;
 if p_count is null or p_count<0 or p_count<>trunc(p_count) or p_count>1000000 or p_expected_balance is null or char_length(coalesce(ref,'')) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 then raise exception 'Invalid count evidence' using errcode='22023';end if;
 select x.* into v from public.inventory_variants x join brands_private.rehearsal_ledger_variants e on e.variant_id=x.id and e.tenant_id=x.tenant_id where x.id=p_variant_id and x.is_active and public.can_access_tenant(x.tenant_id) and public.inventory_can_review_tenant(x.tenant_id) for update of x;
 if not found then raise exception 'Enrolled variant unavailable' using errcode='42501';end if;
 select * into c from brands_private.rehearsal_stock_counts where tenant_id=v.tenant_id and reference=ref;
 if found then
  if c.phase<>'frozen' or c.actor_id<>auth.uid() or c.variant_id<>v.id or c.after_qty<>p_count or c.before_qty<>p_expected_balance or c.evidence<>btrim(p_evidence) then raise exception 'Count replay requires review' using errcode='40001';end if;
  return jsonb_build_object('count_id',c.id,'movement_id',c.movement_id,'replayed',true,'historical_count',true);
 end if;
 if v.on_hand_qty<>p_expected_balance then raise exception 'Physical count baseline changed' using errcode='40001';end if;
 insert into brands_private.rehearsal_stock_counts(id,variant_id,tenant_id,actor_id,reference,evidence,before_qty,after_qty,verified_at,movement_id,phase) values(cid,v.id,v.tenant_id,auth.uid(),ref,btrim(p_evidence),v.on_hand_qty,p_count,stamp,mid,'posting');
 update public.inventory_variants set on_hand_qty=p_count,balance_verified_at=stamp where id=v.id;
 insert into public.inventory_movements(id,tenant_id,inventory_product_id,inventory_variant_id,movement_type,quantity_before,quantity_after,quantity_delta,reason,created_by) values(mid,v.tenant_id,v.inventory_product_id,v.id,'count',v.on_hand_qty,p_count,p_count-v.on_hand_qty,'Brands count '||cid::text,auth.uid());
 update brands_private.rehearsal_stock_counts set phase='frozen' where id=cid;
 select coalesce(sum(r.quantity-case when exists(select 1 from brands_private.rehearsal_customer_allocations a where a.order_id=r.order_id) then coalesce((select sum(p.quantity) from brands_private.rehearsal_stock_picks p where p.reservation_id=r.id and p.phase='frozen'),0) else 0 end),0) into held from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active';
 return jsonb_build_object('count_id',cid,'movement_id',mid,'physical_qty',p_count,'outstanding_reserved_qty',held,'shortfall',greatest(held-p_count,0),'requires_review',held>p_count,'replayed',false);
end $$;
revoke all on function public.rehearse_brands_count_stock(uuid,text,text,numeric,numeric) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_count_stock(uuid,text,text,numeric,numeric) to authenticated;
