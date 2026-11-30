begin;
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

update public.inventory_variants set on_hand_qty=4,balance_verified_at=now() where id=current_setting('brands.test.iv')::uuid;
update public.inventory_variants set on_hand_qty=6,balance_verified_at=now() where id=current_setting('brands.test.iv2')::uuid;
do $competitor$
declare o public.orders; oid uuid:=gen_random_uuid(); sid uuid; v public.inventory_variants; lid text:=gen_random_uuid()::text;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 select * into o from public.orders where id=current_setting('brands.test.created_order')::uuid;
 select * into v from public.inventory_variants where id=current_setting('brands.test.iv')::uuid;
 insert into public.orders(id,client_name,client_email,client_id,tenant_id,order_number,status,pipeline_stage,priority,source,products,total_amount,deposit_paid,payment_status,is_test,excluded_from_reports)
 values(oid,o.client_name,o.client_email,o.client_id,o.tenant_id,'RES-TEST-'||substr(oid::text,1,8),'confirmed','received','normal','opps',jsonb_build_array(jsonb_build_object('line_id',lid,'line_role','product','name','Competing rollback garment','quantity',1,'price',120)),120,0,'reconciliation_required',true,true);
 insert into public.order_line_component_snapshots(tenant_id,order_id,line_id,component_type,label,quantity_per_unit,inventory_product_id,resolved_inventory_variant_id,artwork_revision_ids,created_by,breakdown_role)
 values(o.tenant_id,oid,lid,'blank_garment',v.internal_sku,1,v.inventory_product_id,v.id,'{}'::uuid[],auth.uid(),'base') returning id into sid;
 perform set_config('brands.test.competing_order',oid::text,true);perform set_config('brands.test.competing_snapshot',sid::text,true);perform set_config('brands.test.competing_line',lid,true);perform set_config('brands.test.reserve_tenant',o.tenant_id::text,true);
end $competitor$;
set local role authenticated;
do $reserve$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;t uuid:=current_setting('brands.test.reserve_tenant')::uuid;comp uuid:=current_setting('brands.test.competing_order')::uuid;s uuid:=current_setting('brands.test.competing_snapshot')::uuid;l text:=current_setting('brands.test.competing_line');v uuid:=current_setting('brands.test.iv')::uuid; d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.inventory_reserve_variant(t,comp,l,s,v,1,'brands-competing-fixture');
 perform set_config('brands.test.competing_reservation',d->'reservation'->>'id',true);
 begin perform public.rehearse_brands_reserve_blank_stock(rid,o);raise exception 'Shortage reserved';exception when check_violation then if sqlerrm<>'STOCK_REVIEW_REQUIRED' then raise;end if;end;
 if exists(select 1 from public.inventory_variant_reservations where order_id=o) then raise exception 'Partial reservation';end if;
end $reserve$;
reset role;
update public.inventory_variant_reservations set status='released',released_reason='Rollback competing fixture' where id=current_setting('brands.test.competing_reservation')::uuid;
set local role authenticated;
do $success$
declare rid uuid:=current_setting('brands.test.map_rid')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;t uuid:=current_setting('brands.test.reserve_tenant')::uuid;comp uuid:=current_setting('brands.test.competing_order')::uuid;s uuid:=current_setting('brands.test.competing_snapshot')::uuid;l text:=current_setting('brands.test.competing_line');v uuid:=current_setting('brands.test.iv')::uuid;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.rehearse_brands_reserve_blank_stock(rid,o);
 if d->>'created_count' is distinct from '2' or d->>'all_reserved' is distinct from 'true' or d->>'release_enabled' is distinct from 'false' then raise exception 'Reserve %',d;end if;
 d:=public.rehearse_brands_reserve_blank_stock(rid,o);
 if d->>'created_count' is distinct from '0' then raise exception 'Replay duplicate';end if;
 begin perform public.inventory_reserve_variant(t,comp,l,s,v,1,'brands-competing-after');raise exception 'Overallocated';exception when check_violation then if sqlerrm<>'RESERVATION_CAPACITY_EXCEEDED' then raise;end if;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.rehearse_brands_reserve_blank_stock(rid,o);raise exception 'Customer reserve';exception when insufficient_privilege then null;end;
end $success$;
reset role;
do $assert_reserve$
declare o uuid:=current_setting('brands.test.created_order')::uuid;
begin
 if (select count(*) from public.inventory_variant_reservations where order_id=o and status='active')<>2 or (select sum(quantity) from public.inventory_variant_reservations where order_id=o and status='active')<>10 or (select sum(on_hand_qty) from public.inventory_variants where id in (current_setting('brands.test.iv')::uuid,current_setting('brands.test.iv2')::uuid))<>10 or exists(select 1 from public.inventory_movements where related_order_id=o) or exists(select 1 from public.purchase_orders where linked_order_id=o) then raise exception 'Stock invariant';end if;
 begin update public.inventory_variant_reservations set quantity=quantity+1 where order_id=o and inventory_variant_id=current_setting('brands.test.iv')::uuid;raise exception 'Direct increase';exception when check_violation then null;end;
end $assert_reserve$;
set local role anon;
do $anonreserve$ begin begin perform public.rehearse_brands_reserve_blank_stock(null,null);raise exception 'Anon reserve';exception when insufficient_privilege then null;end;end $anonreserve$;
reset role;


do $baseline_gap$
declare t uuid:=current_setting('brands.test.reserve_tenant')::uuid;comp uuid:=current_setting('brands.test.competing_order')::uuid;s uuid:=current_setting('brands.test.competing_snapshot')::uuid;l text:=current_setting('brands.test.competing_line');v uuid:=current_setting('brands.test.iv')::uuid;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 -- Disable only the temporary capacity trigger inside a rolled-back subtransaction.
 begin
  alter table public.inventory_variant_reservations disable trigger brands_rehearsal_reservation_capacity;
  d:=public.inventory_reserve_variant(t,comp,l,s,v,1,'brands-baseline-overbook');
  if (d->>'available_qty')::numeric<>-1 then raise exception 'Baseline overbooking not reproduced %',d;end if;
  raise exception using errcode='P0002',message='Baseline overbook reproduced';
 exception when no_data_found then if sqlerrm<>'Baseline overbook reproduced' then raise;end if;end;
 d:=public.inventory_reserve_variant(t,comp,l,s,v,2,'brands-competing-fixture');
 if d->'reservation'->>'id' is distinct from current_setting('brands.test.competing_reservation') then raise exception 'Baseline changed replay not reproduced';end if;
end $baseline_gap$;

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


set local role authenticated;
do $hardened$
declare t uuid:=current_setting('brands.test.reserve_tenant')::uuid;comp uuid:=current_setting('brands.test.competing_order')::uuid;s uuid:=current_setting('brands.test.competing_snapshot')::uuid;l text:=current_setting('brands.test.competing_line');v uuid:=current_setting('brands.test.iv')::uuid;o uuid:=current_setting('brands.test.created_order')::uuid;rr public.inventory_variant_reservations;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 select * into rr from public.inventory_variant_reservations where order_id=o and inventory_variant_id=v and status='active';
 d:=public.inventory_reserve_variant(t,o,rr.line_id,rr.order_line_component_snapshot_id,v,rr.quantity,rr.idempotency_key);
 if d->'reservation'->>'id' is distinct from rr.id::text then raise exception 'Exact replay failed';end if;
 begin perform public.inventory_reserve_variant(t,o,rr.line_id,rr.order_line_component_snapshot_id,v,rr.quantity+1,rr.idempotency_key);raise exception 'Changed quantity replay accepted';exception when serialization_failure then if sqlerrm<>'RESERVATION_REPLAY_REVIEW' then raise;end if;end;
 begin perform public.inventory_reserve_variant(t,comp,l,s,v,1,rr.idempotency_key);raise exception 'Wrong order replay accepted';exception when serialization_failure then if sqlerrm<>'RESERVATION_REPLAY_REVIEW' then raise;end if;end;
 begin perform public.inventory_reserve_variant(t,comp,l,s,v,1,'brands-competing-fixture');raise exception 'Released replay accepted';exception when serialization_failure then if sqlerrm<>'RESERVATION_REPLAY_REVIEW' then raise;end if;end;
 begin perform public.inventory_reserve_variant(t,comp,l,s,v,1,'brands-hardened-overbook');raise exception 'Overbook accepted';exception when check_violation then if sqlerrm<>'RESERVATION_CAPACITY_EXCEEDED' then raise;end if;end;
end $hardened$;
reset role;
do $direct_and_shortfall$
declare t uuid:=current_setting('brands.test.reserve_tenant')::uuid;comp uuid:=current_setting('brands.test.competing_order')::uuid;s uuid:=current_setting('brands.test.competing_snapshot')::uuid;l text:=current_setting('brands.test.competing_line');v uuid:=current_setting('brands.test.iv')::uuid;d jsonb;
begin
 begin insert into public.inventory_variant_reservations(tenant_id,order_id,line_id,order_line_component_snapshot_id,inventory_variant_id,quantity,status,idempotency_key,created_by) values(t,comp,l,s,v,1,'active','brands-direct-overbook',auth.uid());raise exception 'Direct overbook accepted';exception when check_violation then if sqlerrm<>'RESERVATION_CAPACITY_EXCEEDED' then raise;end if;end;
 begin
  update public.inventory_variants set on_hand_qty=3 where id=v;
  d:=brands_private.rehearsal_variant_capacity_report(v);
  if d->>'requires_review' is distinct from 'true' or (d->>'shortfall')::numeric<>1 then raise exception 'Shortfall not detected %',d;end if;
  raise exception using errcode='P0002',message='Shortfall diagnostic verified';
 exception when no_data_found then if sqlerrm<>'Shortfall diagnostic verified' then raise;end if;end;
 d:=brands_private.rehearsal_variant_capacity_report(v);
 if d->>'requires_review' is distinct from 'false' or (d->>'available_qty')::numeric<>0 then raise exception 'Shortfall rollback failed %',d;end if;
 if has_function_privilege('anon','public.inventory_reserve_variant(uuid,uuid,text,uuid,uuid,numeric,text)','EXECUTE') or has_function_privilege('anon','public.inventory_release_reservation(uuid,uuid,text)','EXECUTE') or has_function_privilege('anon','public.inventory_consume_reservation(uuid,uuid,numeric,text,text)','EXECUTE') or has_function_privilege('anon','public.inventory_recalculate_line_reservations(uuid,uuid,text)','EXECUTE') then raise exception 'Anonymous execute remains';end if;
end $direct_and_shortfall$;
select 'PASS: baseline overbook and changed replay reproduced; hardened capacity, exact replay, direct insert denial, shortfall diagnostic, anonymous grant removal' as result;
rollback;
