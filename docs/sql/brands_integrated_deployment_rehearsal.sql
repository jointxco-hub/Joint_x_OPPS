begin;
-- CONSOLIDATED REVIEW ONLY; no permanent changes. Security change precedes read-model changes.
alter view public.inventory_variant_availability_v set (security_invoker=true);
revoke all on public.inventory_variant_availability_v from anon,public;

-- REVIEW ONLY. Run solely inside a staging rollback transaction. No deploy.
create table brands_private.rehearsal_activation_receipts(
 request_id uuid primary key references brands_private.manufacturing_requests(id),
 quote_id uuid not null unique references public.opps_quotes(id),invoice_id uuid not null unique references public.opps_invoices(id),
 order_id uuid not null unique,tenant_id uuid not null,client_id uuid not null,actor_id uuid not null,accepted_revision_id uuid not null,ledger_snapshot jsonb not null,
 phase text not null default 'creating' check(phase in ('creating','frozen'))
);
alter table brands_private.rehearsal_activation_receipts enable row level security;
revoke all on brands_private.rehearsal_activation_receipts from public,anon,authenticated,service_role;
create or replace function brands_private.guard_manufacturing_order()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if exists(select 1 from brands_private.manufacturing_quote_links l where l.quote_id=new.source_quote_id or l.quote_id=(select i.source_quote_id from public.opps_invoices i where i.id=new.source_invoice_id)) then
 if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.id and a.quote_id=new.source_quote_id and a.invoice_id=new.source_invoice_id and a.tenant_id=new.tenant_id and a.client_id=new.client_id and a.actor_id=auth.uid() and a.phase='creating' and new.status='confirmed' and new.is_test and new.excluded_from_reports and new.payment_status='reconciliation_required') then raise exception 'Brands manufacturing order release is not enabled' using errcode='42501';end if;
 end if;return new;
end $$;
create or replace function brands_private.guard_manufacturing_invoice_order_link()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op='UPDATE' and exists(select 1 from brands_private.rehearsal_activation_receipts a where a.invoice_id=old.id and a.phase='frozen') and (new.source_order_id is distinct from old.source_order_id or new.source_quote_id is distinct from old.source_quote_id) then raise exception 'Frozen activation invoice relation' using errcode='42501';end if;
 if new.source_order_id is not null and exists(select 1 from brands_private.manufacturing_quote_links l where l.quote_id=new.source_quote_id) then
 if not exists(select 1 from brands_private.rehearsal_activation_receipts a join public.orders o on o.id=a.order_id and o.source_invoice_id=a.invoice_id and o.source_quote_id=a.quote_id and o.tenant_id=a.tenant_id and o.client_id=a.client_id where a.invoice_id=new.id and a.quote_id=new.source_quote_id and a.order_id=new.source_order_id and a.tenant_id=new.tenant_id and a.client_id=new.customer_id and a.actor_id=auth.uid() and a.phase='creating') then raise exception 'Brands manufacturing order release is not enabled' using errcode='42501';end if;
 end if;return new;
end $$;
create function brands_private.rehearsal_freeze_activated_order()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts;
begin
 select * into a from brands_private.rehearsal_activation_receipts where order_id=old.id;
 if found then
  if tg_op='UPDATE' and a.phase='creating' and a.actor_id=auth.uid() and (to_jsonb(new)-'current_tags'-'updated_at')=(to_jsonb(old)-'current_tags'-'updated_at') then return new;end if;
  raise exception 'Manufacturing preparation hold' using errcode='42501';
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
revoke all on function brands_private.rehearsal_freeze_activated_order() from public,anon,authenticated,service_role;
create trigger aaa_brands_rehearsal_freeze before update or delete on public.orders for each row execute function brands_private.rehearsal_freeze_activated_order();
-- REVIEW ONLY: explicit per-member pilot capability overlay; does not change canonical workspace roles.
-- Integrated rehearsal switch: absence or false denies new actions; no default grants.
create table brands_private.rehearsal_pilot_switch(
 tenant_id uuid primary key references public.tenants(id),enabled boolean not null default false
);
alter table brands_private.rehearsal_pilot_switch enable row level security;
revoke all on brands_private.rehearsal_pilot_switch from public,anon,authenticated,service_role;
create table brands_private.rehearsal_action_grants(
 tenant_id uuid not null references public.tenants(id),actor_id uuid not null references auth.users(id),
 capability text not null check(capability in ('activate','purchase.draft','purchase.approve','purchase.confirm','receive','allocate','release','pick','inspect','pack','dispatch','collect','delivery','count')),
 primary key(tenant_id,actor_id,capability)
);
alter table brands_private.rehearsal_action_grants enable row level security;
revoke all on brands_private.rehearsal_action_grants from public,anon,authenticated,service_role;
create function brands_private.rehearsal_require_action(p_request_id uuid,p_action text)
returns void language plpgsql security definer set search_path=pg_catalog as $$
begin
 if auth.uid() is null or p_action is null or not exists(
 select 1 from brands_private.manufacturing_requests r join public.clients c on c.id=r.client_id
 join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active'
 join brands_private.rehearsal_pilot_switch sw on sw.tenant_id=t.id and sw.enabled
 join brands_private.rehearsal_action_grants g on g.tenant_id=t.id and g.actor_id=auth.uid() and g.capability=p_action
 join auth.users a on a.id=g.actor_id and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false)
 join public.users u on u.auth_user_id=a.id and u.is_active is true
 join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t.id and m.status='active'
 join public.tenant_access_roles ar on ar.tenant_id=t.id and ar.role_key=m.tenant_role and ar.is_active
 where r.id=p_request_id
 ) then raise exception 'Explicit manufacturing action authority required' using errcode='42501';end if;
end $$;
revoke all on function brands_private.rehearsal_require_action(uuid,text) from public,anon,authenticated,service_role;
-- Patch review-only RPCs, not existing live OPPS permission helpers.
-- For delegated operations the exact action gate replaces coarse admin/manager checks.
-- For financial actions retain the original inner checks; no finance authority expansion.
create function brands_private.rehearsal_patch_action(p_fn regprocedure,p_action text,p_delegate boolean)
returns void language plpgsql set search_path=pg_catalog as $$
declare d text;n text; anchor text; replacement text;
begin
 d:=pg_get_functiondef(p_fn);
 if p_action='manifest' then
  n:=replace(d,$old$ perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Quality authority required' using errcode='42501';end if;$old$,'');
  n:=replace(n,$old$ and m.tenant_role in ('owner','admin','manager')$old$,'');
 elsif p_action in ('inspect','pack','fulfil') then
  anchor:=case when p_action='fulfil' then ' v_manifest:=brands_private.rehearsal_quality_manifest(p_request_id,p_order_id);' else ' manifest:=brands_private.rehearsal_quality_manifest(p_request_id,p_order_id);' end;
  replacement:=case when p_action='fulfil' then $x$ perform brands_private.rehearsal_require_action(p_request_id,case p_kind when 'collection' then 'collect' when 'dispatch' then 'dispatch' when 'delivery' then 'delivery' else 'invalid' end);$x$ else format(' perform brands_private.rehearsal_require_action(p_request_id,%L);',p_action) end;
  n:=replace(d,anchor,replacement||chr(10)||anchor);
 else
  anchor:=' perform brands_private.require_preparation_reviewer();';
  n:=replace(d,anchor,format(' perform brands_private.rehearsal_require_action(p_request_id,%L);',p_action)||case when p_delegate then '' else chr(10)||anchor end);
  if p_delegate then
   n:=regexp_replace(n,$re$ if coalesce\(public\.current_user_app_role\(\),''\) not in \('admin','manager'\) then raise exception '[^']+' using errcode='42501';end if;$re$,'');
   n:=replace(n,$old$ and m.tenant_role in ('owner','admin','manager')$old$,'');
   if position('current_user_app_role()' in n)>0 or position('require_preparation_reviewer()' in n)>0 then raise exception 'Delegation patch anchor changed %',p_fn;end if;
  end if;
 end if;
 if n=d or (p_action<>'manifest' and position('rehearsal_require_action' in n)=0) or (p_action='manifest' and position('require_preparation_reviewer()' in n)>0) then raise exception 'Action patch anchor changed %',p_fn;end if;
 execute n;
end $$;
revoke all on function brands_private.rehearsal_patch_action(regprocedure,text,boolean) from public,anon,authenticated,service_role;

create function public.rehearse_brands_controlled_activation(p_request_id uuid,p_expected_revision uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; q public.opps_quotes; inv public.opps_invoices; o public.orders; report jsonb; item jsonb; component jsonb; products jsonb:='[]'; manifest jsonb:='[]'; lid text; oid uuid; ono text; unit_rate numeric; total numeric; mapped_total numeric; ledger_before jsonb; ledger_after jsonb; linked public.opps_invoices;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance access required' using errcode='42501';end if;
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients c on c.id=mr.client_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' where mr.id=p_request_id and public.can_access_tenant(t.id) for update of mr;
 if not found then raise exception 'Request unavailable' using errcode='42501';end if;
 select oq.* into q from brands_private.manufacturing_quote_links l join public.opps_quotes oq on oq.id=l.quote_id where l.request_id=r.id for update of oq;
 if q.id is null or q.accepted_revision_id is distinct from p_expected_revision or p_expected_revision is null then raise exception 'Accepted revision changed' using errcode='40001';end if;
 select * into inv from public.opps_invoices where id=q.converted_invoice_id and tenant_id=q.tenant_id and customer_id=q.customer_id and source_quote_id=q.id for update;
 if not found then raise exception 'Invoice missing' using errcode='40001';end if;
 if brands_private.manufacturing_financial_status(inv.id,inv.customer_id,inv.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Independent manual settlement review required' using errcode='42501';end if;
 if q.converted_order_id is not null then
 select * into o from public.orders where id=q.converted_order_id and tenant_id=q.tenant_id and client_id=q.customer_id and source_quote_id=q.id and source_invoice_id=inv.id;
 if not found or inv.source_order_id is distinct from o.id or o.source_metadata->>'brands_preparation_rehearsal' is distinct from 'true' or not exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=o.id and a.request_id=r.id and a.invoice_id=inv.id and a.quote_id=q.id and a.phase='frozen') then raise exception 'Existing order requires reconciliation' using errcode='40001';end if;
 return jsonb_build_object('order_id',o.id,'replayed',true);
 end if;
 if r.source_kind is distinct from 'catalogue' or r.snapshot->'manufacturing'->'printIds' is distinct from '[]'::jsonb or r.snapshot->'manufacturing'->'addonIds' is distinct from '[]'::jsonb or r.snapshot->'request_selection'->'print_ids' is distinct from '[]'::jsonb or r.snapshot->'request_selection'->'addon_ids' is distinct from '[]'::jsonb then raise exception 'Explicit catalogue blank selection required' using errcode='22023';end if;
 perform 1 from public.xlab_products where id=r.source_ref for share;
 perform 1 from public.inventory_products ip join brands_private.manufacturing_variant_maps m on m.inventory_product_id=ip.id join brands_private.manufacturing_quote_config_bindings b on b.request_id=m.request_id and b.configuration_revision=m.configuration_revision and b.mapping_revision=m.mapping_revision where m.request_id=r.id for share of ip;
 perform 1 from public.inventory_variants iv join brands_private.manufacturing_variant_maps m on exists(select 1 from jsonb_array_elements(m.mapping) x where x->>'variant_id'=iv.id::text) join brands_private.manufacturing_quote_config_bindings b on b.request_id=m.request_id and b.configuration_revision=m.configuration_revision and b.mapping_revision=m.mapping_revision where m.request_id=r.id order by iv.id for share of iv;
 report:=public.admin_get_brands_order_preparation(r.id);
 if report->>'preparation_checks_pass' is distinct from 'true' or report->>'scope' is distinct from 'blank_only' then raise exception 'Preparation incomplete' using errcode='40001';end if;
 if jsonb_array_length(report->'commercial_lines')<>1 then raise exception 'Single blank line pilot only' using errcode='22023';end if;
 item:=report->'commercial_lines'->0;unit_rate:=(item->>'rate')::numeric;total:=(report->>'accepted_total')::numeric;
 if item->>'role'<>'product' or coalesce((item->>'tax_percentage')::numeric,0)<>0 or coalesce((item->>'discount')::numeric,0)<>0 or (item->>'quantity')::numeric<>r.quantity or unit_rate*r.quantity<>total or (item->>'item_total')::numeric<>total then raise exception 'Commercial arithmetic outside pilot' using errcode='22023';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger_before from public.invoice_payments p where p.invoice_id=inv.id;
 for component in select value from jsonb_array_elements(report->'proposed_components') loop
 lid:=gen_random_uuid()::text;
 products:=products||jsonb_build_array(jsonb_build_object('line_id',lid,'line_role','product','name',item->>'item_name','size',component->>'size','colour',component->>'colour','quantity',component->'quantity','price',unit_rate,'unit_price',unit_rate,'line_total',unit_rate*(component->>'quantity')::numeric,'production_scope','blank_only','source','quote','source_metadata',jsonb_build_object('quote_line_number',item->'line_number','inventory_variant_id',component->>'inventory_variant_id','sku',component->>'sku')));
 manifest:=manifest||jsonb_build_array(component||jsonb_build_object('line_id',lid));
 end loop;
 select sum((x->>'line_total')::numeric) into mapped_total from jsonb_array_elements(products) x;
 if mapped_total is distinct from total then raise exception 'Split total mismatch';end if;
 oid:=gen_random_uuid();ono:='ORD-Q-'||upper(substr(replace(oid::text,'-',''),1,10));
 insert into brands_private.rehearsal_activation_receipts(request_id,quote_id,invoice_id,order_id,tenant_id,client_id,actor_id,accepted_revision_id,ledger_snapshot) values(r.id,q.id,inv.id,oid,q.tenant_id,q.customer_id,auth.uid(),q.accepted_revision_id,ledger_before);
 -- Deliberately NOT paid: the existing invoice ledger remains authoritative.
 -- No new payment reference, no inventory_item_id (legacy stock movement path).
 insert into public.orders(id,client_name,client_email,client_phone,client_id,tenant_id,order_number,status,pipeline_stage,priority,source,products,total_amount,deposit_paid,payment_status,print_type,production_detail_stage,production_hold_reason,source_quote_id,source_invoice_id,source_metadata,is_test,excluded_from_reports)
 values(oid,q.customer_name,q.customer_email,q.customer_phone,q.customer_id,q.tenant_id,ono,'confirmed','received','normal','opps',products,total,0,'reconciliation_required','none','preflight','Rollback rehearsal: independently reviewed manual settlement; stock and release unresolved',q.id,inv.id,jsonb_build_object('brands_preparation_rehearsal',true,'accepted_revision_id',q.accepted_revision_id,'request_id',r.id),true,true);
 for component in select value from jsonb_array_elements(manifest) loop
 insert into public.order_line_component_snapshots(tenant_id,order_id,line_id,component_type,label,quantity_per_unit,inventory_product_id,resolved_inventory_variant_id,artwork_revision_ids,created_by,breakdown_role)
 values(q.tenant_id,oid,component->>'line_id','blank_garment',component->>'sku',1,(component->>'inventory_product_id')::uuid,(component->>'inventory_variant_id')::uuid,'{}'::uuid[],auth.uid(),'base');
 end loop;
 linked:=public.link_invoice_to_order_relational(inv.id,oid,null);
 if linked.source_order_id is distinct from oid then raise exception 'Invoice link failed';end if;
 update public.opps_quotes set status='converted',converted_order_id=oid,updated_at=now(),updated_by=auth.uid() where id=q.id;
 insert into public.opps_quote_events(quote_id,tenant_id,revision_id,event_type,actor_kind,actor_user_id,metadata) values(q.id,q.tenant_id,q.accepted_revision_id,'converted','staff',auth.uid(),jsonb_build_object('order_id',oid,'order_number',ono,'invoice_link_status','linked','rehearsal',true));
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger_after from public.invoice_payments p where p.invoice_id=inv.id;
 if ledger_before is distinct from ledger_after then raise exception 'Ledger mutated';end if;
 if brands_private.manufacturing_financial_status(inv.id,inv.customer_id,inv.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Linked financial status changed';end if;
 update brands_private.rehearsal_activation_receipts set phase='frozen' where order_id=oid;
 return jsonb_build_object('order_id',oid,'replayed',false,'release_enabled',false);
end $$;
revoke all on function public.rehearse_brands_controlled_activation(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_controlled_activation(uuid,uuid) to authenticated;
select brands_private.rehearsal_patch_action('public.rehearse_brands_controlled_activation(uuid,uuid)'::regprocedure,'activate',false);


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
declare c uuid;t uuid;cat uuid;stamp timestamptz;rid uuid;iv public.inventory_variants;iv2 public.inventory_variants;
begin
 select client_id into c from brands_private.manufacturing_requests where id=current_setting('brands.test.rid')::uuid;
 select tenant_id into t from public.clients where id=c;
 select v.* into iv from public.inventory_variants v join public.inventory_products p on p.id=v.inventory_product_id and p.tenant_id=t and p.is_active where v.tenant_id=t and v.is_active limit 1;
 if iv.id is null then raise exception 'inventory fixture unavailable';end if;
 select * into iv2 from public.inventory_variants where tenant_id=t and inventory_product_id=iv.inventory_product_id and is_active and (lower(size_name),lower(colour_name))<>(lower(iv.size_name),lower(iv.colour_name)) order by id limit 1;
 if iv2.id is null then raise exception 'second distinct variant unavailable';end if;
 insert into public.xlab_products(name,category,is_active,show_in_xlab_shop) values('Mapping rehearsal blank','t-shirts',true,true) returning id,updated_at into cat,stamp;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 rid:=(public.submit_my_brands_direct_manufacturing_request('catalogue',cat,stamp,gen_random_uuid(),10,null,'','fixture','{}'::uuid[],'{}'::uuid[])->>'id')::uuid;
 update brands_private.manufacturing_requests set status='reviewing' where id=rid returning updated_at into stamp;
 perform set_config('brands.test.map_rid',rid::text,true);perform set_config('brands.test.map_stamp',stamp::text,true);perform set_config('brands.test.iv',iv.id::text,true);perform set_config('brands.test.ip',iv.inventory_product_id::text,true);perform set_config('brands.test.iv2',iv2.id::text,true);perform set_config('brands.test.rows',jsonb_build_array(jsonb_build_object('size',iv.size_name,'colour',iv.colour_name,'quantity',4),jsonb_build_object('size',iv2.size_name,'colour',iv2.colour_name,'quantity',6))::text,true);
end $inventory_fixture$;
set local role authenticated;
do $test$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; stamp timestamptz:=current_setting('brands.test.map_stamp')::timestamptz; iv uuid:=current_setting('brands.test.iv')::uuid; iv2 uuid:=current_setting('brands.test.iv2')::uuid; ip uuid:=current_setting('brands.test.ip')::uuid; rows jsonb:=current_setting('brands.test.rows')::jsonb; d jsonb; q uuid; inv uuid; key text:=gen_random_uuid()::text;
begin
 begin perform public.admin_get_brands_inventory_mapping(rid);raise exception 'merchant read';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 perform public.admin_save_brands_manufacturing_configuration(rid,0,'blank_only',jsonb_build_array(jsonb_build_object('size','Unmatched fixture size','colour',rows->0->>'colour','quantity',10)),'');
 begin perform public.admin_save_brands_inventory_mapping(rid,1,0,ip,array[iv],'Reviewed product equivalence');raise exception 'size mismatch accepted';exception when invalid_parameter_value then null;end;
 perform public.admin_save_brands_manufacturing_configuration(rid,1,'blank_only',rows,'');
 begin perform public.admin_save_brands_inventory_mapping(rid,1,0,ip,array[iv],'Reviewed product equivalence');raise exception 'old config accepted';exception when serialization_failure then null;end;
 d:=public.admin_save_brands_inventory_mapping(rid,2,0,ip,array[iv,iv2],'Reviewed product equivalence');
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
 d:=public.record_manual_invoice_payment(inv,1200,'PREP-'||key,now(),'eft','Rollback only',key);perform set_config('brands.test.payment_id',d->>'payment_id',true);
 d:=public.admin_get_brands_order_preparation(rid);
 if d->>'preparation_checks_pass'<>'true' or d->>'release_enabled'<>'false' or d->>'payment_provenance_verified'<>'false' or d->>'stock_reserved'<>'false' or d->>'order_created'<>'false' or d->'proposed_components'->0->>'inventory_variant_id'<>iv::text or d->'proposed_components'->0->>'component_type'<>'blank_garment' or (d->>'accepted_total')::numeric<>1200 or d->>'ledger_entry_count'<>'1' then raise exception 'paid manifest mismatch %',d;end if;
 begin perform public.convert_quote_to_order(q);raise exception 'order released';exception when insufficient_privilege then null;end;
 perform set_config('brands.test.order_quote',q::text,true);perform set_config('brands.test.order_invoice',inv::text,true);perform set_config('brands.test.order_revision',d->>'accepted_revision_id',true);
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_order_preparation(rid);raise exception 'merchant manifest';exception when insufficient_privilege then null;end;

end $test$;
reset role;


do $second$
declare u uuid;t uuid;
begin
 select c.tenant_id into t from public.clients c join brands_private.manufacturing_requests r on r.client_id=c.id where r.id=current_setting('brands.test.map_rid')::uuid;
 select a.id into u from auth.users a join public.users x on x.auth_user_id=a.id and x.is_active and x.role in ('admin','manager','finance_admin','finance') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and a.id<>current_setting('brands.test.staff')::uuid limit 1;
 if u is null then raise exception 'Second reviewer unavailable';end if;perform set_config('brands.test.second',u::text,true);
end $second$;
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


-- Test-only grants for baseline reviewers. No grant or role changes survive rollback.
insert into brands_private.rehearsal_action_grants(tenant_id,actor_id,capability)
select distinct m.tenant_id,a.id,c.capability from auth.users a join public.users u on u.auth_user_id=a.id and u.is_active and u.role in ('admin','manager','finance_admin','finance') join public.tenant_memberships m on m.auth_user_id=a.id and m.status='active' join public.tenants t on t.id=m.tenant_id and t.slug='joint-x' cross join unnest(array['activate','purchase.draft','purchase.approve','purchase.confirm','receive','allocate','release','pick','inspect','pack','dispatch','collect','delivery','count']) c(capability);
do $delegate_fixture$
declare u uuid;t uuid;
begin
 select id into t from public.tenants where slug='joint-x' and status='active';
 select a.id into u from auth.users a join public.users x on x.auth_user_id=a.id and x.is_active and x.role='staff' join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' join public.tenant_access_roles ar on ar.tenant_id=t and ar.role_key=m.tenant_role and ar.is_active where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) limit 1;
 if u is null then raise exception 'Delegated staff fixture missing';end if;
 perform set_config('brands.test.delegated',u::text,true);
 insert into brands_private.rehearsal_action_grants(tenant_id,actor_id,capability) values(t,u,'inspect');
end $delegate_fixture$;
do $pilot_off$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; t uuid;
begin
 select c.tenant_id into t from brands_private.manufacturing_requests r join public.clients c on c.id=r.client_id where r.id=rid;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 begin perform brands_private.rehearsal_require_action(rid,'activate');raise exception 'Absent switch enabled pilot';exception when insufficient_privilege then null;end;
 insert into brands_private.rehearsal_pilot_switch(tenant_id) values(t);
 begin perform brands_private.rehearsal_require_action(rid,'activate');raise exception 'Default switch enabled pilot';exception when insufficient_privilege then null;end;
 update brands_private.rehearsal_pilot_switch set enabled=true where tenant_id=t;
 perform brands_private.rehearsal_require_action(rid,'activate');
end $pilot_off$;
set local role authenticated;
do $activate$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;rev uuid:=current_setting('brands.test.order_revision')::uuid;i uuid:=current_setting('brands.test.order_invoice')::uuid;d jsonb;o uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 begin perform public.rehearse_brands_controlled_activation(rid,rev);raise exception 'Unreviewed activation';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 d:=public.admin_review_brands_payment_evidence(rid,current_setting('brands.test.payment_id')::uuid,0,'manual_evidence_reviewed','Fixture bank entry','Independent rollback check');
 if d->>'manual_review_complete' is distinct from 'true' then raise exception 'Manual review failed';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_controlled_activation(rid,rev);raise exception 'Customer activation';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.rehearse_brands_controlled_activation(rid,rev);o:=(d->>'order_id')::uuid;
 if o is null or d->>'release_enabled' is distinct from 'false' or public.rehearse_brands_controlled_activation(rid,rev)->>'order_id' is distinct from o::text then raise exception 'Activation replay';end if;
 perform set_config('brands.test.created_order',o::text,true);
end $activate$;
reset role;
do $assert$
declare o uuid:=current_setting('brands.test.created_order')::uuid;i uuid:=current_setting('brands.test.order_invoice')::uuid;
begin
 if not exists(select 1 from brands_private.rehearsal_activation_receipts where order_id=o and phase='frozen') or not exists(select 1 from public.orders where id=o and status='confirmed' and payment_status='reconciliation_required' and total_amount=1200 and is_test and excluded_from_reports) or (select count(*) from public.order_line_component_snapshots where order_id=o and component_type='blank_garment' and cardinality(artwork_revision_ids)=0)<>2 or (select count(*) from public.invoice_payments where invoice_id=i)<>1 or exists(select 1 from public.inventory_variant_reservations where order_id=o) or exists(select 1 from public.inventory_movements where related_order_id=o) then raise exception 'Activation invariants';end if;
 begin update public.orders set status='in_production' where id=o;raise exception 'Production release';exception when insufficient_privilege then null;end;
 begin update public.orders set source_quote_id=null,source_invoice_id=null where id=o;raise exception 'Unlink';exception when insufficient_privilege then null;end;
 begin update public.opps_invoices set source_order_id=null where id=i;raise exception 'Invoice unlink';exception when insufficient_privilege then null;end;
 begin delete from public.orders where id=o;raise exception 'Delete';exception when insufficient_privilege then null;end;
end $assert$;

do $spec_lock$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;oid uuid:=current_setting('brands.test.created_order')::uuid;qid uuid:=current_setting('brands.test.order_quote')::uuid;iid uuid:=current_setting('brands.test.order_invoice')::uuid;rev uuid:=current_setting('brands.test.order_revision')::uuid; s public.order_line_component_snapshots; command text; commands text[]; old_manifest jsonb;
begin
 select * into strict s from public.order_line_component_snapshots where order_id=oid order by id limit 1;
 select jsonb_agg(to_jsonb(x) order by x.id) into old_manifest from public.order_line_component_snapshots x where x.order_id=oid;
 perform set_config('brands.test.lock_manifest',old_manifest::text,true);
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 commands:=array[
 format('update brands_private.manufacturing_requests set quantity=quantity+1 where id=%L',rid),
 format('update brands_private.manufacturing_configurations set notes=%L where request_id=%L','Changed accepted notes',rid),
 format('insert into brands_private.manufacturing_configurations(request_id,revision,scope,quantities,notes,created_by) select request_id,revision+100,scope,quantities,notes,created_by from brands_private.manufacturing_configurations where request_id=%L order by revision desc limit 1',rid),
 format('update brands_private.manufacturing_variant_maps set mapping=%L::jsonb where request_id=%L','[]',rid),
 format('delete from brands_private.manufacturing_quote_config_bindings where request_id=%L',rid),
 format('delete from brands_private.manufacturing_quote_links where request_id=%L',rid),
 format('update public.opps_quotes set total=total+1 where id=%L',qid),
 format('update public.opps_quotes set accepted_revision_id=null where id=%L',qid),
 format('update public.opps_quote_revisions set snapshot=%L::jsonb where id=%L','{}',rev),
 format('update public.opps_quote_items set quantity=quantity+1 where quote_id=%L',qid),
 format('update public.opps_invoices set total=total+1 where id=%L',iid),
 format('update public.opps_invoices set shipping_charge=shipping_charge+1 where id=%L',iid),
 format('update public.opps_invoice_items set quantity=quantity+1 where invoice_id=%L',iid),
 format('update public.order_line_component_snapshots set quantity_per_unit=quantity_per_unit+1 where id=%L',s.id),
 format('update public.order_line_component_snapshots set is_current=false where id=%L',s.id),
 format('update public.order_line_component_snapshots set resolved_inventory_variant_id=null where id=%L',s.id),
 format('delete from public.order_line_component_snapshots where id=%L',s.id),
 format('insert into public.order_line_component_snapshots(tenant_id,order_id,line_id,component_type,label,quantity_per_unit,inventory_product_id,resolved_inventory_variant_id,artwork_revision_ids,created_by,breakdown_role) select tenant_id,order_id,line_id,component_type,label,quantity_per_unit,inventory_product_id,resolved_inventory_variant_id,artwork_revision_ids,created_by,breakdown_role from public.order_line_component_snapshots where id=%L',s.id)
 ];
 foreach command in array commands loop
  begin execute command;raise exception 'Mutation not blocked: %',command;
  exception when insufficient_privilege then if sqlerrm<>'Accepted manufacturing specification locked' then raise;end if;end;
 end loop;
 -- Real noncommercial sharing action is allowed and rolled back within the test.
 begin
  update public.opps_quotes set public_visible=false,share_revoked_at=clock_timestamp() where id=qid;
  if not exists(select 1 from public.opps_quotes where id=qid and not public_visible and share_revoked_at is not null) then raise exception 'Share revocation failed';end if;
  raise exception using errcode='P0002',message='Share revocation verified';
 exception when no_data_found then if sqlerrm<>'Share revocation verified' then raise;end if;end;
 if old_manifest is distinct from (select jsonb_agg(to_jsonb(x) order by x.id) from public.order_line_component_snapshots x where x.order_id=oid) then raise exception 'Manifest changed';end if;
end $spec_lock$;


set local role anon;
do $anon$ begin begin perform public.rehearse_brands_controlled_activation(null,null);raise exception 'anon activation';exception when insufficient_privilege then null;end;end $anon$;
reset role;

do $unknown$ declare d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_brands_stock_preparation(current_setting('brands.test.map_rid')::uuid);
 if jsonb_array_length(d->'rows')<>2 or d->>'verified_stock_coverage'<>'false' or exists(select 1 from jsonb_array_elements(d->'rows') x where x->>'status'<>'stock_unverified' or x->>'shortage_qty' is not null) then raise exception 'Unknown stock %',d;end if;
end $unknown$;
update public.inventory_variants set on_hand_qty=3,balance_verified_at=now() where id=current_setting('brands.test.iv')::uuid;
update public.inventory_variants set on_hand_qty=10,balance_verified_at=now() where id=current_setting('brands.test.iv2')::uuid;
set local role authenticated;
do $short$
declare d jsonb;x jsonb;y jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_brands_stock_preparation(current_setting('brands.test.map_rid')::uuid);
 select value into x from jsonb_array_elements(d->'rows') where value->>'variant_id'=current_setting('brands.test.iv');
 select value into y from jsonb_array_elements(d->'rows') where value->>'variant_id'=current_setting('brands.test.iv2');
 if x->>'status' is distinct from 'purchase_review' or (x->>'shortage_qty')::numeric is distinct from 1::numeric or y->>'status' is distinct from 'stock_available' or d->>'all_reserved'<>'false' or d->>'release_enabled'<>'false' then raise exception 'Shortage %',d;end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_stock_preparation(current_setting('brands.test.map_rid')::uuid);raise exception 'Customer stock read';exception when insufficient_privilege then null;end;
end $short$;
reset role;
update public.inventory_variants set on_hand_qty=4,balance_verified_at=now() where id=current_setting('brands.test.iv')::uuid;
do $enough$ declare d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_brands_stock_preparation(current_setting('brands.test.map_rid')::uuid);
 if d->>'verified_stock_coverage' is distinct from 'true' or d->>'all_reserved' is distinct from 'false' then raise exception 'Coverage %',d;end if;
end $enough$;
update public.inventory_variants set balance_verified_at=now()-interval '25 hours' where id=current_setting('brands.test.iv')::uuid;
do $stale$ declare d jsonb;
begin
 d:=public.admin_get_brands_stock_preparation(current_setting('brands.test.map_rid')::uuid);
 if d->>'verified_stock_coverage'<>'false' or not exists(select 1 from jsonb_array_elements(d->'rows') x where x->>'status'='stock_count_stale' and x->>'shortage_qty' is null) then raise exception 'Stale count %',d;end if;
 if exists(select 1 from public.inventory_variant_reservations where order_id=current_setting('brands.test.created_order')::uuid) or exists(select 1 from public.purchase_orders where linked_order_id=current_setting('brands.test.created_order')::uuid) or exists(select 1 from public.inventory_movements where related_order_id=current_setting('brands.test.created_order')::uuid) then raise exception 'Unexpected writes';end if;
end $stale$;
set local role anon;
do $anonstock$ begin begin perform public.admin_get_brands_stock_preparation(null);raise exception 'Anon stock';exception when insufficient_privilege then null;end;end $anonstock$;
reset role;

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
select brands_private.rehearsal_patch_action('public.rehearse_brands_draft_purchase(uuid,uuid,uuid,jsonb,text)'::regprocedure,'purchase.draft',false);

update public.inventory_variants set on_hand_qty=1,balance_verified_at=now() where id=current_setting('brands.test.iv')::uuid;
update public.inventory_variants set on_hand_qty=10,balance_verified_at=now() where id=current_setting('brands.test.iv2')::uuid;
do $supplier$
declare o public.orders;v public.inventory_variants;sup uuid;sp uuid;sv uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 select * into o from public.orders where id=current_setting('brands.test.created_order')::uuid;
 select * into v from public.inventory_variants where id=current_setting('brands.test.iv')::uuid;
 insert into public.suppliers(tenant_id,name,type) values(o.tenant_id,'Brands rollback supplier','blanks') returning id into sup;
 insert into public.inventory_supplier_products(tenant_id,inventory_product_id,supplier_id,official_product_name,compatibility_status,approved_by,approved_at) values(o.tenant_id,v.inventory_product_id,sup,'Rollback exact blank','exact',auth.uid(),now()) returning id into sp;
 insert into public.inventory_supplier_variants(tenant_id,inventory_supplier_product_id,inventory_variant_id,supplier_sku,official_colour_name,official_size_name,unit_cost) values(o.tenant_id,sp,v.id,'BR-ROLLBACK-SKU',v.colour_name,v.size_name,105) returning id into sv;
 perform set_config('brands.test.purchase_supplier',sup::text,true);perform set_config('brands.test.purchase_choice',jsonb_build_array(jsonb_build_object('variant_id',v.id,'supplier_variant_id',sv,'unit_cost_cents',10500,'quantity',3))::text,true);
end $supplier$;
set local role authenticated;
do $purchase$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;su uuid:=current_setting('brands.test.purchase_supplier')::uuid;c jsonb:=current_setting('brands.test.purchase_choice')::jsonb;d jsonb;pid uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_draft_purchase(rid,o,su,c,'Fixture confirmed quote');raise exception 'customer purchase';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 begin perform public.rehearse_brands_draft_purchase(rid,o,su,jsonb_set(c,'{0,quantity}','2'),'Fixture confirmed quote');raise exception 'excess quantity';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_draft_purchase(rid,o,su,jsonb_set(c,'{0,unit_cost_cents}','10600'),'Fixture confirmed quote');raise exception 'changed cost';exception when serialization_failure then null;end;
 d:=public.rehearse_brands_draft_purchase(rid,o,su,c,'Fixture confirmed quote');pid:=(d->>'purchase_order_id')::uuid;
 if pid is null or (d->>'subtotal')::numeric is distinct from 315::numeric or d->>'approval_enabled' is distinct from 'false' then raise exception 'Draft result %',d;end if;
 d:=public.rehearse_brands_draft_purchase(rid,o,su,c,'Fixture confirmed quote');
 if d->>'purchase_order_id' is distinct from pid::text or d->>'replayed' is distinct from 'true' then raise exception 'Draft replay';end if;
 perform set_config('brands.test.purchase_id',pid::text,true);
end $purchase$;
reset role;
do $assert_po$
declare p uuid:=current_setting('brands.test.purchase_id')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;
begin
 if (select count(*) from public.purchase_orders where linked_order_id=o)<>1 or not exists(select 1 from public.purchase_orders where id=p and status='draft' and total_amount=315 and jsonb_array_length(items)=1 and items->0->>'quantity'='3') or exists(select 1 from public.inventory_variant_reservations where order_id=o) or exists(select 1 from public.inventory_movements where related_order_id=o) then raise exception 'Purchasing invariant';end if;
 begin update public.purchase_orders set status='approved' where id=p;raise exception 'approval bypass';exception when insufficient_privilege then null;end;
 begin update public.purchase_orders set status='received' where id=p;raise exception 'receiving bypass';exception when insufficient_privilege then null;end;
 begin delete from public.purchase_orders where id=p;raise exception 'delete bypass';exception when insufficient_privilege then null;end;
end $assert_po$;
set local role anon;
do $anon_po$ begin begin perform public.rehearse_brands_draft_purchase(null,null,null,null,null);raise exception 'anon purchase';exception when insufficient_privilege then null;end;end $anon_po$;
reset role;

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
select brands_private.rehearsal_patch_action('public.rehearse_brands_approve_purchase(uuid,uuid,uuid,numeric,text,text)'::regprocedure,'purchase.approve',false);


set local role authenticated;
do $approval$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_approve_purchase(rid,o,p,315,'Fixture confirmed quote','Independent fixture approval'); raise exception 'customer approval bypass';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 begin perform public.rehearse_brands_approve_purchase(rid,o,p,315,'Fixture confirmed quote','Independent fixture approval');raise exception 'self approval bypass';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 begin perform public.rehearse_brands_approve_purchase(rid,o,p,316,'Fixture confirmed quote','Independent fixture approval');raise exception 'incorrect total accepted';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_approve_purchase(rid,o,p,315,'Wrong confirmed quote','Independent fixture approval');raise exception 'incorrect quote accepted';exception when serialization_failure then null;end;
 begin update public.purchase_orders set status='approved' where id=p;raise exception 'direct approval bypass';exception when insufficient_privilege then null;end;
end $approval$;
reset role;
do $stale$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; sv uuid:=(current_setting('brands.test.purchase_choice')::jsonb->0->>'supplier_variant_id')::uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 begin
  update public.inventory_variants set on_hand_qty=4,balance_verified_at=now() where id=current_setting('brands.test.iv')::uuid;
  perform public.rehearse_brands_approve_purchase(rid,o,p,315,'Fixture confirmed quote','Independent fixture approval');
  raise exception 'changed shortage accepted';
 exception when serialization_failure then if sqlerrm not in ('Shortage changed','Stock review required') then raise;end if;end;
 begin
  update public.inventory_supplier_variants set unit_cost=106 where id=sv;
  perform public.rehearse_brands_approve_purchase(rid,o,p,315,'Fixture confirmed quote','Independent fixture approval');
  raise exception 'changed supplier price accepted';
 exception when serialization_failure then if sqlerrm<>'Supplier mapping or cost changed' then raise;end if;end;
end $stale$;
set local role authenticated;
do $approve$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 d:=public.rehearse_brands_approve_purchase(rid,o,p,315,'Fixture confirmed quote','Independent fixture approval');
 if d->>'status' is distinct from 'approved' or d->>'replayed' is distinct from 'false' or d->>'receiving_enabled' is distinct from 'false' or d->>'release_enabled' is distinct from 'false' or d->>'supplier_dispatch_enabled' is distinct from 'false' then raise exception 'Approval response %',d;end if;
 d:=public.rehearse_brands_approve_purchase(rid,o,p,315,'Fixture confirmed quote','Independent fixture approval');
 if d->>'purchase_order_id' is distinct from p::text or d->>'replayed' is distinct from 'true' then raise exception 'Approval replay';end if;
 begin perform public.rehearse_brands_approve_purchase(rid,o,p,315,'Fixture confirmed quote','Changed approval reason');raise exception 'Changed replay accepted';exception when serialization_failure then null;end;
end $approve$;
reset role;
do $assert_approval$
declare p uuid:=current_setting('brands.test.purchase_id')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid;
begin
 if not exists(select 1 from public.purchase_orders where id=p and status='approved' and total=315 and received_date is null and linked_order_id=o)
 or (select count(*) from brands_private.rehearsal_purchase_approvals where po_id=p and phase='frozen' and approver_id=current_setting('brands.test.second')::uuid and draft_actor_id=current_setting('brands.test.staff')::uuid and approved_total=315)<>1
 or exists(select 1 from public.inventory_movements where related_order_id=o) or exists(select 1 from public.inventory_variant_reservations where order_id=o)
 or not exists(select 1 from public.orders where id=o and status='confirmed' and is_test and excluded_from_reports) then raise exception 'Approval invariant';end if;
 begin update public.purchase_orders set status='ordered' where id=p;raise exception 'dispatch bypass';exception when insufficient_privilege then null;end;
 begin update public.purchase_orders set status='received' where id=p;raise exception 'receipt bypass';exception when insufficient_privilege then null;end;
 begin update public.purchase_orders set total=106 where id=p;raise exception 'price mutation';exception when insufficient_privilege then null;end;
 begin delete from public.purchase_orders where id=p;raise exception 'deletion bypass';exception when insufficient_privilege then null;end;
end $assert_approval$;
set local role anon;
do $anon_approval$ begin begin perform public.rehearse_brands_approve_purchase(null,null,null,null,null,null);raise exception 'anonymous approval';exception when insufficient_privilege then null;end;end $anon_approval$;
reset role;

-- REVIEW ONLY. Apply after purchase approval inside BEGIN/ROLLBACK.
-- Record staff attestation of supplier acceptance; this command never sends an order or pays a supplier.
create table brands_private.rehearsal_supplier_confirmations(
 po_id uuid primary key references public.purchase_orders(id),
 order_id uuid not null unique references public.orders(id),
 tenant_id uuid not null, supplier_id uuid not null, actor_id uuid not null,
 approver_id uuid not null check(actor_id<>approver_id),
 quote_reference text not null, supplier_reference text not null,
 evidence text not null, confirmed_total numeric(14,2) not null check(confirmed_total>0),
 items jsonb not null, order_date date not null, expected_delivery date not null check(expected_delivery>=order_date),
 confirmed_at timestamptz not null default clock_timestamp(),
 phase text not null check(phase in ('authorizing','frozen'))
);
create unique index rehearsal_supplier_reference_unique on brands_private.rehearsal_supplier_confirmations(tenant_id,supplier_id,lower(supplier_reference));
alter table brands_private.rehearsal_supplier_confirmations enable row level security;
revoke all on brands_private.rehearsal_supplier_confirmations from public,anon,authenticated,service_role;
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
   if tg_op='UPDATE' and old.status='approved' and new.status='ordered'
    and (to_jsonb(new)-'status'-'updated_at'-'order_date'-'expected_date'-'expected_delivery')=(to_jsonb(old)-'status'-'updated_at'-'order_date'-'expected_date'-'expected_delivery')
    and exists(select 1 from brands_private.rehearsal_supplier_confirmations sc
      join brands_private.rehearsal_purchase_approvals ap on ap.po_id=sc.po_id
      join brands_private.rehearsal_purchase_receipts r on r.po_id=sc.po_id
      where sc.po_id=old.id and sc.order_id=old.linked_order_id and sc.tenant_id=old.tenant_id
      and sc.supplier_id=old.supplier_id and sc.actor_id=auth.uid() and sc.phase='authorizing'
      and ap.phase='frozen' and r.phase='frozen' and sc.actor_id<>ap.approver_id
      and sc.items=old.items and sc.confirmed_total=old.total and sc.quote_reference=r.quote_reference
      and new.order_date=sc.order_date and new.expected_date=sc.expected_delivery and new.expected_delivery=sc.expected_delivery) then return new;end if;
   raise exception 'Brands purchase held' using errcode='42501';
  end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.linked_order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.id and r.order_id=new.linked_order_id and r.tenant_id=new.tenant_id and r.supplier_id=new.supplier_id and r.actor_id=auth.uid() and r.phase='creating' and new.status='draft' and new.items=r.items and new.subtotal=r.subtotal and new.total=r.subtotal and new.total_amount=r.subtotal and new.tax=0 and not new.is_archived and new.received_date is null) then raise exception 'Brands purchase draft authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;


create function public.rehearse_brands_confirm_supplier_order(p_request_id uuid,p_order_id uuid,p_po_id uuid,p_expected_total numeric,p_quote_reference text,p_supplier_reference text,p_expected_delivery date,p_evidence text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; r brands_private.rehearsal_purchase_receipts; ap brands_private.rehearsal_purchase_approvals; sc brands_private.rehearsal_supplier_confirmations; o public.orders; i public.opps_invoices; po public.purchase_orders; su public.suppliers; sv public.inventory_supplier_variants; sp public.inventory_supplier_products; d jsonb; item jsonb; ledger jsonb; n int; today date:=(clock_timestamp() at time zone 'Africa/Johannesburg')::date;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Purchasing confirmation access required' using errcode='42501';end if;
 if p_po_id is null or p_expected_total is null or p_expected_total<=0 or char_length(btrim(coalesce(p_quote_reference,''))) not between 8 and 160 or char_length(btrim(coalesce(p_supplier_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 or p_expected_delivery is null then raise exception 'Invalid supplier confirmation' using errcode='22023';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found then raise exception 'Activation unavailable' using errcode='42501';end if;
 if not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant approval required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and status='confirmed' and is_test and excluded_from_reports for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=i.id;
 if ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into r from brands_private.rehearsal_purchase_receipts where order_id=o.id and request_id=p_request_id and po_id=p_po_id and tenant_id=o.tenant_id and phase='frozen' for update;
 if not found then raise exception 'Purchase draft unavailable' using errcode='42501';end if;
 select z.* into po from public.purchase_orders z where z.id=r.po_id and z.linked_order_id=o.id and z.tenant_id=o.tenant_id and z.supplier_id=r.supplier_id and z.supplier_ids=array[r.supplier_id] and not z.is_archived and z.received_date is null and z.items=r.items and z.total=r.subtotal and z.subtotal=r.subtotal and z.total_amount=r.subtotal and z.tax=0 for update;
 if not found or r.subtotal is distinct from p_expected_total or r.quote_reference is distinct from btrim(p_quote_reference) then raise exception 'Purchase confirmation changed' using errcode='40001';end if;

 select * into ap from brands_private.rehearsal_purchase_approvals where po_id=r.po_id and order_id=o.id and tenant_id=o.tenant_id and phase='frozen' and draft_actor_id=r.actor_id and approved_total=r.subtotal and items=r.items and quote_reference=r.quote_reference for update;
 if not found or ap.approver_id=auth.uid() then raise exception 'Independent supplier confirmation requires approved purchase' using errcode='42501';end if;
 select * into sc from brands_private.rehearsal_supplier_confirmations where po_id=r.po_id for update;
 if found then
  if sc.phase<>'frozen' or po.status<>'ordered' or sc.actor_id<>auth.uid() or sc.approver_id<>ap.approver_id or sc.tenant_id<>o.tenant_id or sc.supplier_id<>r.supplier_id or sc.order_id<>o.id or sc.supplier_reference is distinct from btrim(p_supplier_reference) or sc.evidence is distinct from btrim(p_evidence) or sc.expected_delivery is distinct from p_expected_delivery or po.expected_delivery is distinct from sc.expected_delivery or po.expected_date is distinct from sc.expected_delivery or po.order_date is distinct from sc.order_date or sc.confirmed_total is distinct from po.total or sc.items is distinct from po.items or sc.quote_reference is distinct from r.quote_reference then raise exception 'Existing confirmation requires review' using errcode='40001';end if;
  return jsonb_build_object('purchase_order_id',po.id,'status','ordered','replayed',true,'supplier_reference',sc.supplier_reference,'expected_delivery',sc.expected_delivery,'receiving_enabled',false,'release_enabled',false);
 end if;
 if po.status<>'approved' then raise exception 'Approved purchase required' using errcode='40001';end if;
 if p_expected_delivery<today or p_expected_delivery>today+365 then raise exception 'Invalid expected delivery' using errcode='22023';end if;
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

 insert into brands_private.rehearsal_supplier_confirmations(po_id,order_id,tenant_id,supplier_id,actor_id,approver_id,quote_reference,supplier_reference,evidence,confirmed_total,items,order_date,expected_delivery,phase)
 values(po.id,o.id,o.tenant_id,r.supplier_id,auth.uid(),ap.approver_id,r.quote_reference,btrim(p_supplier_reference),btrim(p_evidence),r.subtotal,r.items,today,p_expected_delivery,'authorizing');
 update public.purchase_orders set status='ordered',order_date=today,expected_date=p_expected_delivery,expected_delivery=p_expected_delivery,updated_at=clock_timestamp() where id=po.id and status='approved' returning * into po;
 if not found or po.status<>'ordered' then raise exception 'Confirmation transition failed' using errcode='40001';end if;
 update brands_private.rehearsal_supplier_confirmations set phase='frozen' where po_id=po.id;
 return jsonb_build_object('purchase_order_id',po.id,'status','ordered','replayed',false,'supplier_reference',btrim(p_supplier_reference),'expected_delivery',p_expected_delivery,'confirmed_total',r.subtotal,'receiving_enabled',false,'release_enabled',false);
end $$;
revoke all on function public.rehearse_brands_confirm_supplier_order(uuid,uuid,uuid,numeric,text,text,date,text) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_confirm_supplier_order(uuid,uuid,uuid,numeric,text,text,date,text) to authenticated;
select brands_private.rehearsal_patch_action('public.rehearse_brands_confirm_supplier_order(uuid,uuid,uuid,numeric,text,text,date,text)'::regprocedure,'purchase.confirm',false);


set local role authenticated;
do $confirmation$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; eta date:=(clock_timestamp() at time zone 'Africa/Johannesburg')::date+3; d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta,'Fixture supplier email confirmation');raise exception 'customer confirmation bypass';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta,'Fixture supplier email confirmation');raise exception 'approver confirmation bypass';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,316,'Fixture confirmed quote','BR-TEST-SUP-01',eta,'Fixture supplier email confirmation');raise exception 'changed total accepted';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Wrong supplier quotation','BR-TEST-SUP-01',eta,'Fixture supplier email confirmation');raise exception 'changed quote accepted';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta-4,'Fixture supplier email confirmation');raise exception 'past delivery accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','',eta,'Fixture supplier email confirmation');raise exception 'missing reference accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta,'');raise exception 'missing evidence accepted';exception when invalid_parameter_value then null;end;
 begin update public.purchase_orders set status='ordered' where id=p;raise exception 'direct ordered bypass';exception when insufficient_privilege then null;end;
end $confirmation$;
reset role;
do $stale_confirmation$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; sv uuid:=(current_setting('brands.test.purchase_choice')::jsonb->0->>'supplier_variant_id')::uuid; eta date:=(clock_timestamp() at time zone 'Africa/Johannesburg')::date+3;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 begin
  update public.inventory_variants set on_hand_qty=4,balance_verified_at=now() where id=current_setting('brands.test.iv')::uuid;
  perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta,'Fixture supplier email confirmation');
  raise exception 'stale shortage accepted';
 exception when serialization_failure then if sqlerrm not in ('Shortage changed','Stock review required') then raise;end if;end;
 begin
  update public.inventory_supplier_variants set unit_cost=106 where id=sv;
  perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta,'Fixture supplier email confirmation');
  raise exception 'stale price accepted';
 exception when serialization_failure then if sqlerrm<>'Supplier mapping or cost changed' then raise;end if;end;
end $stale_confirmation$;
set local role authenticated;
do $ordered$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; eta date:=(clock_timestamp() at time zone 'Africa/Johannesburg')::date+3; d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta,'Fixture supplier email confirmation');
 if d->>'status' is distinct from 'ordered' or d->>'replayed' is distinct from 'false' or d->>'receiving_enabled' is distinct from 'false' or d->>'release_enabled' is distinct from 'false' or d->>'supplier_reference' is distinct from 'BR-TEST-SUP-01' or d->>'expected_delivery' is distinct from eta::text then raise exception 'Confirmation result %',d;end if;
 d:=public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta,'Fixture supplier email confirmation');
 if d->>'purchase_order_id' is distinct from p::text or d->>'replayed' is distinct from 'true' then raise exception 'Confirmation replay';end if;
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-02',eta,'Fixture supplier email confirmation');raise exception 'changed reference replay';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_confirm_supplier_order(rid,o,p,315,'Fixture confirmed quote','BR-TEST-SUP-01',eta+1,'Fixture supplier email confirmation');raise exception 'changed delivery replay';exception when serialization_failure then null;end;
end $ordered$;
reset role;
do $assert_ordered$
declare p uuid:=current_setting('brands.test.purchase_id')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; eta date:=(clock_timestamp() at time zone 'Africa/Johannesburg')::date+3;
begin
 if not exists(select 1 from public.purchase_orders where id=p and status='ordered' and total=315 and received_date is null and linked_order_id=o and expected_delivery=eta and expected_date=eta)
 or (select count(*) from brands_private.rehearsal_supplier_confirmations where po_id=p and phase='frozen' and actor_id=current_setting('brands.test.staff')::uuid and approver_id=current_setting('brands.test.second')::uuid and confirmed_total=315 and supplier_reference='BR-TEST-SUP-01')<>1
 or exists(select 1 from public.inventory_movements where related_order_id=o) or exists(select 1 from public.inventory_variant_reservations where order_id=o)
 or not exists(select 1 from public.orders where id=o and status='confirmed' and is_test and excluded_from_reports) then raise exception 'Supplier confirmation invariant';end if;
 begin update public.purchase_orders set status='partial' where id=p;raise exception 'partial receipt bypass';exception when insufficient_privilege then null;end;
 begin update public.purchase_orders set status='received' where id=p;raise exception 'receipt bypass';exception when insufficient_privilege then null;end;
 begin update public.purchase_orders set expected_delivery=eta+1 where id=p;raise exception 'ETA mutation';exception when insufficient_privilege then null;end;
 begin delete from public.purchase_orders where id=p;raise exception 'deletion bypass';exception when insufficient_privilege then null;end;
end $assert_ordered$;
set local role anon;
do $anon_confirmation$ begin begin perform public.rehearse_brands_confirm_supplier_order(null,null,null,null,null,null,null,null);raise exception 'anonymous confirmation';exception when insufficient_privilege then null;end;end $anon_confirmation$;
reset role;

-- REVIEW ONLY; after supplier confirmation; staging rollback only.
-- Fixed pilot location, exact ordered SKUs, no replacements, payment, allocation or production release.
create table brands_private.rehearsal_goods_receipts(
 id uuid primary key, po_id uuid not null references public.purchase_orders(id),
 order_id uuid not null references public.orders(id), tenant_id uuid not null, supplier_id uuid not null,
 actor_id uuid not null, delivery_reference text not null, evidence text not null,
 location text not null check(location='Joint X staging receiving'), input_lines jsonb not null,
 result_status text not null check(result_status in ('partial','received')),
 completed_date date, phase text not null check(phase in ('posting','frozen')),
 created_at timestamptz not null default clock_timestamp(),
 check((result_status='received')=(completed_date is not null))
);
create unique index rehearsal_goods_delivery_unique on brands_private.rehearsal_goods_receipts(tenant_id,supplier_id,lower(delivery_reference));
create table brands_private.rehearsal_goods_receipt_lines(
 receipt_id uuid not null references brands_private.rehearsal_goods_receipts(id),
 variant_id uuid not null references public.inventory_variants(id),
 supplier_variant_id uuid not null references public.inventory_supplier_variants(id),
 supplier_product_id uuid not null references public.inventory_supplier_products(id),
 inventory_product_id uuid not null references public.inventory_products(id),
 accepted_qty integer not null check(accepted_qty>=0), damaged_qty integer not null check(damaged_qty>=0),
 before_qty numeric not null, after_qty numeric not null,
 movement_id uuid unique, primary key(receipt_id,variant_id),
 check(accepted_qty+damaged_qty>0),check(after_qty=before_qty+accepted_qty),
 check((accepted_qty>0)=(movement_id is not null))
);
alter table brands_private.rehearsal_goods_receipts enable row level security;
alter table brands_private.rehearsal_goods_receipt_lines enable row level security;
revoke all on brands_private.rehearsal_goods_receipts,brands_private.rehearsal_goods_receipt_lines from public,anon,authenticated,service_role;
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
   if tg_op='UPDATE' and old.status='approved' and new.status='ordered'
    and (to_jsonb(new)-'status'-'updated_at'-'order_date'-'expected_date'-'expected_delivery')=(to_jsonb(old)-'status'-'updated_at'-'order_date'-'expected_date'-'expected_delivery')
    and exists(select 1 from brands_private.rehearsal_supplier_confirmations sc
      join brands_private.rehearsal_purchase_approvals ap on ap.po_id=sc.po_id
      join brands_private.rehearsal_purchase_receipts r on r.po_id=sc.po_id
      where sc.po_id=old.id and sc.order_id=old.linked_order_id and sc.tenant_id=old.tenant_id
      and sc.supplier_id=old.supplier_id and sc.actor_id=auth.uid() and sc.phase='authorizing'
      and ap.phase='frozen' and r.phase='frozen' and sc.actor_id<>ap.approver_id
      and sc.items=old.items and sc.confirmed_total=old.total and sc.quote_reference=r.quote_reference
      and new.order_date=sc.order_date and new.expected_date=sc.expected_delivery and new.expected_delivery=sc.expected_delivery) then return new;end if;
   if tg_op='UPDATE' and old.status in ('ordered','partial') and new.status in ('partial','received')
    and (to_jsonb(new)-'status'-'updated_at'-'received_date')=(to_jsonb(old)-'status'-'updated_at'-'received_date')
    and exists(select 1 from brands_private.rehearsal_goods_receipts gr
      where gr.po_id=old.id and gr.order_id=old.linked_order_id and gr.tenant_id=old.tenant_id
      and gr.actor_id=auth.uid() and gr.phase='posting' and gr.result_status=new.status
      and new.received_date is not distinct from gr.completed_date) then return new;end if;
   raise exception 'Brands purchase held' using errcode='42501';
  end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.linked_order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.id and r.order_id=new.linked_order_id and r.tenant_id=new.tenant_id and r.supplier_id=new.supplier_id and r.actor_id=auth.uid() and r.phase='creating' and new.status='draft' and new.items=r.items and new.subtotal=r.subtotal and new.total=r.subtotal and new.total_amount=r.subtotal and new.tax=0 and not new.is_archived and new.received_date is null) then raise exception 'Brands purchase draft authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;



-- Hold order-linked receive movements against direct insertion, alteration or deletion.
create function brands_private.rehearsal_receive_movement_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=old.related_purchase_order_id or r.order_id=old.related_order_id) then raise exception 'Brands receipt movement held' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.related_purchase_order_id or r.order_id=new.related_order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_goods_receipts gr join brands_private.rehearsal_goods_receipt_lines gl on gl.receipt_id=gr.id
    where gr.phase='posting' and gr.actor_id=auth.uid() and gl.movement_id=new.id and gr.po_id=new.related_purchase_order_id and gr.order_id=new.related_order_id and gr.tenant_id=new.tenant_id
    and new.movement_type='receive' and new.inventory_id is null and new.inventory_variant_id=gl.variant_id and new.inventory_product_id=gl.inventory_product_id and new.inventory_supplier_variant_id=gl.supplier_variant_id and new.inventory_supplier_product_id=gl.supplier_product_id
    and new.quantity_before=gl.before_qty and new.quantity_after=gl.after_qty and new.quantity_delta=gl.accepted_qty and new.location=gr.location and new.created_by=gr.actor_id and new.related_reservation_id is null) then raise exception 'Brands receipt movement authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;
revoke all on function brands_private.rehearsal_receive_movement_hold() from public,anon,authenticated,service_role;
create trigger brands_rehearsal_receive_movement_hold before insert or update or delete on public.inventory_movements for each row execute function brands_private.rehearsal_receive_movement_hold();

create function public.rehearse_brands_receive_goods(p_request_id uuid,p_order_id uuid,p_po_id uuid,p_supplier_reference text,p_delivery_reference text,p_evidence text,p_lines jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; r brands_private.rehearsal_purchase_receipts; ap brands_private.rehearsal_purchase_approvals; sc brands_private.rehearsal_supplier_confirmations; gr brands_private.rehearsal_goods_receipts; o public.orders; po public.purchase_orders; v public.inventory_variants; sv public.inventory_supplier_variants; item jsonb; x jsonb; normalized jsonb; rid uuid:=gen_random_uuid(); mid uuid; accepted numeric; damaged numeric; prior_qty numeric; ordered_qty numeric; remaining numeric; new_total numeric:=0; total_ordered numeric; prior_total numeric; next_status text; completed date; today date:=(clock_timestamp() at time zone 'Africa/Johannesburg')::date;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Receiving authority required' using errcode='42501';end if;
 if p_po_id is null or char_length(btrim(coalesce(p_supplier_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_delivery_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 or jsonb_typeof(p_lines) is distinct from 'array' then raise exception 'Invalid delivery evidence' using errcode='22023';end if;
 if jsonb_array_length(p_lines) not between 1 and 100 or exists(select 1 from jsonb_array_elements(p_lines) j where jsonb_typeof(j) is distinct from 'object') then raise exception 'Invalid receipt lines' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j where not (j ?& array['variant_id','supplier_variant_id','accepted_qty','damaged_qty']) or (select count(*) from jsonb_object_keys(j))<>4 or jsonb_typeof(j->'accepted_qty') is distinct from 'number' or jsonb_typeof(j->'damaged_qty') is distinct from 'number' or jsonb_typeof(j->'variant_id') is distinct from 'string' or jsonb_typeof(j->'supplier_variant_id') is distinct from 'string') then raise exception 'Invalid receipt line fields' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j group by (j->>'variant_id')::uuid having count(*)>1) then raise exception 'Duplicate receipt variant' using errcode='22023';end if;
 select jsonb_agg(j order by (j->>'variant_id')::uuid) into normalized from jsonb_array_elements(p_lines) j;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant receiving authority required' using errcode='42501';end if;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and status='confirmed' and is_test and excluded_from_reports for update;
 if not found then raise exception 'Order unavailable' using errcode='42501';end if;
 select * into r from brands_private.rehearsal_purchase_receipts where order_id=o.id and request_id=p_request_id and po_id=p_po_id and tenant_id=o.tenant_id and phase='frozen' for update;
 if not found then raise exception 'Purchase draft unavailable' using errcode='42501';end if;
 select z.* into po from public.purchase_orders z where z.id=r.po_id and z.linked_order_id=o.id and z.tenant_id=o.tenant_id and z.supplier_id=r.supplier_id and z.supplier_ids=array[r.supplier_id] and not z.is_archived and z.items=r.items and z.total=r.subtotal and z.subtotal=r.subtotal and z.total_amount=r.subtotal and z.tax=0 for update;
 if not found then raise exception 'Purchase snapshot changed' using errcode='40001';end if;
 select * into ap from brands_private.rehearsal_purchase_approvals where po_id=r.po_id and order_id=o.id and tenant_id=o.tenant_id and phase='frozen' and items=r.items and approved_total=r.subtotal for update;
 if not found then raise exception 'Approval unavailable' using errcode='42501';end if;
 select * into sc from brands_private.rehearsal_supplier_confirmations where po_id=r.po_id and order_id=o.id and tenant_id=o.tenant_id and supplier_id=r.supplier_id and approver_id=ap.approver_id and phase='frozen' and items=r.items and confirmed_total=r.subtotal and supplier_reference=btrim(p_supplier_reference) and order_date=po.order_date and expected_delivery=po.expected_delivery and expected_delivery=po.expected_date for update;
 if not found then raise exception 'Supplier confirmation unavailable' using errcode='42501';end if;
 select * into gr from brands_private.rehearsal_goods_receipts g where g.tenant_id=o.tenant_id and g.supplier_id=r.supplier_id and lower(g.delivery_reference)=lower(btrim(p_delivery_reference)) for update;
 if found then
  if gr.po_id<>po.id or gr.actor_id<>auth.uid() or gr.phase<>'frozen' or gr.input_lines is distinct from normalized or gr.evidence is distinct from btrim(p_evidence) then raise exception 'Existing delivery requires review' using errcode='40001';end if;
  return jsonb_build_object('receipt_id',gr.id,'status',po.status,'receipt_status',gr.result_status,'replayed',true,'release_enabled',false);
 end if;
 if po.status not in ('ordered','partial') or po.received_date is not null then raise exception 'Open supplier order required' using errcode='40001';end if;
 -- Lock every ordered variant in deterministic order, sharing the reservation lock domain.
 perform 1 from public.inventory_variants z where z.tenant_id=o.tenant_id and z.id in (select (j->>'inventory_variant_id')::uuid from jsonb_array_elements(r.items) j) order by z.id for update;
 select sum((j->>'quantity')::numeric) into total_ordered from jsonb_array_elements(r.items) j;
 select coalesce(sum(l.accepted_qty),0) into prior_total from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and g.phase='frozen';
 -- Validate each exact line and cumulative cap before creating any movement.
 for x in select value from jsonb_array_elements(normalized) loop
  select value into item from jsonb_array_elements(r.items) where (value->>'inventory_variant_id')::uuid=(x->>'variant_id')::uuid and (value->>'supplier_variant_id')::uuid=(x->>'supplier_variant_id')::uuid;
  if not found then raise exception 'Ordered SKU required' using errcode='22023';end if;
  accepted:=(x->>'accepted_qty')::numeric; damaged:=(x->>'damaged_qty')::numeric; ordered_qty:=(item->>'quantity')::numeric;
  if accepted<0 or damaged<0 or accepted<>trunc(accepted) or damaged<>trunc(damaged) or accepted+damaged<=0 or accepted+damaged>1000000 then raise exception 'Invalid physical quantities' using errcode='22023';end if;
  select coalesce(sum(l.accepted_qty),0) into prior_qty from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and g.phase='frozen' and l.variant_id=(x->>'variant_id')::uuid;
  if accepted+damaged>ordered_qty-prior_qty then raise exception 'Delivery exceeds outstanding quantity' using errcode='23514';end if;
  new_total:=new_total+accepted;
 end loop;
 remaining:=total_ordered-prior_total-new_total;
 if remaining<0 then raise exception 'Over receipt' using errcode='23514';end if;
 next_status:=case when remaining=0 then 'received' else 'partial' end;
 completed:=case when remaining=0 then today else null end;
 insert into brands_private.rehearsal_goods_receipts(id,po_id,order_id,tenant_id,supplier_id,actor_id,delivery_reference,evidence,location,input_lines,result_status,completed_date,phase)
 values(rid,po.id,o.id,o.tenant_id,r.supplier_id,auth.uid(),btrim(p_delivery_reference),btrim(p_evidence),'Joint X staging receiving',normalized,next_status,completed,'posting');
 for x in select value from jsonb_array_elements(normalized) loop
  select value into item from jsonb_array_elements(r.items) where (value->>'inventory_variant_id')::uuid=(x->>'variant_id')::uuid;
  accepted:=(x->>'accepted_qty')::numeric;damaged:=(x->>'damaged_qty')::numeric;
  select * into v from public.inventory_variants where id=(x->>'variant_id')::uuid and tenant_id=o.tenant_id and is_active for update;
  if not found or v.on_hand_qty<>trunc(v.on_hand_qty) or v.balance_verified_at is null or v.balance_verified_at>now() or v.balance_verified_at<now()-interval '24 hours' then raise exception 'Verified stock balance required' using errcode='23514';end if;
  select s.* into sv from public.inventory_supplier_variants s join public.inventory_supplier_products p on p.id=s.inventory_supplier_product_id and p.tenant_id=s.tenant_id where s.id=(x->>'supplier_variant_id')::uuid and s.inventory_variant_id=v.id and s.tenant_id=o.tenant_id and p.inventory_product_id=v.inventory_product_id and p.supplier_id=r.supplier_id and p.compatibility_status='exact' and p.approved_by is not null and p.approved_at is not null and s.is_active and p.is_active and s.supplier_sku=item->>'supplier_sku' for share of s,p;
  if not found then raise exception 'Supplier SKU mapping changed' using errcode='40001';end if;
  mid:=case when accepted>0 then gen_random_uuid() else null end;
  insert into brands_private.rehearsal_goods_receipt_lines(receipt_id,variant_id,supplier_variant_id,supplier_product_id,inventory_product_id,accepted_qty,damaged_qty,before_qty,after_qty,movement_id)
  values(rid,v.id,sv.id,sv.inventory_supplier_product_id,v.inventory_product_id,accepted,damaged,v.on_hand_qty,v.on_hand_qty+accepted,mid);
  if accepted>0 then
   update public.inventory_variants set on_hand_qty=v.on_hand_qty+accepted where id=v.id and tenant_id=o.tenant_id;
   insert into public.inventory_movements(id,tenant_id,inventory_product_id,inventory_variant_id,inventory_supplier_product_id,inventory_supplier_variant_id,movement_type,quantity_before,quantity_after,quantity_delta,location,reason,related_order_id,related_purchase_order_id,created_by)
   values(mid,o.tenant_id,v.inventory_product_id,v.id,sv.inventory_supplier_product_id,sv.id,'receive',v.on_hand_qty,v.on_hand_qty+accepted,accepted,'Joint X staging receiving','Brands delivery '||rid::text,o.id,po.id,auth.uid());
  end if;
 end loop;
 update public.purchase_orders set status=next_status,received_date=completed,updated_at=clock_timestamp() where id=po.id;
 update brands_private.rehearsal_goods_receipts set phase='frozen' where id=rid;
 return jsonb_build_object('receipt_id',rid,'status',next_status,'accepted_now',new_total,'outstanding',remaining,'replayed',false,'release_enabled',false);
end $$;
revoke all on function public.rehearse_brands_receive_goods(uuid,uuid,uuid,text,text,text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_receive_goods(uuid,uuid,uuid,text,text,text,jsonb) to authenticated;
select brands_private.rehearsal_patch_action('public.rehearse_brands_receive_goods(uuid,uuid,uuid,text,text,text,jsonb)'::regprocedure,'receive',true);


-- REVIEW ONLY. Apply after goods receiving inside a staging rollback transaction.
-- All-or-nothing allocation for a fully received single-order PO; no stock consumption.
create table brands_private.rehearsal_customer_allocations(
 order_id uuid primary key references public.orders(id), po_id uuid not null unique references public.purchase_orders(id),
 request_id uuid not null unique references brands_private.manufacturing_requests(id), tenant_id uuid not null,
 actor_id uuid not null, plan jsonb not null, reservation_ids uuid[] not null default '{}',
 phase text not null check(phase in ('allocating','frozen')), created_at timestamptz not null default clock_timestamp()
);
alter table brands_private.rehearsal_customer_allocations enable row level security;
revoke all on brands_private.rehearsal_customer_allocations from public,anon,authenticated,service_role;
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



-- Protect every activated manufacturing order from legacy direct reservation paths.
create function brands_private.rehearsal_allocation_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=old.order_id) then raise exception 'Brands allocation held' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_customer_allocations a cross join lateral jsonb_array_elements(a.plan) j
    where a.order_id=new.order_id and a.tenant_id=new.tenant_id and a.actor_id=auth.uid() and a.phase='allocating'
    and new.created_by=a.actor_id and new.status='active' and new.released_reason is null
    and j->>'snapshot_id'=new.order_line_component_snapshot_id::text and j->>'variant_id'=new.inventory_variant_id::text and j->>'line_id'=new.line_id
    and (j->>'quantity')::numeric=new.quantity and j->>'key'=new.idempotency_key) then raise exception 'Brands allocation authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;
revoke all on function brands_private.rehearsal_allocation_hold() from public,anon,authenticated,service_role;
create trigger aaa_brands_rehearsal_allocation_hold before insert or update or delete on public.inventory_variant_reservations for each row execute function brands_private.rehearsal_allocation_hold();

create function public.rehearse_brands_allocate_received_stock(p_request_id uuid,p_order_id uuid,p_po_id uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; r brands_private.rehearsal_purchase_receipts; po public.purchase_orders; o public.orders; i public.opps_invoices; al brands_private.rehearsal_customer_allocations; d jsonb; x jsonb; s public.order_line_component_snapshots; item jsonb; plan jsonb:='[]'; ids uuid[]:='{}'; res jsonb; key text; required numeric; before_ledger jsonb; after_ledger jsonb; before_moves jsonb; after_moves jsonb; before_stock jsonb; after_stock jsonb; actual_ids uuid[]; purchased numeric;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Allocation authority required' using errcode='42501';end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'Allocation retry read committed' using errcode='40001';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant allocation authority required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and status='confirmed' and is_test and excluded_from_reports for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into before_ledger from public.invoice_payments p where p.invoice_id=i.id;
 if before_ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into r from brands_private.rehearsal_purchase_receipts where order_id=o.id and request_id=p_request_id and po_id=p_po_id and tenant_id=o.tenant_id and phase='frozen' for update;
 if not found then raise exception 'Purchase unavailable' using errcode='42501';end if;
 select z.* into po from public.purchase_orders z where z.id=r.po_id and z.linked_order_id=o.id and z.tenant_id=o.tenant_id and z.supplier_id=r.supplier_id and z.supplier_ids=array[r.supplier_id] and not z.is_archived and z.items=r.items and z.total=r.subtotal and z.subtotal=r.subtotal and z.total_amount=r.subtotal and z.tax=0 for update;
 if not found or po.status<>'received' or po.received_date is null then raise exception 'Complete receipt required' using errcode='23514';end if;
 if not exists(select 1 from brands_private.rehearsal_supplier_confirmations sc join brands_private.rehearsal_purchase_approvals ap on ap.po_id=sc.po_id where sc.po_id=po.id and sc.order_id=o.id and sc.tenant_id=o.tenant_id and sc.supplier_id=r.supplier_id and sc.phase='frozen' and sc.items=r.items and sc.confirmed_total=r.subtotal and ap.phase='frozen' and ap.order_id=o.id and ap.tenant_id=o.tenant_id and ap.items=r.items and ap.approved_total=r.subtotal and ap.approver_id=sc.approver_id) then raise exception 'Purchase authority unavailable' using errcode='42501';end if;
 -- Verify every receipt, movement and purchased variant; do not infer receipt from status alone.
 if not exists(select 1 from brands_private.rehearsal_goods_receipts g where g.po_id=po.id and g.phase='frozen' and g.result_status='received' and g.completed_date=po.received_date)
 or exists(select 1 from brands_private.rehearsal_goods_receipts g where g.po_id=po.id and (g.phase<>'frozen' or g.order_id<>o.id or g.tenant_id<>o.tenant_id or g.supplier_id<>r.supplier_id))
 or exists(select 1 from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and (not exists(select 1 from jsonb_array_elements(r.items) j where j->>'inventory_variant_id'=l.variant_id::text and j->>'supplier_variant_id'=l.supplier_variant_id::text) or (l.accepted_qty>0 and not exists(select 1 from public.inventory_movements m where m.id=l.movement_id and m.tenant_id=o.tenant_id and m.related_purchase_order_id=po.id and m.related_order_id=o.id and m.movement_type='receive' and m.inventory_variant_id=l.variant_id and m.inventory_product_id=l.inventory_product_id and m.inventory_supplier_variant_id=l.supplier_variant_id and m.inventory_supplier_product_id=l.supplier_product_id and m.quantity_before=l.before_qty and m.quantity_after=l.after_qty and m.quantity_delta=l.accepted_qty and m.location=g.location and m.created_by=g.actor_id))))
 or exists(select 1 from public.inventory_movements m where (m.related_order_id=o.id or m.related_purchase_order_id=po.id) and not exists(select 1 from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and l.movement_id=m.id and g.phase='frozen')) then raise exception 'Receipt ledger review required' using errcode='23514';end if;
 for item in select value from jsonb_array_elements(r.items) loop
  select coalesce(sum(l.accepted_qty),0) into purchased from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and g.phase='frozen' and l.variant_id=(item->>'inventory_variant_id')::uuid and l.supplier_variant_id=(item->>'supplier_variant_id')::uuid;
  if purchased is distinct from (item->>'quantity')::numeric then raise exception 'Receipt quantity mismatch' using errcode='23514';end if;
 end loop;
 perform 1 from public.inventory_variants v join public.order_line_component_snapshots snap on snap.resolved_inventory_variant_id=v.id and snap.tenant_id=v.tenant_id where snap.order_id=o.id and snap.tenant_id=o.tenant_id and snap.is_current order by v.id for update of v;
 d:=public.admin_get_brands_stock_preparation(p_request_id);
 if d->>'order_id' is distinct from o.id::text or d->>'verified_stock_coverage' is distinct from 'true' then raise exception 'STOCK_REVIEW_REQUIRED' using errcode='23514';end if;
 for x in select value from jsonb_array_elements(d->'rows') order by value->>'variant_id' loop
  required:=(x->>'required_qty')::numeric;
  select * into strict s from public.order_line_component_snapshots where order_id=o.id and tenant_id=o.tenant_id and is_current and resolved_inventory_variant_id=(x->>'variant_id')::uuid and component_type='blank_garment';
  key:='BRANDS-RECEIVED-ALLOCATE:'||o.id::text||':'||s.id::text;
  plan:=plan||jsonb_build_array(jsonb_build_object('snapshot_id',s.id,'variant_id',s.resolved_inventory_variant_id,'line_id',s.line_id,'quantity',required,'key',key));
 end loop;
 if jsonb_array_length(plan)=0 then raise exception 'Empty allocation plan' using errcode='23514';end if;
 select * into al from brands_private.rehearsal_customer_allocations where order_id=o.id for update;
 if found then
  select coalesce(array_agg(rr.id order by rr.id),'{}') into actual_ids from public.inventory_variant_reservations rr where rr.order_id=o.id;
  if al.phase<>'frozen' or al.po_id<>po.id or al.request_id<>p_request_id or al.tenant_id<>o.tenant_id or al.plan is distinct from plan or al.reservation_ids is distinct from actual_ids or d->>'all_reserved' is distinct from 'true' or exists(select 1 from public.inventory_variant_reservations rr where rr.order_id=o.id and (rr.status<>'active' or rr.tenant_id<>o.tenant_id or not exists(select 1 from jsonb_array_elements(plan) j where j->>'snapshot_id'=rr.order_line_component_snapshot_id::text and j->>'variant_id'=rr.inventory_variant_id::text and j->>'line_id'=rr.line_id and (j->>'quantity')::numeric=rr.quantity and j->>'key'=rr.idempotency_key))) then raise exception 'Allocation replay review' using errcode='40001';end if;
  return jsonb_build_object('order_id',o.id,'purchase_order_id',po.id,'reservation_ids',actual_ids,'created_count',0,'all_reserved',true,'replayed',true,'release_enabled',false,'stock_deducted',false);
 end if;
 if exists(select 1 from public.inventory_variant_reservations where order_id=o.id) then raise exception 'Existing reservation review' using errcode='23514';end if;
 select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') into before_moves from public.inventory_movements m where m.related_order_id=o.id or m.related_purchase_order_id=po.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'on_hand',v.on_hand_qty,'verified',v.balance_verified_at) order by v.id),'[]') into before_stock from public.inventory_variants v where v.tenant_id=o.tenant_id and v.id in(select (j->>'variant_id')::uuid from jsonb_array_elements(plan) j);
 insert into brands_private.rehearsal_customer_allocations(order_id,po_id,request_id,tenant_id,actor_id,plan,phase) values(o.id,po.id,p_request_id,o.tenant_id,auth.uid(),plan,'allocating');
 for x in select value from jsonb_array_elements(plan) loop
  res:=public.inventory_reserve_variant(o.tenant_id,o.id,x->>'line_id',(x->>'snapshot_id')::uuid,(x->>'variant_id')::uuid,(x->>'quantity')::numeric,x->>'key');
  if res->'reservation'->>'id' is null or res->'reservation'->>'order_id' is distinct from o.id::text or res->'reservation'->>'order_line_component_snapshot_id' is distinct from x->>'snapshot_id' or res->'reservation'->>'inventory_variant_id' is distinct from x->>'variant_id' or (res->'reservation'->>'quantity')::numeric is distinct from (x->>'quantity')::numeric or res->>'stock_unverified' is distinct from 'false' then raise exception 'Reservation mismatch';end if;
  ids:=array_append(ids,(res->'reservation'->>'id')::uuid);
 end loop;
 select array_agg(z order by z) into ids from unnest(ids) z;
 d:=public.admin_get_brands_stock_preparation(p_request_id);
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into after_ledger from public.invoice_payments p where p.invoice_id=i.id;
 select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') into after_moves from public.inventory_movements m where m.related_order_id=o.id or m.related_purchase_order_id=po.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'on_hand',v.on_hand_qty,'verified',v.balance_verified_at) order by v.id),'[]') into after_stock from public.inventory_variants v where v.tenant_id=o.tenant_id and v.id in(select (j->>'variant_id')::uuid from jsonb_array_elements(plan) j);
 select coalesce(array_agg(rr.id order by rr.id),'{}') into actual_ids from public.inventory_variant_reservations rr where rr.order_id=o.id;
 if d->>'all_reserved' is distinct from 'true' or before_ledger is distinct from after_ledger or before_moves is distinct from after_moves or before_stock is distinct from after_stock or ids is distinct from actual_ids then raise exception 'Final allocation invariant';end if;
 update brands_private.rehearsal_customer_allocations set phase='frozen',reservation_ids=ids where order_id=o.id;
 return jsonb_build_object('order_id',o.id,'purchase_order_id',po.id,'reservation_ids',ids,'created_count',cardinality(ids),'all_reserved',true,'replayed',false,'release_enabled',false,'stock_deducted',false);
end $$;
revoke all on function public.rehearse_brands_allocate_received_stock(uuid,uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_allocate_received_stock(uuid,uuid,uuid) to authenticated;
select brands_private.rehearsal_patch_action('public.rehearse_brands_allocate_received_stock(uuid,uuid,uuid)'::regprocedure,'allocate',false);


do $receiver$
declare u uuid; t uuid;
begin
 select tenant_id into t from public.orders where id=current_setting('brands.test.created_order')::uuid;
 select a.id into u from auth.users a join public.users x on x.auth_user_id=a.id and x.is_active and x.role in ('admin','manager') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) limit 1;
 if u is null then raise exception 'Receiver fixture unavailable';end if;
 perform set_config('brands.test.receiver',u::text,true);
 perform set_config('brands.test.receipt_lines',jsonb_build_array(jsonb_build_object('variant_id',current_setting('brands.test.iv')::uuid,'supplier_variant_id',(current_setting('brands.test.purchase_choice')::jsonb->0->>'supplier_variant_id')::uuid,'accepted_qty',1,'damaged_qty',1))::text,true);
end $receiver$;
set local role authenticated;
do $before_delivery$
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_allocate_received_stock(current_setting('brands.test.map_rid')::uuid,current_setting('brands.test.created_order')::uuid,current_setting('brands.test.purchase_id')::uuid);raise exception 'Incomplete purchase allocated';exception when check_violation then if sqlerrm<>'Complete receipt required' then raise;end if;end;
end $before_delivery$;
reset role;
set local role authenticated;
do $receive$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; lines jsonb:=current_setting('brands.test.receipt_lines')::jsonb; d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-001','Fixture delivery note',lines);raise exception 'customer receipt accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'WRONG','DEL-001','Fixture delivery note',lines);raise exception 'wrong supplier ref accepted';exception when insufficient_privilege then null;end;
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-001','Fixture delivery note',jsonb_set(lines,'{0,accepted_qty}','3'));raise exception 'excess delivery accepted';exception when check_violation then null;end;
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-001','Fixture delivery note',jsonb_set(lines,'{0,accepted_qty}','1.5'));raise exception 'fractional receipt accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-001','Fixture delivery note',lines||lines);raise exception 'duplicate line accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-001','Fixture delivery note',jsonb_set(lines,'{0,supplier_variant_id}',to_jsonb(gen_random_uuid()::text)));raise exception 'wrong sku accepted';exception when invalid_parameter_value then null;end;
 begin update public.purchase_orders set status='received' where id=p;raise exception 'direct receiving bypass';exception when insufficient_privilege then null;end;
 d:=public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-001','Fixture delivery note',lines);
 if d->>'status' is distinct from 'partial' or (d->>'accepted_now')::numeric is distinct from 1::numeric or (d->>'outstanding')::numeric is distinct from 2::numeric or d->>'release_enabled' is distinct from 'false' or d->>'replayed' is distinct from 'false' then raise exception 'Partial result %',d;end if;
 perform set_config('brands.test.receipt1',d->>'receipt_id',true);
 d:=public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','del-001','Fixture delivery note',lines);
 if d->>'receipt_id' is distinct from current_setting('brands.test.receipt1') or d->>'replayed' is distinct from 'true' then raise exception 'Replay failed';end if;
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-001','Fixture changed note',lines);raise exception 'changed replay accepted';exception when serialization_failure then null;end;
end $receive$;
reset role;
do $partial_invariants$
declare p uuid:=current_setting('brands.test.purchase_id')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; v uuid:=current_setting('brands.test.iv')::uuid;
begin
 if not exists(select 1 from public.purchase_orders where id=p and status='partial' and received_date is null) or not exists(select 1 from public.inventory_variants where id=v and on_hand_qty=2) or (select count(*) from public.inventory_movements where related_purchase_order_id=p and movement_type='receive' and quantity_delta=1 and quantity_before=1 and quantity_after=2)<>1 or (select count(*) from brands_private.rehearsal_goods_receipt_lines where receipt_id=current_setting('brands.test.receipt1')::uuid and accepted_qty=1 and damaged_qty=1)<>1 then raise exception 'Partial balance invariant';end if;
 begin insert into public.inventory_movements(tenant_id,inventory_variant_id,movement_type,quantity_before,quantity_after,quantity_delta,related_order_id,related_purchase_order_id) select tenant_id,v,'receive',2,3,1,o,p from public.purchase_orders where id=p;raise exception 'direct movement bypass';exception when insufficient_privilege then null;end;
 begin update public.inventory_movements set quantity_delta=2 where related_purchase_order_id=p;raise exception 'movement mutation bypass';exception when insufficient_privilege then null;end;
 begin delete from public.inventory_movements where related_purchase_order_id=p;raise exception 'movement delete bypass';exception when insufficient_privilege then null;end;
end $partial_invariants$;
set local role authenticated;
do $partial_delivery$
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_allocate_received_stock(current_setting('brands.test.map_rid')::uuid,current_setting('brands.test.created_order')::uuid,current_setting('brands.test.purchase_id')::uuid);raise exception 'Incomplete purchase allocated';exception when check_violation then if sqlerrm<>'Complete receipt required' then raise;end if;end;
end $partial_delivery$;
reset role;
set local role authenticated;
do $complete$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; lines jsonb:=current_setting('brands.test.receipt_lines')::jsonb; d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 -- Damage-only delivery is logged but never creates a movement.
 d:=public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-002','Fixture damage only note',jsonb_set(lines,'{0,accepted_qty}','0'));
 if d->>'status' is distinct from 'partial' or (d->>'accepted_now')::numeric is distinct from 0::numeric or (d->>'outstanding')::numeric is distinct from 2::numeric then raise exception 'Damage only result %',d;end if;
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-003','Fixture delivery note',jsonb_set(lines,'{0,accepted_qty}','2'));raise exception 'cumulative excess accepted';exception when check_violation then null;end;
 lines:=jsonb_set(jsonb_set(lines,'{0,accepted_qty}','2'),'{0,damaged_qty}','0');
 d:=public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-003','Fixture replacement note',lines);
 if d->>'status' is distinct from 'received' or (d->>'outstanding')::numeric is distinct from 0::numeric or (d->>'accepted_now')::numeric is distinct from 2::numeric or d->>'release_enabled' is distinct from 'false' then raise exception 'Complete result %',d;end if;
 d:=public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-003','Fixture replacement note',lines);
 if d->>'replayed' is distinct from 'true' or d->>'status' is distinct from 'received' then raise exception 'Complete replay';end if;
 begin perform public.rehearse_brands_receive_goods(rid,o,p,'BR-TEST-SUP-01','DEL-004','Fixture additional note',lines);raise exception 'closed PO accepted delivery';exception when serialization_failure then null;end;
end $complete$;
reset role;
do $final_receive$
declare p uuid:=current_setting('brands.test.purchase_id')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; v uuid:=current_setting('brands.test.iv')::uuid;
begin
 if not exists(select 1 from public.purchase_orders where id=p and status='received' and received_date is not null and total=315) or not exists(select 1 from public.inventory_variants where id=v and on_hand_qty=4)
 or (select count(*) from brands_private.rehearsal_goods_receipts where po_id=p and phase='frozen')<>3
 or (select sum(l.accepted_qty) from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=p)<>3
 or (select sum(l.damaged_qty) from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=p)<>2
 or (select count(*) from public.inventory_movements where related_purchase_order_id=p and movement_type='receive')<>2
 or (select sum(quantity_delta) from public.inventory_movements where related_purchase_order_id=p)<>3
 or not exists(select 1 from public.orders where id=o and status='confirmed' and is_test and excluded_from_reports)
 or exists(select 1 from public.inventory_variant_reservations where order_id=o) then raise exception 'Final receipt invariant';end if;
 begin update public.orders set status='in_production' where id=o;raise exception 'production bypass';exception when insufficient_privilege then null;end;
end $final_receive$;
set local role anon;
do $anon_receipt$ begin begin perform public.rehearse_brands_receive_goods(null,null,null,null,null,null,null);raise exception 'anon receiving';exception when insufficient_privilege then null;end;end $anon_receipt$;
reset role;


-- REVIEW ONLY: apply after customer allocation in a staging rollback transaction.
-- Blank-only internal release into OPPS preflight. No stock consumption, payment projection or dispatch.
create table brands_private.rehearsal_production_releases(
 order_id uuid primary key references public.orders(id), request_id uuid not null unique references brands_private.manufacturing_requests(id),
 po_id uuid not null unique references public.purchase_orders(id), tenant_id uuid not null,
 accepted_revision_id uuid not null, actor_id uuid not null, allocator_id uuid not null check(actor_id<>allocator_id),
 reservation_ids uuid[] not null, reason text not null, phase text not null check(phase in ('releasing','frozen')),
 released_at timestamptz not null default clock_timestamp()
);
alter table brands_private.rehearsal_production_releases enable row level security;
revoke all on brands_private.rehearsal_production_releases from public,anon,authenticated,service_role;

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
  raise exception 'Manufacturing preparation hold' using errcode='42501';
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;

create function public.rehearse_brands_release_production(p_request_id uuid,p_order_id uuid,p_po_id uuid,p_expected_revision uuid,p_reason text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; al brands_private.rehearsal_customer_allocations; pr brands_private.rehearsal_production_releases; o public.orders; i public.opps_invoices; q public.opps_quotes; d jsonb; financial jsonb; before_ledger jsonb; after_ledger jsonb; before_moves jsonb; after_moves jsonb; before_res jsonb; after_res jsonb; before_stock jsonb; after_stock jsonb; history_count bigint; after_history bigint; released_order public.orders;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Production release authority required' using errcode='42501';end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'Release retry read committed' using errcode='40001';end if;
 if p_expected_revision is null or char_length(btrim(coalesce(p_reason,''))) not between 8 and 500 then raise exception 'Explicit release decision required' using errcode='22023';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant release authority required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and is_test and excluded_from_reports and not coalesce(is_archived,false) for update;
 if i.id is null or o.id is null then raise exception 'Order unavailable' using errcode='42501';end if;
 select * into q from public.opps_quotes where id=a.quote_id and tenant_id=a.tenant_id and customer_id=a.client_id and converted_order_id=o.id and converted_invoice_id=i.id and status='converted' and accepted_revision_id=p_expected_revision and current_revision_id=p_expected_revision and published_revision_id=p_expected_revision for share;
 if not found or a.accepted_revision_id is distinct from p_expected_revision then raise exception 'Accepted revision changed' using errcode='40001';end if;
 financial:=brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id);
 if financial->>'financial_state' is distinct from 'manual_evidence_reviewed' or financial->>'relation_state' is distinct from 'linked' then raise exception 'Financial release review required' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into before_ledger from public.invoice_payments p where p.invoice_id=i.id;
 if before_ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into al from brands_private.rehearsal_customer_allocations where order_id=o.id and po_id=p_po_id and request_id=p_request_id and tenant_id=o.tenant_id and phase='frozen' for update;
 if not found then raise exception 'Completed allocation required' using errcode='23514';end if;
 if al.actor_id=auth.uid() then raise exception 'Independent production release required' using errcode='42501';end if;
 select * into pr from brands_private.rehearsal_production_releases where order_id=o.id for update;
 if found then
  if pr.phase<>'frozen' or pr.actor_id<>auth.uid() or pr.po_id<>p_po_id or pr.accepted_revision_id<>p_expected_revision or pr.reason is distinct from btrim(p_reason) or pr.reservation_ids is distinct from al.reservation_ids or o.status<>'in_production' or o.pipeline_stage<>'preflight' then raise exception 'Existing release requires review' using errcode='40001';end if;
  return jsonb_build_object('order_id',o.id,'status',o.status,'pipeline_stage',o.pipeline_stage,'replayed',true,'historical_release',true,'stock_consumed',false,'dispatch_enabled',false);
 end if;
 if o.status<>'confirmed' or o.pipeline_stage<>'received' or o.production_detail_stage is distinct from 'preflight' or o.print_type is distinct from 'none' or o.payment_status is distinct from 'reconciliation_required' or o.deposit_paid<>0 or exists(select 1 from jsonb_array_elements(o.products) x where x->>'production_scope' is distinct from 'blank_only' or nullif(x->>'inventory_item_id','') is not null or nullif(x->>'client_product_id','') is not null) then raise exception 'Blank release scope required' using errcode='23514';end if;
 -- Reuse the exact allocation/receipt validation, but ONLY an existing allocation replay is acceptable.
 d:=public.rehearse_brands_allocate_received_stock(p_request_id,p_order_id,p_po_id);
 if d->>'all_reserved' is distinct from 'true' or d->>'replayed' is distinct from 'true' or d->>'created_count' is distinct from '0' or d->'reservation_ids' is distinct from to_jsonb(al.reservation_ids) then raise exception 'Allocation revalidation failed' using errcode='23514';end if;
 if public._compute_order_line_production_readiness(o.id)->>'order_readiness' is distinct from 'ready' then raise exception 'Existing production readiness blocked' using errcode='23514';end if;
 select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') into before_moves from public.inventory_movements m where m.related_order_id=o.id or m.related_purchase_order_id=p_po_id;
 select coalesce(jsonb_agg(to_jsonb(rr) order by rr.id),'[]') into before_res from public.inventory_variant_reservations rr where rr.order_id=o.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'on_hand',v.on_hand_qty,'verified',v.balance_verified_at) order by v.id),'[]') into before_stock from public.inventory_variants v where v.tenant_id=o.tenant_id and v.id in(select (j->>'variant_id')::uuid from jsonb_array_elements(al.plan) j);
 select count(*) into history_count from public.order_stage_history h where h.order_id=o.id;
 insert into brands_private.rehearsal_production_releases(order_id,request_id,po_id,tenant_id,accepted_revision_id,actor_id,allocator_id,reservation_ids,reason,phase)
 values(o.id,p_request_id,p_po_id,o.tenant_id,p_expected_revision,auth.uid(),al.actor_id,al.reservation_ids,btrim(p_reason),'releasing');
 update public.orders set status='in_production',pipeline_stage='preflight',production_hold_reason=null where id=o.id and status='confirmed';
 select * into released_order from public.orders where id=o.id;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into after_ledger from public.invoice_payments p where p.invoice_id=i.id;
 select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') into after_moves from public.inventory_movements m where m.related_order_id=o.id or m.related_purchase_order_id=p_po_id;
 select coalesce(jsonb_agg(to_jsonb(rr) order by rr.id),'[]') into after_res from public.inventory_variant_reservations rr where rr.order_id=o.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'on_hand',v.on_hand_qty,'verified',v.balance_verified_at) order by v.id),'[]') into after_stock from public.inventory_variants v where v.tenant_id=o.tenant_id and v.id in(select (j->>'variant_id')::uuid from jsonb_array_elements(al.plan) j);
 select count(*) into after_history from public.order_stage_history h where h.order_id=o.id;
 if released_order.status is distinct from 'in_production' or released_order.pipeline_stage is distinct from 'preflight' or released_order.production_hold_reason is not null or not released_order.is_test or not released_order.excluded_from_reports
 or (to_jsonb(released_order)-'status'-'pipeline_stage'-'production_hold_reason'-'updated_at'-'current_tags') is distinct from (to_jsonb(o)-'status'-'pipeline_stage'-'production_hold_reason'-'updated_at'-'current_tags')
 or before_ledger is distinct from after_ledger or before_moves is distinct from after_moves or before_res is distinct from after_res or before_stock is distinct from after_stock or after_history<>history_count+1
 or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Release invariant failed';end if;
 update brands_private.rehearsal_production_releases set phase='frozen' where order_id=o.id;
 return jsonb_build_object('order_id',o.id,'status','in_production','pipeline_stage','preflight','replayed',false,'stock_consumed',false,'dispatch_enabled',false);
end $$;
revoke all on function public.rehearse_brands_release_production(uuid,uuid,uuid,uuid,text) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_release_production(uuid,uuid,uuid,uuid,text) to authenticated;
select brands_private.rehearsal_patch_action('public.rehearse_brands_release_production(uuid,uuid,uuid,uuid,text)'::regprocedure,'release',false);


do $release_actor$
declare u uuid;t uuid;
begin
 select tenant_id into t from public.orders where id=current_setting('brands.test.created_order')::uuid;
 select a.id into u from auth.users a join public.users x on x.auth_user_id=a.id and x.is_active and x.role in ('admin','manager') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and a.id<>current_setting('brands.test.receiver')::uuid limit 1;
 if u is null then raise exception 'Independent release fixture unavailable';end if;
 perform set_config('brands.test.releaser',u::text,true);
 perform set_config('request.jwt.claim.sub',u::text,true);
 begin perform public.rehearse_brands_release_production(current_setting('brands.test.map_rid')::uuid,current_setting('brands.test.created_order')::uuid,current_setting('brands.test.purchase_id')::uuid,current_setting('brands.test.order_revision')::uuid,'Fixture release decision');raise exception 'Unallocated release accepted';exception when check_violation then if sqlerrm<>'Completed allocation required' then raise;end if;end;
end $release_actor$;

do $allocation_stock_checks$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; v uuid:=current_setting('brands.test.iv')::uuid; s public.order_line_component_snapshots; t uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 select tenant_id into t from public.orders where id=o;
 select * into s from public.order_line_component_snapshots where order_id=o and is_current and resolved_inventory_variant_id=v;
 begin perform public.inventory_reserve_variant(t,o,s.line_id,s.id,v,1,'BRANDS-BYPASS');raise exception 'Legacy reservation bypass';exception when insufficient_privilege then null;end;
 begin
  update public.inventory_variants set balance_verified_at=now()-interval '25 hours' where id=v;
  perform public.rehearse_brands_allocate_received_stock(rid,o,p);
  raise exception 'Stale stock accepted';
 exception when check_violation then if sqlerrm<>'STOCK_REVIEW_REQUIRED' then raise;end if;end;
 begin
  update public.inventory_variants set on_hand_qty=3 where id=v;
  perform public.rehearse_brands_allocate_received_stock(rid,o,p);
  raise exception 'Insufficient stock accepted';
 exception when check_violation then if sqlerrm<>'STOCK_REVIEW_REQUIRED' then raise;end if;end;
 if exists(select 1 from public.inventory_variant_reservations where order_id=o) or exists(select 1 from brands_private.rehearsal_customer_allocations where order_id=o) then raise exception 'Failed allocation left writes';end if;
end $allocation_stock_checks$;
set local role authenticated;
do $allocate$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; d jsonb; ids jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_allocate_received_stock(rid,o,p);raise exception 'Customer allocation accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_allocate_received_stock(rid,o,gen_random_uuid());raise exception 'Unrelated purchase accepted';exception when insufficient_privilege then null;end;
 d:=public.rehearse_brands_allocate_received_stock(rid,o,p);
 if d->>'all_reserved' is distinct from 'true' or d->>'created_count' is distinct from '2' or d->>'stock_deducted' is distinct from 'false' or d->>'release_enabled' is distinct from 'false' or d->>'replayed' is distinct from 'false' then raise exception 'Allocation result %',d;end if;
 ids:=d->'reservation_ids';
 d:=public.rehearse_brands_allocate_received_stock(rid,o,p);
 if d->>'created_count' is distinct from '0' or d->>'replayed' is distinct from 'true' or d->'reservation_ids' is distinct from ids then raise exception 'Allocation replay %',d;end if;
end $allocate$;
reset role;
do $assert_allocation$
declare o uuid:=current_setting('brands.test.created_order')::uuid; p uuid:=current_setting('brands.test.purchase_id')::uuid; v uuid:=current_setting('brands.test.iv')::uuid; v2 uuid:=current_setting('brands.test.iv2')::uuid; rr public.inventory_variant_reservations; d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 select * into rr from public.inventory_variant_reservations where order_id=o and inventory_variant_id=v and status='active';
 d:=public.admin_get_brands_stock_preparation(current_setting('brands.test.map_rid')::uuid);
 if rr.id is null or rr.quantity<>4 or d->>'all_reserved' is distinct from 'true' or (select count(*) from public.inventory_variant_reservations where order_id=o and status='active')<>2
 or not exists(select 1 from public.inventory_variants where id=v and on_hand_qty=4)
 or not exists(select 1 from public.inventory_variants where id=v2 and on_hand_qty=10)
 or (select count(*) from public.inventory_movements where related_order_id=o or related_purchase_order_id=p)<>2
 or not exists(select 1 from brands_private.rehearsal_customer_allocations where order_id=o and po_id=p and phase='frozen' and cardinality(reservation_ids)=2)
 or not exists(select 1 from public.purchase_orders where id=p and status='received')
 or not exists(select 1 from public.orders where id=o and status='confirmed' and is_test and excluded_from_reports) then raise exception 'Final allocation invariant %',d;end if;
 begin update public.inventory_variant_reservations set quantity=3 where id=rr.id;raise exception 'Reservation edit bypass';exception when insufficient_privilege then null;end;
 begin delete from public.inventory_variant_reservations where id=rr.id;raise exception 'Reservation delete bypass';exception when insufficient_privilege then null;end;
 begin perform public.inventory_release_reservation(rr.tenant_id,rr.id,'Fixture premature release');raise exception 'Reservation release bypass';exception when insufficient_privilege then null;end;
 begin perform public.inventory_consume_reservation(rr.tenant_id,rr.id,1,'order_pick','Fixture premature pick');raise exception 'Consumption bypass';exception when insufficient_privilege then null;end;
 begin update public.orders set status='in_production' where id=o;raise exception 'Production bypass';exception when insufficient_privilege then null;end;
 if not exists(select 1 from public.inventory_variants where id=v and on_hand_qty=4) or (select count(*) from public.inventory_movements where related_order_id=o or related_purchase_order_id=p)<>2 or not exists(select 1 from public.inventory_variant_reservations where id=rr.id and status='active' and quantity=4) then raise exception 'Blocked consumption altered stock';end if;
end $assert_allocation$;
set local role anon;
do $anon_allocate$ begin begin perform public.rehearse_brands_allocate_received_stock(null,null,null);raise exception 'Anon allocation';exception when insufficient_privilege then null;end;end $anon_allocate$;
reset role;


-- REVIEW ONLY after production release, in BEGIN/ROLLBACK. One exact reservation per pick.
-- Preserve legacy availability semantics except for the pilot's immutable pick history.
create table brands_private.rehearsal_stock_picks(
 id uuid primary key default gen_random_uuid(), order_id uuid not null references public.orders(id),
 tenant_id uuid not null, reservation_id uuid not null references public.inventory_variant_reservations(id),
 variant_id uuid not null, inventory_product_id uuid not null, actor_id uuid not null,
 pick_reference text not null, evidence text not null, quantity integer not null check(quantity>0),
 before_qty numeric not null, after_qty numeric not null check(after_qty>=0),
 result_status text not null check(result_status in ('active','consumed')),
 movement_id uuid unique references public.inventory_movements(id), phase text not null check(phase in ('posting','frozen')),
 created_at timestamptz not null default clock_timestamp(), check(after_qty=before_qty-quantity),
 check((phase='frozen')=(movement_id is not null))
);
create unique index brands_pick_reference on brands_private.rehearsal_stock_picks(tenant_id,order_id,lower(pick_reference));
alter table brands_private.rehearsal_stock_picks enable row level security;
revoke all on brands_private.rehearsal_stock_picks from public,anon,authenticated,service_role;
-- Use canonical order_pick movements for the public read model rather than a private helper.
-- Pilot reservations identified by their server-generated prefix; all other reservations unchanged.
create or replace view public.inventory_variant_availability_v with (security_invoker=true) as
 select iv.tenant_id,iv.id as inventory_variant_id,iv.inventory_product_id,iv.internal_sku,iv.colour_name,iv.size_name,iv.is_active as variant_is_active,iv.on_hand_qty,iv.balance_verified_at,
 coalesce(r.reserved_qty,0::numeric) as reserved_qty,iv.on_hand_qty-coalesce(r.reserved_qty,0::numeric) as available_qty
 from public.inventory_variants iv left join (
 select rr.inventory_variant_id,sum(rr.quantity-case when rr.idempotency_key like 'BRANDS-RECEIVED-ALLOCATE:%' then coalesce((select -sum(m.quantity_delta) from public.inventory_movements m where m.related_reservation_id=rr.id and m.related_order_id=rr.order_id and m.tenant_id=rr.tenant_id and m.movement_type='order_pick' and m.quantity_delta<0),0) else 0 end) as reserved_qty
 from public.inventory_variant_reservations rr where rr.status='active' group by rr.inventory_variant_id
 ) r on r.inventory_variant_id=iv.id;
create or replace function brands_private.rehearsal_reservation_capacity()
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
 select coalesce(sum(r.quantity-case when exists(select 1 from brands_private.rehearsal_customer_allocations ca where ca.order_id=r.order_id) then coalesce((select sum(p.quantity) from brands_private.rehearsal_stock_picks p where p.reservation_id=r.id and p.phase='frozen'),0) else 0 end),0) into held from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active' and r.id is distinct from old_id;
 if held<>trunc(held) or held+new.quantity>v.on_hand_qty then raise exception 'RESERVATION_CAPACITY_EXCEEDED' using errcode='23514';end if;
 return new;
end $$;

create or replace function brands_private.rehearsal_allocation_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=old.order_id) then
   if tg_op='UPDATE' and old.status='active' and (to_jsonb(new)-'status'-'updated_at')=(to_jsonb(old)-'status'-'updated_at')
   and exists(select 1 from brands_private.rehearsal_stock_picks p join public.inventory_movements m on m.related_reservation_id=p.reservation_id and m.reason='Brands pick '||p.id::text
    where p.reservation_id=old.id and p.order_id=old.order_id and p.actor_id=auth.uid() and p.phase='posting' and p.result_status=new.status and m.quantity_delta=-p.quantity and m.created_by=p.actor_id) then return new;end if;
   raise exception 'Brands allocation held' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_customer_allocations a cross join lateral jsonb_array_elements(a.plan) j
    where a.order_id=new.order_id and a.tenant_id=new.tenant_id and a.actor_id=auth.uid() and a.phase='allocating'
    and new.created_by=a.actor_id and new.status='active' and new.released_reason is null
    and j->>'snapshot_id'=new.order_line_component_snapshot_id::text and j->>'variant_id'=new.inventory_variant_id::text and j->>'line_id'=new.line_id
    and (j->>'quantity')::numeric=new.quantity and j->>'key'=new.idempotency_key) then raise exception 'Brands allocation authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;

create or replace function brands_private.rehearsal_receive_movement_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=old.related_purchase_order_id or r.order_id=old.related_order_id) then raise exception 'Brands receipt movement held' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.related_purchase_order_id or r.order_id=new.related_order_id) then
  if tg_op='INSERT' and exists(select 1 from brands_private.rehearsal_stock_picks p where p.phase='posting' and p.actor_id=auth.uid() and p.order_id=new.related_order_id and p.tenant_id=new.tenant_id and p.reservation_id=new.related_reservation_id and p.variant_id=new.inventory_variant_id and p.inventory_product_id=new.inventory_product_id and new.movement_type='order_pick' and new.inventory_id is null and new.related_purchase_order_id is null and new.quantity_before=p.before_qty and new.quantity_after=p.after_qty and new.quantity_delta=-p.quantity and new.created_by=p.actor_id and new.reason='Brands pick '||p.id::text) then return new;end if;
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_goods_receipts gr join brands_private.rehearsal_goods_receipt_lines gl on gl.receipt_id=gr.id
    where gr.phase='posting' and gr.actor_id=auth.uid() and gl.movement_id=new.id and gr.po_id=new.related_purchase_order_id and gr.order_id=new.related_order_id and gr.tenant_id=new.tenant_id
    and new.movement_type='receive' and new.inventory_id is null and new.inventory_variant_id=gl.variant_id and new.inventory_product_id=gl.inventory_product_id and new.inventory_supplier_variant_id=gl.supplier_variant_id and new.inventory_supplier_product_id=gl.supplier_product_id
    and new.quantity_before=gl.before_qty and new.quantity_after=gl.after_qty and new.quantity_delta=gl.accepted_qty and new.location=gr.location and new.created_by=gr.actor_id and new.related_reservation_id is null) then raise exception 'Brands receipt movement authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;

create function public.rehearse_brands_pick_stock(p_request_id uuid,p_order_id uuid,p_reservation_id uuid,p_pick_reference text,p_quantity numeric,p_evidence text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; pr brands_private.rehearsal_production_releases; al brands_private.rehearsal_customer_allocations; o public.orders; i public.opps_invoices; rr public.inventory_variant_reservations; v public.inventory_variants; prior brands_private.rehearsal_stock_picks; pid uuid:=gen_random_uuid(); picked numeric; remaining numeric; held numeric; st text; result jsonb; mid uuid; ledger jsonb; ledger_after jsonb; actual public.inventory_movements; open_count int;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Stock picking authority required' using errcode='42501';end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'Pick retry read committed' using errcode='40001';end if;
 if p_reservation_id is null or p_quantity is null or p_quantity<=0 or p_quantity<>trunc(p_quantity) or p_quantity>1000000 or char_length(btrim(coalesce(p_pick_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 then raise exception 'Invalid pick confirmation' using errcode='22023';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant pick authority required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and client_id=a.client_id and is_test and excluded_from_reports and not coalesce(is_archived,false) for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=i.id;
 if ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into pr from brands_private.rehearsal_production_releases where order_id=o.id and request_id=p_request_id and tenant_id=o.tenant_id and accepted_revision_id=a.accepted_revision_id and phase='frozen' for update;
 if not found or o.status<>'in_production' or o.pipeline_stage<>'preflight' then raise exception 'Production release required' using errcode='23514';end if;
 select * into al from brands_private.rehearsal_customer_allocations where order_id=o.id and po_id=pr.po_id and request_id=p_request_id and tenant_id=o.tenant_id and phase='frozen' and reservation_ids=pr.reservation_ids for update;
 if not found or not p_reservation_id=any(al.reservation_ids) then raise exception 'Exact order reservation required' using errcode='42501';end if;
 select * into rr from public.inventory_variant_reservations where id=p_reservation_id and tenant_id=o.tenant_id and order_id=o.id for update;
 if not found or not exists(select 1 from jsonb_array_elements(al.plan) j join public.order_line_component_snapshots s on s.id=rr.order_line_component_snapshot_id and s.order_id=o.id and s.tenant_id=o.tenant_id and s.is_current and s.resolved_inventory_variant_id=rr.inventory_variant_id and s.component_type='blank_garment' where j->>'snapshot_id'=s.id::text and j->>'variant_id'=rr.inventory_variant_id::text and j->>'line_id'=rr.line_id and j->>'key'=rr.idempotency_key and (j->>'quantity')::numeric=rr.quantity) then raise exception 'Reservation snapshot changed' using errcode='40001';end if;
 select * into prior from brands_private.rehearsal_stock_picks p where p.tenant_id=o.tenant_id and p.order_id=o.id and lower(p.pick_reference)=lower(btrim(p_pick_reference)) for update;
 if found then
  if prior.phase<>'frozen' or prior.actor_id<>auth.uid() or prior.reservation_id<>rr.id or prior.quantity<>p_quantity or prior.evidence is distinct from btrim(p_evidence) then raise exception 'Existing pick requires review' using errcode='40001';end if;
  return jsonb_build_object('pick_id',prior.id,'movement_id',prior.movement_id,'picked_now',prior.quantity,'replayed',true,'historical_pick',true,'dispatch_enabled',false);
 end if;
 if rr.status<>'active' then raise exception 'Active reservation required' using errcode='23514';end if;
 select * into v from public.inventory_variants where id=rr.inventory_variant_id and tenant_id=o.tenant_id and is_active for update;
 if not found or v.balance_verified_at is null or v.balance_verified_at>now() or v.balance_verified_at<now()-interval '24 hours' or v.on_hand_qty<>trunc(v.on_hand_qty) then raise exception 'Verified physical stock required' using errcode='23514';end if;
 select coalesce(sum(p.quantity),0) into picked from brands_private.rehearsal_stock_picks p where p.reservation_id=rr.id and p.phase='frozen';
 if exists(select 1 from public.inventory_movements m where m.related_reservation_id=rr.id and not exists(select 1 from brands_private.rehearsal_stock_picks p where p.movement_id=m.id and p.phase='frozen' and p.quantity=-m.quantity_delta and m.movement_type='order_pick')) then raise exception 'Pick ledger requires review' using errcode='23514';end if;
 remaining:=rr.quantity-picked-p_quantity;
 if remaining<0 then raise exception 'Pick exceeds remaining reservation' using errcode='23514';end if;
 select coalesce(sum(r.quantity-case when exists(select 1 from brands_private.rehearsal_customer_allocations ca where ca.order_id=r.order_id) then coalesce((select sum(p.quantity) from brands_private.rehearsal_stock_picks p where p.reservation_id=r.id and p.phase='frozen'),0) else 0 end),0) into held from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active';
 if held>v.on_hand_qty or held<0 or p_quantity>v.on_hand_qty then raise exception 'Reserved stock shortfall' using errcode='23514';end if;
 st:=case when remaining=0 then 'consumed' else 'active' end;
 insert into brands_private.rehearsal_stock_picks(id,order_id,tenant_id,reservation_id,variant_id,inventory_product_id,actor_id,pick_reference,evidence,quantity,before_qty,after_qty,result_status,phase)
 values(pid,o.id,o.tenant_id,rr.id,v.id,v.inventory_product_id,auth.uid(),btrim(p_pick_reference),btrim(p_evidence),p_quantity,v.on_hand_qty,v.on_hand_qty-p_quantity,st,'posting');
 result:=public.inventory_consume_reservation(o.tenant_id,rr.id,p_quantity,'order_pick','Brands pick '||pid::text);
 mid:=(result->'movement'->>'id')::uuid;
 select * into actual from public.inventory_movements where id=mid and related_reservation_id=rr.id and related_order_id=o.id and tenant_id=o.tenant_id and movement_type='order_pick' and quantity_before=v.on_hand_qty and quantity_after=v.on_hand_qty-p_quantity and quantity_delta=-p_quantity and created_by=auth.uid();
 if not found or result->>'resulting_status' is distinct from st or (result->>'remaining_quantity')::numeric is distinct from remaining then raise exception 'Canonical pick mismatch';end if;
 update brands_private.rehearsal_stock_picks set movement_id=mid,phase='frozen' where id=pid;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger_after from public.invoice_payments p where p.invoice_id=i.id;
 if ledger_after is distinct from ledger or not exists(select 1 from public.inventory_variants where id=v.id and on_hand_qty=v.on_hand_qty-p_quantity) or not exists(select 1 from public.inventory_variant_reservations where id=rr.id and status=st and quantity=rr.quantity) or not exists(select 1 from public.orders where id=o.id and status='in_production' and pipeline_stage='preflight' and payment_status='reconciliation_required') then raise exception 'Pick invariant';end if;
 select count(*) into open_count from public.inventory_variant_reservations where order_id=o.id and status='active';
 return jsonb_build_object('pick_id',pid,'movement_id',mid,'picked_now',p_quantity,'remaining',remaining,'reservation_status',st,'all_picked',open_count=0,'replayed',false,'dispatch_enabled',false);
end $$;
revoke all on function public.rehearse_brands_pick_stock(uuid,uuid,uuid,text,numeric,text) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_pick_stock(uuid,uuid,uuid,text,numeric,text) to authenticated;
select brands_private.rehearsal_patch_action('public.rehearse_brands_pick_stock(uuid,uuid,uuid,text,numeric,text)'::regprocedure,'pick',true);

do $pick_before_release$
declare o uuid:=current_setting('brands.test.created_order')::uuid; rr uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 select id into rr from public.inventory_variant_reservations where order_id=o and inventory_variant_id=current_setting('brands.test.iv')::uuid;
 begin perform public.rehearse_brands_pick_stock(current_setting('brands.test.map_rid')::uuid,o,rr,'PICK-BEFORE',1,'Fixture physical pick');raise exception 'Unreleased pick accepted';exception when check_violation then if sqlerrm<>'Production release required' then raise;end if;end;
end $pick_before_release$;

set local role authenticated;
do $release_checks$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;p uuid:=current_setting('brands.test.purchase_id')::uuid;rev uuid:=current_setting('brands.test.order_revision')::uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_release_production(rid,o,p,rev,'Fixture release decision');raise exception 'Customer release accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_release_production(rid,o,p,rev,'Fixture release decision');raise exception 'Allocator self release accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
 begin perform public.rehearse_brands_release_production(rid,o,p,gen_random_uuid(),'Fixture release decision');raise exception 'Wrong revision accepted';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_release_production(rid,o,p,rev,'');raise exception 'Missing reason accepted';exception when invalid_parameter_value then null;end;
 begin update public.orders set status='in_production',pipeline_stage='preflight',production_hold_reason=null where id=o;raise exception 'Direct release bypass';exception when insufficient_privilege then null;end;
end $release_checks$;
reset role;
do $release_stock_checks$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;p uuid:=current_setting('brands.test.purchase_id')::uuid;rev uuid:=current_setting('brands.test.order_revision')::uuid;v uuid:=current_setting('brands.test.iv')::uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
 begin
  update public.inventory_variants set balance_verified_at=now()-interval '25 hours' where id=v;
  perform public.rehearse_brands_release_production(rid,o,p,rev,'Fixture release decision');raise exception 'Stale stock release accepted';
 exception when check_violation then if sqlerrm<>'STOCK_REVIEW_REQUIRED' then raise;end if;end;
 begin
  update public.inventory_variants set on_hand_qty=3 where id=v;
  perform public.rehearse_brands_release_production(rid,o,p,rev,'Fixture release decision');raise exception 'Insufficient stock release accepted';
 exception when check_violation then if sqlerrm<>'STOCK_REVIEW_REQUIRED' then raise;end if;end;
 if exists(select 1 from brands_private.rehearsal_production_releases where order_id=o) then raise exception 'Failed release left authority';end if;
end $release_stock_checks$;
set local role authenticated;
do $release$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;p uuid:=current_setting('brands.test.purchase_id')::uuid;rev uuid:=current_setting('brands.test.order_revision')::uuid;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
 d:=public.rehearse_brands_release_production(rid,o,p,rev,'Fixture release decision');
 if d->>'status' is distinct from 'in_production' or d->>'pipeline_stage' is distinct from 'preflight' or d->>'replayed' is distinct from 'false' or d->>'stock_consumed' is distinct from 'false' or d->>'dispatch_enabled' is distinct from 'false' then raise exception 'Release result %',d;end if;
 d:=public.rehearse_brands_release_production(rid,o,p,rev,'Fixture release decision');
 if d->>'replayed' is distinct from 'true' or d->>'historical_release' is distinct from 'true' then raise exception 'Replay result %',d;end if;
 begin perform public.rehearse_brands_release_production(rid,o,p,rev,'Fixture changed release reason');raise exception 'Changed replay accepted';exception when serialization_failure then null;end;
end $release$;
reset role;
do $release_invariants$
declare o uuid:=current_setting('brands.test.created_order')::uuid;p uuid:=current_setting('brands.test.purchase_id')::uuid;v uuid:=current_setting('brands.test.iv')::uuid;rr public.inventory_variant_reservations;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
 select * into rr from public.inventory_variant_reservations where order_id=o and inventory_variant_id=v;
 if not exists(select 1 from public.orders where id=o and status='in_production' and pipeline_stage='preflight' and production_hold_reason is null and is_test and excluded_from_reports and payment_status='reconciliation_required' and deposit_paid=0)
 or (select count(*) from brands_private.rehearsal_production_releases where order_id=o and phase='frozen' and actor_id=current_setting('brands.test.releaser')::uuid and allocator_id=current_setting('brands.test.receiver')::uuid)<>1
 or (select count(*) from public.inventory_variant_reservations where order_id=o and status='active')<>2
 or not exists(select 1 from public.inventory_variants where id=v and on_hand_qty=4)
 or (select count(*) from public.inventory_movements where related_order_id=o or related_purchase_order_id=p)<>2
 or (select count(*) from public.order_stage_history where order_id=o and from_stage='received' and to_stage='preflight')<>1 then raise exception 'Release final invariant';end if;
 begin update public.orders set status='ready' where id=o;raise exception 'Ready bypass';exception when insufficient_privilege then null;end;
 begin update public.orders set payment_status='paid' where id=o;raise exception 'Payment bypass';exception when insufficient_privilege then null;end;
 begin perform public.inventory_consume_reservation(rr.tenant_id,rr.id,1,'order_pick','Premature pick');raise exception 'Stock consumption bypass';exception when insufficient_privilege then null;end;
end $release_invariants$;
set local role anon;
do $anon_release$ begin begin perform public.rehearse_brands_release_production(null,null,null,null,null);raise exception 'Anon release';exception when insufficient_privilege then null;end;end $anon_release$;
reset role;


do $pick_context$
declare o uuid:=current_setting('brands.test.created_order')::uuid; rr public.inventory_variant_reservations; rr2 public.inventory_variant_reservations;
begin
 select * into rr from public.inventory_variant_reservations where order_id=o and inventory_variant_id=current_setting('brands.test.iv')::uuid;
 select * into rr2 from public.inventory_variant_reservations where order_id=o and inventory_variant_id=current_setting('brands.test.iv2')::uuid;
 if rr.quantity<>4 or rr2.id is null then raise exception 'Fixture reservation mismatch';end if;
 perform set_config('brands.test.pick_rr',rr.id::text,true);perform set_config('brands.test.pick_rr2',rr2.id::text,true);perform set_config('brands.test.pick_qty2',rr2.quantity::text,true);
end $pick_context$;
set local role authenticated;
do $pick_partial$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;rr uuid:=current_setting('brands.test.pick_rr')::uuid;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-001',1,'Fixture physical pick');raise exception 'Customer pick accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_pick_stock(rid,o,gen_random_uuid(),'PICK-001',1,'Fixture physical pick');raise exception 'Unrelated reservation accepted';exception when insufficient_privilege then null;end;
 begin perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-001',1.5,'Fixture physical pick');raise exception 'Fractional pick accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-001',5,'Fixture physical pick');raise exception 'Excess pick accepted';exception when check_violation then null;end;
 begin perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-001',1,'');raise exception 'Missing evidence accepted';exception when invalid_parameter_value then null;end;
 d:=public.rehearse_brands_pick_stock(rid,o,rr,'PICK-001',1,'Fixture physical pick');
 if d->>'reservation_status' is distinct from 'active' or (d->>'remaining')::numeric is distinct from 3::numeric or d->>'all_picked' is distinct from 'false' or d->>'replayed' is distinct from 'false' then raise exception 'Partial pick %',d;end if;
 perform set_config('brands.test.pick_movement',d->>'movement_id',true);
 d:=public.rehearse_brands_pick_stock(rid,o,rr,'pick-001',1,'Fixture physical pick');
 if d->>'movement_id' is distinct from current_setting('brands.test.pick_movement') or d->>'replayed' is distinct from 'true' then raise exception 'Pick replay %',d;end if;
 begin perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-001',2,'Fixture physical pick');raise exception 'Changed retry accepted';exception when serialization_failure then null;end;
end $pick_partial$;
reset role;
do $partial_pick_assert$
declare o uuid:=current_setting('brands.test.created_order')::uuid;rr public.inventory_variant_reservations;v uuid:=current_setting('brands.test.iv')::uuid;
begin
 select * into rr from public.inventory_variant_reservations where id=current_setting('brands.test.pick_rr')::uuid;
 if rr.status<>'active' or rr.quantity<>4 or not exists(select 1 from public.inventory_variant_availability_v where inventory_variant_id=v and on_hand_qty=3 and reserved_qty=3 and available_qty=0)
 or (select count(*) from public.inventory_movements where related_reservation_id=rr.id and movement_type='order_pick' and quantity_delta=-1)<>1 then raise exception 'Partial availability invariant';end if;
 begin perform public.inventory_consume_reservation(rr.tenant_id,rr.id,1,'order_pick','Unauthorised direct pick');raise exception 'Legacy direct pick accepted';exception when insufficient_privilege then null;end;
 begin update public.inventory_variant_reservations set status='consumed' where id=rr.id;raise exception 'Direct consumption accepted';exception when insufficient_privilege then null;end;
 begin update public.inventory_movements set quantity_delta=-2 where id=current_setting('brands.test.pick_movement')::uuid;raise exception 'Pick movement editing accepted';exception when insufficient_privilege then null;end;
 if not exists(select 1 from public.inventory_variant_availability_v where inventory_variant_id=v and on_hand_qty=3 and reserved_qty=3 and available_qty=0) then raise exception 'Failed operation altered stock';end if;
end $partial_pick_assert$;
do $pick_stale$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;rr uuid:=current_setting('brands.test.pick_rr')::uuid;v uuid:=current_setting('brands.test.iv')::uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin
 update public.inventory_variants set balance_verified_at=now()-interval '25 hours' where id=v;
 perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-002',3,'Fixture final physical pick');raise exception 'Stale pick accepted';
 exception when check_violation then if sqlerrm<>'Verified physical stock required' then raise;end if;end;
 begin
 update public.inventory_variants set on_hand_qty=2 where id=v;
 perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-002',1,'Fixture final physical pick');raise exception 'Reserved shortfall accepted';
 exception when check_violation then if sqlerrm<>'Reserved stock shortfall' then raise;end if;end;
end $pick_stale$;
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
select brands_private.rehearsal_patch_action('brands_private.rehearsal_quality_manifest(uuid,uuid)'::regprocedure,'manifest',true);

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
select brands_private.rehearsal_patch_action('public.rehearse_brands_inspect_quality(uuid,uuid,text,text,jsonb)'::regprocedure,'inspect',true);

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
select brands_private.rehearsal_patch_action('public.rehearse_brands_pack_ready(uuid,uuid,text,text,integer,jsonb)'::regprocedure,'pack',true);

do $qa_before_complete$
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_inspect_quality(current_setting('brands.test.map_rid')::uuid,current_setting('brands.test.created_order')::uuid,'QC-001','Fixture inspection evidence','[]');raise exception 'Incomplete picking inspected';exception when check_violation then if sqlerrm<>'Complete stock picking required' then raise;end if;end;
end $qa_before_complete$;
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
declare v public.inventory_variants; c brands_private.rehearsal_stock_counts; cid uuid:=gen_random_uuid(); mid uuid:=gen_random_uuid(); stamp timestamptz:=now(); held numeric; ref text:=lower(btrim(p_reference));
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') or current_setting('transaction_isolation')<>'read committed' then raise exception 'Stock count authority required' using errcode='42501';end if;
 if p_count is null or p_count<0 or p_count<>trunc(p_count) or p_count>1000000 or p_expected_balance is null or char_length(coalesce(ref,'')) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 then raise exception 'Invalid count evidence' using errcode='22023';end if;
 select x.* into v from public.inventory_variants x join brands_private.rehearsal_ledger_variants e on e.variant_id=x.id and e.tenant_id=x.tenant_id where x.id=p_variant_id and x.is_active and public.can_access_tenant(x.tenant_id) and public.inventory_can_review_tenant(x.tenant_id) for update of x;
 if not found then raise exception 'Enrolled variant unavailable' using errcode='42501';end if;
 if not exists(select 1 from brands_private.rehearsal_pilot_switch sw join brands_private.rehearsal_action_grants g on g.tenant_id=sw.tenant_id where sw.tenant_id=v.tenant_id and sw.enabled and g.actor_id=auth.uid() and g.capability='count') then raise exception 'Explicit manufacturing count authority required' using errcode='42501';end if;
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


insert into brands_private.rehearsal_ledger_variants select id,tenant_id from public.inventory_variants where id in(current_setting('brands.test.iv')::uuid,current_setting('brands.test.iv2')::uuid);
do $count_tests$
declare v public.inventory_variants; d jsonb; mid uuid; actor uuid; o uuid:=current_setting('brands.test.created_order')::uuid;
begin
 select * into v from public.inventory_variants where id=current_setting('brands.test.iv')::uuid;
 select a.id into actor from auth.users a join public.users u on u.auth_user_id=a.id and u.is_active and u.role='admin' join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=v.tenant_id and m.status='active' and m.tenant_role in ('owner','admin') limit 1;
 if actor is null then raise exception 'Count reviewer missing';end if;
 perform set_config('brands.test.count_actor',actor::text,true);perform set_config('request.jwt.claim.sub',actor::text,true);
 begin update public.inventory_variants set on_hand_qty=99 where id=v.id;raise exception 'Direct stock update allowed';exception when insufficient_privilege then null;end;
 begin update public.inventory_variants set balance_verified_at=now()+interval '1 hour' where id=v.id;raise exception 'Direct verification allowed';exception when insufficient_privilege then null;end;
 begin insert into public.inventory_movements(tenant_id,inventory_product_id,inventory_variant_id,movement_type,quantity_before,quantity_after,quantity_delta,reason,created_by) values(v.tenant_id,v.inventory_product_id,v.id,'count',3,3,0,'Forged count',actor);raise exception 'Forged movement accepted';exception when insufficient_privilege then null;end;
 begin
  d:=public.rehearse_brands_count_stock(v.id,'COUNT-SHORT','Fixture physical count evidence',2,3);
  if d->>'requires_review' is distinct from 'true' or (d->>'shortfall')::numeric<>1 or (d->>'outstanding_reserved_qty')::numeric<>3 then raise exception 'Shortfall mismatch %',d;end if;
  if not exists(select 1 from public.inventory_variants where id=v.id and on_hand_qty=2) then raise exception 'Physical truth not recorded';end if;
  perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
  begin perform public.rehearse_brands_pick_stock(current_setting('brands.test.map_rid')::uuid,o,current_setting('brands.test.pick_rr')::uuid,'PICK-SHORT',1,'Fixture blocked picking');raise exception 'Shortfall pick allowed';exception when check_violation then if sqlerrm<>'Reserved stock shortfall' then raise;end if;end;
  raise exception using errcode='P0002',message='Count shortfall branch verified';
 exception when no_data_found then if sqlerrm<>'Count shortfall branch verified' then raise;end if;end;
 d:=public.rehearse_brands_count_stock(v.id,'COUNT-001','Fixture confirmed physical count',3,3);mid:=(d->>'movement_id')::uuid;
 if d->>'requires_review' is distinct from 'false' or (d->>'outstanding_reserved_qty')::numeric<>3 or not exists(select 1 from public.inventory_movements where id=mid and movement_type='count' and quantity_delta=0) then raise exception 'Count mismatch %',d;end if;
 d:=public.rehearse_brands_count_stock(v.id,'count-001','Fixture confirmed physical count',3,3);
 if d->>'replayed' is distinct from 'true' or d->>'movement_id' is distinct from mid::text then raise exception 'Count retry mismatch';end if;
 begin perform public.rehearse_brands_count_stock(v.id,'COUNT-001','Fixture confirmed physical count',4,3);raise exception 'Changed count retry accepted';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_count_stock(v.id,'COUNT-002','Fixture stale baseline',4,2);raise exception 'Stale count accepted';exception when serialization_failure then null;end;
 begin update public.inventory_movements set reason='tampered' where id=mid;raise exception 'Count edit allowed';exception when insufficient_privilege then null;end;
 begin delete from public.inventory_movements where id=mid;raise exception 'Count delete allowed';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_count_stock(v.id,'COUNT-003','Fixture customer count',3,3);raise exception 'Customer count allowed';exception when insufficient_privilege then null;end;
end $count_tests$;


set local role authenticated;
do $pick_complete$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;rr uuid:=current_setting('brands.test.pick_rr')::uuid;rr2 uuid:=current_setting('brands.test.pick_rr2')::uuid;q2 numeric:=current_setting('brands.test.pick_qty2')::numeric;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-002',4,'Fixture final physical pick');raise exception 'Cumulative excess accepted';exception when check_violation then null;end;
 d:=public.rehearse_brands_pick_stock(rid,o,rr,'PICK-002',3,'Fixture final physical pick');
 if d->>'reservation_status' is distinct from 'consumed' or (d->>'remaining')::numeric is distinct from 0::numeric or d->>'all_picked' is distinct from 'false' then raise exception 'First line completion %',d;end if;
 begin perform public.rehearse_brands_pick_stock(rid,o,rr,'PICK-003',1,'Fixture extra pick');raise exception 'Consumed line picked again';exception when check_violation then null;end;
 d:=public.rehearse_brands_pick_stock(rid,o,rr2,'PICK-003',q2,'Fixture second variant pick');
 if d->>'reservation_status' is distinct from 'consumed' or d->>'all_picked' is distinct from 'true' or d->>'dispatch_enabled' is distinct from 'false' then raise exception 'Complete pick %',d;end if;
end $pick_complete$;
reset role;
do $pick_final$
declare o uuid:=current_setting('brands.test.created_order')::uuid;v uuid:=current_setting('brands.test.iv')::uuid;v2 uuid:=current_setting('brands.test.iv2')::uuid;q2 numeric:=current_setting('brands.test.pick_qty2')::numeric;
begin
 if (select count(*) from brands_private.rehearsal_stock_picks where order_id=o and phase='frozen')<>3 or (select count(*) from public.inventory_movements where related_order_id=o and movement_type='order_pick')<>3
 or (select sum(quantity_delta) from public.inventory_movements where related_order_id=o and movement_type='order_pick')<>-(4+q2)
 or (select count(*) from public.inventory_variant_reservations where order_id=o and status='consumed')<>2
 or not exists(select 1 from public.inventory_variant_availability_v where inventory_variant_id=v and on_hand_qty=0 and reserved_qty=0 and available_qty=0)
 or not exists(select 1 from public.inventory_variant_availability_v where inventory_variant_id=v2 and on_hand_qty=10-q2 and reserved_qty=0 and available_qty=10-q2)
 or not exists(select 1 from public.orders where id=o and status='in_production' and pipeline_stage='preflight' and payment_status='reconciliation_required' and is_test and excluded_from_reports) then raise exception 'Final pick invariant';end if;
 begin update public.orders set status='ready' where id=o;raise exception 'Ready bypass';exception when insufficient_privilege then null;end;
end $pick_final$;
set local role anon;
do $anon_pick$ begin begin perform public.rehearse_brands_pick_stock(null,null,null,null,null,null);raise exception 'Anonymous pick';exception when insufficient_privilege then null;end;end $anon_pick$;
reset role;


do $qa_context$
declare o uuid:=current_setting('brands.test.created_order')::uuid; q jsonb; p jsonb;
begin
 select jsonb_agg(jsonb_build_object('reservation_id',r.id,'accepted_qty',r.quantity,'rejected_qty',0,'identity_ok',true,'condition_ok',true) order by r.id),jsonb_agg(jsonb_build_object('reservation_id',r.id,'packed_qty',r.quantity,'packaging_ok',true) order by r.id) into q,p from public.inventory_variant_reservations r where r.order_id=o;
 perform set_config('brands.test.qa_lines',q::text,true);
 perform set_config('brands.test.pack_lines',p::text,true);
end $qa_context$;
set local role authenticated;
do $qa_checks$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;q jsonb:=current_setting('brands.test.qa_lines')::jsonb;p jsonb:=current_setting('brands.test.pack_lines')::jsonb;bad jsonb;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_inspect_quality(rid,o,'QC-001','Fixture inspection evidence',q);raise exception 'Customer inspection accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',1,p);raise exception 'Uninspected order packed';exception when check_violation then if sqlerrm<>'Passed quality inspection required' then raise;end if;end;
 begin perform public.rehearse_brands_inspect_quality(rid,o,'QC-001','Fixture inspection evidence',jsonb_build_array(q->0));raise exception 'Missing line accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_inspect_quality(rid,o,'QC-001','Fixture inspection evidence',jsonb_build_array(q->0,q->0));raise exception 'Duplicate line accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_inspect_quality(rid,o,'QC-001','Fixture inspection evidence',jsonb_set(q,'{0,accepted_qty}','0'));raise exception 'Incorrect quantity accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_inspect_quality(rid,o,'QC-001','',q);raise exception 'Missing evidence accepted';exception when invalid_parameter_value then null;end;
end $qa_checks$;
reset role;
do $qa_failure_branch$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;q jsonb:=current_setting('brands.test.qa_lines')::jsonb;p jsonb:=current_setting('brands.test.pack_lines')::jsonb;bad jsonb;d jsonb;
begin
 -- Exercise the failed branch in a nested rollback so the same test order can test passing.
 begin
  perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
  bad:=jsonb_set(jsonb_set(jsonb_set(q,'{0,accepted_qty}',to_jsonb((q->0->>'accepted_qty')::numeric-1)),'{0,rejected_qty}','1'),'{0,condition_ok}','false');
  d:=public.rehearse_brands_inspect_quality(rid,o,'QC-FAIL','Fixture rejected garment',bad);
  if d->>'passed' is distinct from 'false' or d->>'packing_allowed' is distinct from 'false' or not exists(select 1 from public.orders where id=o and status='in_production' and pipeline_stage='qa_failed' and production_hold_reason is not null) then raise exception 'Failed inspection invariant %',d;end if;
  perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
  begin perform public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',1,p);raise exception 'Failed inspection packed';exception when check_violation then if sqlerrm<>'Passed quality inspection required' then raise;end if;end;
  begin update public.orders set status='ready',pipeline_stage='ready' where id=o;raise exception 'Failed QA direct ready';exception when insufficient_privilege then null;end;
  raise exception using errcode='P0002',message='Fixture failed QA branch verified';
 exception when no_data_found then if sqlerrm<>'Fixture failed QA branch verified' then raise;end if;end;
 if exists(select 1 from brands_private.rehearsal_quality_inspections where order_id=o) or not exists(select 1 from public.orders where id=o and pipeline_stage='preflight') then raise exception 'Failed branch rollback invariant';end if;
end $qa_failure_branch$;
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
select brands_private.rehearsal_patch_action('public.rehearse_brands_fulfil_order(uuid,uuid,text,text,text,text,text,text,text)'::regprocedure,'fulfil',true);

do $fulfil_before_packing$
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_fulfil_order(current_setting('brands.test.map_rid')::uuid,current_setting('brands.test.created_order')::uuid,'collection','COL-001','Fixture signed collection','Fixture collection point');raise exception 'Unpacked collection accepted';exception when check_violation then if sqlerrm<>'Passed quality inspection required' then raise;end if;end;
end $fulfil_before_packing$;

do $delegation_checks$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;p uuid:=current_setting('brands.test.purchase_id')::uuid;q jsonb:=current_setting('brands.test.qa_lines')::jsonb;pk jsonb:=current_setting('brands.test.pack_lines')::jsonb;d jsonb;t uuid;u uuid:=current_setting('brands.test.delegated')::uuid;
begin
 select tenant_id into t from public.orders where id=o;
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform brands_private.rehearsal_require_action(rid,'inspect');
 begin perform public.rehearse_brands_pack_ready(rid,o,'PACK-X','Fixture packing evidence',1,pk);raise exception 'Inspect-only staff packed';exception when insufficient_privilege then if sqlerrm<>'Explicit manufacturing action authority required' then raise;end if;end;
 begin perform public.rehearse_brands_approve_purchase(rid,o,p,315,'Fixture quote','Fixture approval reason');raise exception 'Inspect-only staff approved PO';exception when insufficient_privilege then if sqlerrm<>'Explicit manufacturing action authority required' then raise;end if;end;
 begin perform public.rehearse_brands_pick_stock(rid,o,current_setting('brands.test.pick_rr')::uuid,'PICK-X',1,'Fixture picking evidence');raise exception 'Inspect-only staff picked';exception when insufficient_privilege then if sqlerrm<>'Explicit manufacturing action authority required' then raise;end if;end;
 begin perform brands_private.rehearsal_require_action(gen_random_uuid(),'inspect');raise exception 'Unknown request permitted';exception when insufficient_privilege then null;end;
 begin
  delete from brands_private.rehearsal_action_grants where tenant_id=t and actor_id=u and capability='inspect';
  begin perform brands_private.rehearsal_require_action(rid,'inspect');raise exception 'Revoked grant allowed';exception when insufficient_privilege then null;end;
  raise exception using errcode='P0002',message='Revocation verified';
 exception when no_data_found then if sqlerrm<>'Revocation verified' then raise;end if;end;
 begin
  update public.users set is_active=false where auth_user_id=u;
  begin perform brands_private.rehearsal_require_action(rid,'inspect');raise exception 'Inactive staff allowed';exception when insufficient_privilege then null;end;
  raise exception using errcode='P0002',message='Inactive user verified';
 exception when no_data_found then if sqlerrm<>'Inactive user verified' then raise;end if;end;
 begin
  update public.tenant_memberships set status='suspended' where tenant_id=t and auth_user_id=u;
  begin perform brands_private.rehearsal_require_action(rid,'inspect');raise exception 'Inactive membership allowed';exception when insufficient_privilege then null;end;
  raise exception using errcode='P0002',message='Inactive membership verified';
 exception when no_data_found then if sqlerrm<>'Inactive membership verified' then raise;end if;end;
 begin
  d:=public.rehearse_brands_inspect_quality(rid,o,'QC-DELEGATED','Fixture delegated inspection evidence',q);
  if d->>'passed' is distinct from 'true' or not exists(select 1 from brands_private.rehearsal_quality_inspections where order_id=o and actor_id=u and phase='frozen') then raise exception 'Delegated quality action failed %',d;end if;
  perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
  d:=public.rehearse_brands_pack_ready(rid,o,'PACK-DELEGATED','Fixture independent packing',1,pk);
  if d->>'status' is distinct from 'ready' then raise exception 'Independent packing failed %',d;end if;
  raise exception using errcode='P0002',message='Delegated workflow verified';
 exception when no_data_found then if sqlerrm<>'Delegated workflow verified' then raise;end if;end;
end $delegation_checks$;
set local role authenticated;
do $qa_pass$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;q jsonb:=current_setting('brands.test.qa_lines')::jsonb;p jsonb:=current_setting('brands.test.pack_lines')::jsonb;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 d:=public.rehearse_brands_inspect_quality(rid,o,'QC-001','Fixture inspection evidence',q);
 if d->>'passed' is distinct from 'true' or d->>'pipeline_stage' is distinct from 'qa' or d->>'replayed' is distinct from 'false' then raise exception 'Inspection result %',d;end if;
 d:=public.rehearse_brands_inspect_quality(rid,o,'QC-001','Fixture inspection evidence',q);
 if d->>'replayed' is distinct from 'true' then raise exception 'Inspection replay';end if;
 begin perform public.rehearse_brands_inspect_quality(rid,o,'QC-001','Changed inspection evidence',q);raise exception 'Changed QA replay';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',1,p);raise exception 'Inspector packed own approval';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
 begin perform public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',1,jsonb_set(p,'{0,packed_qty}','0'));raise exception 'Wrong packed quantity accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',1,jsonb_set(p,'{0,packaging_ok}','false'));raise exception 'Bad packaging accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',0,p);raise exception 'Zero parcels accepted';exception when invalid_parameter_value then null;end;
 d:=public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',1,p);
 if d->>'status' is distinct from 'ready' or d->>'replayed' is distinct from 'false' or d->>'dispatch_enabled' is distinct from 'false' then raise exception 'Packing result %',d;end if;
 d:=public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',1,p);
 if d->>'replayed' is distinct from 'true' then raise exception 'Packing replay';end if;
 begin perform public.rehearse_brands_pack_ready(rid,o,'PACK-001','Fixture packing evidence',2,p);raise exception 'Changed packing replay';exception when serialization_failure then null;end;
end $qa_pass$;
reset role;
do $qa_final$
declare o uuid:=current_setting('brands.test.created_order')::uuid;v uuid:=current_setting('brands.test.iv')::uuid;v2 uuid:=current_setting('brands.test.iv2')::uuid;q2 numeric:=current_setting('brands.test.pick_qty2')::numeric;
begin
 if not exists(select 1 from public.orders where id=o and status='ready' and pipeline_stage='ready' and production_detail_stage='packing' and production_hold_reason is null and payment_status='reconciliation_required' and deposit_paid=0 and is_test and excluded_from_reports)
 or (select count(*) from brands_private.rehearsal_quality_inspections where order_id=o and passed and phase='frozen')<>1
 or (select count(*) from brands_private.rehearsal_packing_records where order_id=o and phase='frozen' and parcel_count=1 and actor_id<>inspector_id)<>1
 or (select count(*) from public.order_stage_history where order_id=o and ((from_stage='preflight' and to_stage='qa') or (from_stage='qa' and to_stage='ready')))<>2
 or (select count(*) from public.inventory_movements where related_order_id=o and movement_type='order_pick')<>3
 or (select count(*) from public.inventory_variant_reservations where order_id=o and status='consumed')<>2
 or not exists(select 1 from public.inventory_variants where id=v and on_hand_qty=0)
 or not exists(select 1 from public.inventory_variants where id=v2 and on_hand_qty=10-q2) then raise exception 'Final QA invariant';end if;
 begin update public.orders set status='shipped' where id=o;raise exception 'Dispatch bypass';exception when insufficient_privilege then null;end;
 begin update public.orders set status='delivered' where id=o;raise exception 'Delivery bypass';exception when insufficient_privilege then null;end;
end $qa_final$;
set local role anon;
do $qa_anon$ begin
 begin perform public.rehearse_brands_inspect_quality(null,null,null,null,null);raise exception 'Anonymous QA';exception when insufficient_privilege then null;end;
 begin perform public.rehearse_brands_pack_ready(null,null,null,null,null,null);raise exception 'Anonymous packing';exception when insufficient_privilege then null;end;
end $qa_anon$;
reset role;


set local role authenticated;
do $fulfil_checks$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_fulfil_order(rid,o,'collection','COL-001','Fixture signed collection','Fixture collection point');raise exception 'Customer fulfilment accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 begin perform public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','Fixture signed handover','Fixture destination','pep_paxi','TRACK-001',null);raise exception 'Missing PAXI code accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','Fixture signed handover','Fixture destination','pep_paxi',null,'PAXI-001');raise exception 'Missing tracking accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','Fixture signed handover','Fixture destination','unsupported','TRACK-001',null);raise exception 'Unsupported courier accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','','Fixture destination','pep_paxi','TRACK-001','PAXI-001');raise exception 'Missing handover evidence accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','Fixture signed handover','','pep_paxi','TRACK-001','PAXI-001');raise exception 'Missing destination evidence accepted';exception when invalid_parameter_value then null;end;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'delivery','DEL-FINAL','Fixture delivery confirmation','Fixture destination','pep_paxi','TRACK-001','PAXI-001');raise exception 'Delivery without dispatch accepted';exception when check_violation then null;end;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'collection','COL-001','Fixture signed collection','Fixture collection point','pep_paxi','TRACK-001','PAXI-001');raise exception 'Collection with courier accepted';exception when invalid_parameter_value then null;end;
end $fulfil_checks$;
reset role;
do $collection_branch$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;d jsonb;
begin
 begin
  perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
  d:=public.rehearse_brands_fulfil_order(rid,o,'collection','COL-001','Fixture signed collection','Fixture collection point');
  if d->>'status' is distinct from 'delivered' or d->>'courier_booking_created' is distinct from 'false' or not exists(select 1 from public.orders where id=o and status='delivered' and pipeline_stage='complete' and fulfillment_type='collection' and courier is null and tracking_number is null and pep_code is null) then raise exception 'Collection invariant %',d;end if;
  d:=public.rehearse_brands_fulfil_order(rid,o,'collection','COL-001','Fixture signed collection','Fixture collection point');
  if d->>'replayed' is distinct from 'true' then raise exception 'Collection replay';end if;
  begin perform public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','Fixture signed handover','Fixture destination','pep_paxi','TRACK-001','PAXI-001');raise exception 'Collected order dispatched';exception when check_violation then null;end;
  raise exception using errcode='P0002',message='Fixture collection branch verified';
 exception when no_data_found then if sqlerrm<>'Fixture collection branch verified' then raise;end if;end;
 if exists(select 1 from brands_private.rehearsal_fulfilment_events where order_id=o) or not exists(select 1 from public.orders where id=o and status='ready') then raise exception 'Collection rollback invariant';end if;
end $collection_branch$;
do $tcg_branch$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;d jsonb;
begin
 begin
  perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
  d:=public.rehearse_brands_fulfil_order(rid,o,'dispatch','TCG-001','Fixture signed handover','Fixture destination','the_courier_guy','TCG-TRACK-001');
  if d->>'status' is distinct from 'shipped' or not exists(select 1 from public.orders where id=o and status='shipped' and courier='the_courier_guy' and tracking_number='TCG-TRACK-001' and pep_code is null) then raise exception 'TCG invariant %',d;end if;
  perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
  d:=public.rehearse_brands_fulfil_order(rid,o,'delivery','TCG-FINAL','Fixture proof of delivery','Fixture destination','the_courier_guy','TCG-TRACK-001');
  if d->>'status' is distinct from 'delivered' then raise exception 'TCG delivery %',d;end if;
  raise exception using errcode='P0002',message='Fixture courier branch verified';
 exception when no_data_found then if sqlerrm<>'Fixture courier branch verified' then raise;end if;end;
end $tcg_branch$;
-- FIN-01 REVIEW ONLY. Read-model change; no payment or retail mirror writes.
-- Preserve existing owner/tenant checks, balance visibility and legacy NULL contract.
do $patch$
declare d text; n text;
begin
 if (select md5(prosrc) from pg_proc where oid='brands_private.order_financial_summary(uuid,uuid,uuid,boolean)'::regprocedure) is distinct from 'ce6782ab9922cab116cbf700f97cff31' then raise exception 'Financial projection source changed; review';end if;
 d:=pg_get_functiondef('brands_private.order_financial_summary(uuid,uuid,uuid,boolean)'::regprocedure);
 n:=replace(d,$old$declare ord public.orders;i uuid;d jsonb;n integer;$old$,$new$declare ord public.orders;i uuid;d jsonb;n integer; projection jsonb;$new$);
 n:=replace(n,$old$ if not found then return null;end if;$old$,$new$ if not found then return null;end if;
 projection:=jsonb_build_object('operational_status',ord.status,'payment_authority','invoice_ledger','order_checkout_allowed',false,'release_enabled',false);$new$);
 n:=replace(n,$old$return jsonb_build_object('financial_state','review_required','order_checkout_allowed',false,'release_enabled',false);$old$,$new$return projection||jsonb_build_object('financial_state','review_required','presentation_status','payment_review','payment_review_required',true);$new$);
 n:=replace(n,$old$ return d;
end $old$,$new$ return d||projection||jsonb_build_object(
 'presentation_status',case
   when d->>'financial_state'='manual_evidence_reviewed' and d->>'relation_state'='linked' then ord.status
   when d->>'financial_state'='unpaid' then 'awaiting_payment'
   when d->>'financial_state'='partial_recorded' then 'payment_incomplete'
   else 'payment_review' end,
 'payment_review_required',d->>'financial_state' not in ('manual_evidence_reviewed','unpaid','partial_recorded')
 );
end $new$);
 if n=d or position('presentation_status' in n)=0 or position('return d||projection' in n)=0 or position('if not coalesce(p_show_balance,false)' in n)=0 then raise exception 'Financial projection patch anchors missing';end if;
 execute n;
end $patch$;
revoke all on function brands_private.order_financial_summary(uuid,uuid,uuid,boolean) from public,anon,authenticated,service_role;

do $projection_ready$
declare o public.orders; d jsonb;
begin
 select * into o from public.orders where id=current_setting('brands.test.created_order')::uuid;
 d:=brands_private.order_financial_summary(o.id,o.client_id,o.tenant_id,false);
 if d->>'operational_status' is distinct from 'ready' or d->>'presentation_status' is distinct from 'ready' or d->>'financial_state' is distinct from 'manual_evidence_reviewed' or d->>'order_checkout_allowed' is distinct from 'false' or d ? 'recorded_amount' or d ? 'recorded_balance' or d ? 'invoice_total' then raise exception 'Ready projection mismatch %',d;end if;
 if brands_private.order_financial_summary(o.id,gen_random_uuid(),o.tenant_id,true) is not null then raise exception 'Cross-client projection';end if;
end $projection_ready$;

set local role authenticated;
do $dispatch$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 d:=public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','Fixture signed handover','Fixture destination','PAXI','TRACK-001','PAXI-001');
 if d->>'status' is distinct from 'shipped' or d->>'replayed' is distinct from 'false' or d->>'payment_changed' is distinct from 'false' then raise exception 'Dispatch result %',d;end if;
 d:=public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','Fixture signed handover','Fixture destination','pep_paxi','TRACK-001','PAXI-001');
 if d->>'replayed' is distinct from 'true' then raise exception 'Dispatch replay';end if;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'dispatch','DIS-001','Fixture signed handover','Fixture destination','pep_paxi','TRACK-002','PAXI-001');raise exception 'Changed tracking replay accepted';exception when serialization_failure then null;end;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'delivery','DEL-FINAL','Fixture proof of delivery','Fixture destination','pep_paxi','TRACK-001','PAXI-001');raise exception 'Self delivery confirmation accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
 begin perform public.rehearse_brands_fulfil_order(rid,o,'delivery','DEL-FINAL','Fixture proof of delivery','Fixture wrong destination','pep_paxi','TRACK-001','PAXI-001');raise exception 'Wrong destination accepted';exception when check_violation then null;end;
 begin perform public.rehearse_brands_fulfil_order(rid,o,'delivery','DEL-FINAL','Fixture proof of delivery','Fixture destination','pep_paxi','TRACK-002','PAXI-001');raise exception 'Wrong tracking accepted';exception when check_violation then null;end;
 begin update public.orders set status='delivered',pipeline_stage='complete' where id=o;raise exception 'Direct delivered bypass';exception when insufficient_privilege then null;end;
 d:=public.rehearse_brands_fulfil_order(rid,o,'delivery','DEL-FINAL','Fixture proof of delivery','Fixture destination','pep_paxi','TRACK-001','PAXI-001');
 if d->>'status' is distinct from 'delivered' or d->>'replayed' is distinct from 'false' then raise exception 'Delivery result %',d;end if;
 d:=public.rehearse_brands_fulfil_order(rid,o,'delivery','DEL-FINAL','Fixture proof of delivery','Fixture destination','pep_paxi','TRACK-001','PAXI-001');
 if d->>'replayed' is distinct from 'true' then raise exception 'Delivery replay';end if;
end $dispatch$;
reset role;
do $fulfil_final$
declare o uuid:=current_setting('brands.test.created_order')::uuid;v uuid:=current_setting('brands.test.iv')::uuid;v2 uuid:=current_setting('brands.test.iv2')::uuid;q2 numeric:=current_setting('brands.test.pick_qty2')::numeric;
begin
 if not exists(select 1 from public.orders where id=o and status='delivered' and pipeline_stage='complete' and fulfillment_type='courier' and courier='pep_paxi' and tracking_number='TRACK-001' and pep_code='PAXI-001' and payment_status='reconciliation_required' and deposit_paid=0 and is_test and excluded_from_reports)
 or (select count(*) from brands_private.rehearsal_fulfilment_events where order_id=o and phase='frozen')<>2
 or (select count(*) from public.order_stage_history where order_id=o and ((from_stage='ready' and to_stage='dispatched') or (from_stage='dispatched' and to_stage='complete')))<>2
 or (select count(*) from public.inventory_movements where related_order_id=o and movement_type='order_pick')<>3
 or (select count(*) from public.inventory_variant_reservations where order_id=o and status='consumed')<>2
 or not exists(select 1 from public.inventory_variants where id=v and on_hand_qty=0)
 or not exists(select 1 from public.inventory_variants where id=v2 and on_hand_qty=10-q2) then raise exception 'Final fulfilment invariant';end if;
 begin update public.orders set tracking_number='CHANGED' where id=o;raise exception 'Direct tracking edit accepted';exception when insufficient_privilege then null;end;
end $fulfil_final$;
set local role anon;
do $fulfil_anon$ begin begin perform public.rehearse_brands_fulfil_order(null,null,null,null,null,null);raise exception 'Anonymous fulfilment';exception when insufficient_privilege then null;end;end $fulfil_anon$;
reset role;


do $spec_final$
declare oid uuid:=current_setting('brands.test.created_order')::uuid;iid uuid:=current_setting('brands.test.order_invoice')::uuid;qid uuid:=current_setting('brands.test.order_quote')::uuid;rev uuid:=current_setting('brands.test.order_revision')::uuid;d jsonb;
begin
 if current_setting('brands.test.lock_manifest')::jsonb is distinct from (select jsonb_agg(to_jsonb(x) order by x.id) from public.order_line_component_snapshots x where x.order_id=oid)
 or not exists(select 1 from public.orders where id=oid and status='delivered' and pipeline_stage='complete' and payment_status='reconciliation_required')
 or not exists(select 1 from public.opps_quotes where id=qid and accepted_revision_id=rev and current_revision_id=rev and converted_order_id=oid and total=1200)
 or not exists(select 1 from public.opps_invoices where id=iid and source_order_id=oid and total=1200)
 or (select count(*) from public.invoice_payments where invoice_id=iid)<>1 then raise exception 'Final accepted specification invariant';end if;
 -- Adverse financial evidence must remain recordable; no manufacturing release on disputed evidence.
 begin
  perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
  perform public.admin_review_brands_payment_evidence(current_setting('brands.test.map_rid')::uuid,current_setting('brands.test.payment_id')::uuid,1,'disputed','Fixture adverse evidence','Rollback adverse review test');
  select brands_private.order_financial_summary(o.id,o.client_id,o.tenant_id,false) into d from public.orders o where o.id=oid;
  if d->>'financial_state'='manual_evidence_reviewed' or d->>'financial_state' is null or d->>'order_checkout_allowed' is distinct from 'false' then raise exception 'Adverse evidence not reflected %',d;end if;
  raise exception using errcode='P0002',message='Adverse review verified';
 exception when no_data_found then if sqlerrm<>'Adverse review verified' then raise;end if;end;
end $spec_final$;


do $projection_final$
declare o public.orders; d jsonb; legacy public.orders; ledger jsonb; mirror_status text; x text; rev integer; assessment text;
begin
 select * into o from public.orders where id=current_setting('brands.test.created_order')::uuid;
 select status into mirror_status from public.xlab_orders where opps_order_id=o.id::text;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=o.source_invoice_id;
 d:=brands_private.order_financial_summary(o.id,o.client_id,o.tenant_id,true);
 if d->>'presentation_status' is distinct from 'delivered' or d->>'operational_status' is distinct from 'delivered' or d->>'payment_authority' is distinct from 'invoice_ledger' or d->>'order_checkout_allowed' is distinct from 'false' or d->>'provider_live_verified' is distinct from 'false' or d->>'release_enabled' is distinct from 'false' or not(d ? 'recorded_balance') or mirror_status is distinct from 'pending_payment' or o.payment_status is distinct from 'reconciliation_required' then raise exception 'Delivered projection mismatch %',d;end if;
 -- Validate adverse evidence via the real review RPC, each inside a savepoint.
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
 foreach assessment in array array['sandbox','disputed','refunded','unverified'] loop
  begin
   select max(revision) into rev from brands_private.invoice_payment_evidence_reviews where payment_id=current_setting('brands.test.payment_id')::uuid;
   perform public.admin_review_brands_payment_evidence(current_setting('brands.test.map_rid')::uuid,current_setting('brands.test.payment_id')::uuid,rev,assessment,'Fixture adverse evidence','Rollback adverse projection check');
   d:=brands_private.order_financial_summary(o.id,o.client_id,o.tenant_id,false);
   if d->>'presentation_status' is distinct from 'payment_review' or d->>'operational_status' is distinct from 'delivered' or d->>'order_checkout_allowed' is distinct from 'false' or d->>'payment_review_required' is distinct from 'true' then raise exception 'Adverse projection mismatch % %',assessment,d;end if;
   raise exception using errcode='P0002',message='Projection negative branch verified';
  exception when no_data_found then if sqlerrm<>'Projection negative branch verified' then raise;end if;end;
 end loop;
 select z.* into legacy from public.orders z where z.client_id is not null and z.id<>o.id and not exists(select 1 from brands_private.manufacturing_quote_links l where l.quote_id=z.source_quote_id) and not exists(select 1 from public.opps_invoices i join brands_private.manufacturing_quote_links l on l.quote_id=i.source_quote_id where i.source_order_id=z.id or i.id=z.source_invoice_id) limit 1;
 if legacy.id is not null and brands_private.order_financial_summary(legacy.id,legacy.client_id,legacy.tenant_id,true) is not null then raise exception 'Legacy projection changed';end if;
 if ledger is distinct from (select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') from public.invoice_payments p where p.invoice_id=o.source_invoice_id) or not exists(select 1 from public.orders where id=o.id and payment_status='reconciliation_required' and status='delivered') then raise exception 'Projection mutated financial authority';end if;
end $projection_final$;
set local role authenticated;
do $projection_authority$
declare d jsonb; oid uuid:=current_setting('brands.test.created_order')::uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_manufacturing_order_financial_status(oid);raise exception 'Customer accessed admin projection';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.releaser'),true);
 d:=public.admin_get_manufacturing_order_financial_status(oid);
 if d->>'presentation_status' is distinct from 'delivered' then raise exception 'Staff projection mismatch %',d;end if;
end $projection_authority$;
reset role;

-- Check actual end-to-end protection with the emergency freeze enabled after fulfilment.
do $integrated_final$
declare o public.orders;t uuid;d jsonb;rid uuid:=current_setting('brands.test.map_rid')::uuid; oid uuid:=current_setting('brands.test.created_order')::uuid;rr uuid:=current_setting('brands.test.pick_rr')::uuid;
begin
 select * into strict o from public.orders where id=oid;t:=o.tenant_id;
 if (select count(*) from brands_private.rehearsal_stock_counts where phase='frozen')<>1 or (select count(*) from public.inventory_movements where reason like 'Brands count %')<>1 then raise exception 'Count audit duplicate';end if;
 if has_table_privilege('anon','public.inventory_variant_availability_v','SELECT') or has_function_privilege('anon','public.inventory_reserve_variant(uuid,uuid,text,uuid,uuid,numeric,text)','EXECUTE') then raise exception 'Anonymous grant not restricted';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.receiver'),true);
 update brands_private.rehearsal_pilot_switch set enabled=false where tenant_id=t;
 begin perform public.rehearse_brands_pick_stock(rid,oid,rr,'PICK-001',1,'Fixture physical pick');raise exception 'Disabled switch allowed pick';exception when insufficient_privilege then if sqlerrm<>'Explicit manufacturing action authority required' then raise;end if;end;
 d:=brands_private.order_financial_summary(o.id,o.client_id,o.tenant_id,false);
 if d->>'presentation_status' is distinct from 'delivered' or not exists(select 1 from brands_private.rehearsal_fulfilment_events where order_id=o.id and kind='delivery' and phase='frozen') then raise exception 'Emergency switch erased history';end if;
end $integrated_final$;
select 'PASS: integrated lifecycle, explicit permissions, commercial locks, inventory visibility, reserve hardening, protected counts, financial projection and disabled-by-default pilot switch' as result;
rollback;
