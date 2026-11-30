-- SNAP-01 REVIEW ONLY. Install after activation candidate, before the activation fixture.
-- Freeze exact commercial inputs once a protected activation receipt is frozen.
-- No permanent migration; amendments, pre-activation revision races and finance transitions require separate review.
create function brands_private.rehearsal_specification_guard()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare before_row jsonb;after_row jsonb;identity_key text;identity_kind text;protected boolean;
begin
 if tg_op<>'INSERT' then before_row:=to_jsonb(old);end if;
 if tg_op<>'DELETE' then after_row:=to_jsonb(new);end if;
 case tg_table_schema||'.'||tg_table_name
 when 'brands_private.manufacturing_requests' then identity_key:='id';identity_kind:='request';
 when 'brands_private.manufacturing_configurations' then identity_key:='request_id';identity_kind:='request';
 when 'brands_private.manufacturing_variant_maps' then identity_key:='request_id';identity_kind:='request';
 when 'brands_private.manufacturing_quote_links' then identity_key:='request_id';identity_kind:='request';
 when 'brands_private.manufacturing_quote_config_bindings' then identity_key:='request_id';identity_kind:='request';
 when 'public.opps_quotes' then identity_key:='id';identity_kind:='quote';
 when 'public.opps_quote_items' then identity_key:='quote_id';identity_kind:='quote';
 when 'public.opps_quote_revisions' then identity_key:='quote_id';identity_kind:='quote';
 when 'public.opps_invoices' then identity_key:='id';identity_kind:='invoice';
 when 'public.opps_invoice_items' then identity_key:='invoice_id';identity_kind:='invoice';
 when 'public.order_line_component_snapshots' then identity_key:='order_id';identity_kind:='order';
 else raise exception 'Unexpected specification guard relation';
 end case;
 select exists(select 1 from brands_private.rehearsal_activation_receipts a where a.phase='frozen' and
 (case identity_kind when 'request' then a.request_id when 'quote' then a.quote_id when 'invoice' then a.invoice_id when 'order' then a.order_id end)::text in (before_row->>identity_key,after_row->>identity_key)) into protected;
 -- A new link may target the protected quote even with a different request.
 if tg_table_schema='brands_private' and tg_table_name='manufacturing_quote_links' then
  protected:=protected or exists(select 1 from brands_private.rehearsal_activation_receipts a where a.phase='frozen' and a.quote_id::text in (before_row->>'quote_id',after_row->>'quote_id'));
 end if;
 if tg_table_schema='brands_private' and tg_table_name='manufacturing_quote_config_bindings' then
  protected:=protected or exists(select 1 from public.opps_quote_revisions q join brands_private.rehearsal_activation_receipts a on a.quote_id=q.quote_id and a.phase='frozen' where q.id::text in (before_row->>'quote_revision_id',after_row->>'quote_revision_id'));
 end if;
 if protected then
  -- Payment ledger/evidence updates must remain possible; no commercial amount, identity, link or line edits.
  -- This is not authorization to update finance fields: existing finance gates still apply.
  if tg_op='UPDATE' and tg_table_schema='public' and tg_table_name='opps_invoices'
   and (before_row-array['status','amount_paid','balance_due','updated_at','updated_by','zoho_exported_at','zoho_imported_at','internal_notes','share_token','share_expires_at','public_visible','share_revoked_at'])=(after_row-array['status','amount_paid','balance_due','updated_at','updated_by','zoho_exported_at','zoho_imported_at','internal_notes','share_token','share_expires_at','public_visible','share_revoked_at']) then return new;end if;
  -- Sharing controls can be revoked without silently changing the accepted document.
  if tg_op='UPDATE' and tg_table_schema='public' and tg_table_name='opps_quotes'
   and (before_row-array['share_token','share_expires_at','public_visible','share_revoked_at','updated_at','updated_by'])=(after_row-array['share_token','share_expires_at','public_visible','share_revoked_at','updated_at','updated_by']) then return new;end if;
  raise exception 'Accepted manufacturing specification locked' using errcode='42501';
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
revoke all on function brands_private.rehearsal_specification_guard() from public,anon,authenticated,service_role;
do $install$
declare rel regclass;
begin
 foreach rel in array array['brands_private.manufacturing_requests'::regclass,'brands_private.manufacturing_configurations'::regclass,'brands_private.manufacturing_variant_maps'::regclass,'brands_private.manufacturing_quote_links'::regclass,'brands_private.manufacturing_quote_config_bindings'::regclass,'public.opps_quotes'::regclass,'public.opps_quote_items'::regclass,'public.opps_quote_revisions'::regclass,'public.opps_invoices'::regclass,'public.opps_invoice_items'::regclass,'public.order_line_component_snapshots'::regclass] loop
  execute format('create trigger aaa_brands_rehearsal_specification_guard before insert or update or delete on %s for each row execute function brands_private.rehearsal_specification_guard()',rel);
 end loop;
end $install$;
