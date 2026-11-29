begin;
-- BRANDS-22D3D4D2: quarantine verified retail ITNs addressed to invoice-owned orders.
-- No financial posting, no paid transition. Six-argument legacy ingress has unknown environment.
create table brands_private.invoice_owned_retail_itn_conflicts(
 xlab_order_id uuid not null references public.xlab_orders(id) on delete restrict,
 payment_reference text not null check(char_length(payment_reference) between 1 and 200),
 observed_environment text not null check(observed_environment in ('unknown','live','sandbox')),
 amount numeric not null check(amount>0),
 first_seen_at timestamptz not null default now(),last_seen_at timestamptz not null default now(),
 occurrence_count bigint not null default 1,
 primary key(xlab_order_id,payment_reference,observed_environment,amount)
);
alter table brands_private.invoice_owned_retail_itn_conflicts enable row level security;
revoke all on brands_private.invoice_owned_retail_itn_conflicts from public,anon,authenticated,service_role;
create function brands_private.quarantine_invoice_owned_retail_itn(p_order_id uuid,p_order_number text,p_status text,p_reference text,p_amount numeric,p_environment text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare g jsonb; ref text:=nullif(btrim(p_reference),''); env text;
begin
 g:=public.brands_order_checkout_guard(p_order_id);
 if g->>'reason' is distinct from 'INVOICE_OWNED_PAYMENT' then return null;end if;
 if not exists(select 1 from public.xlab_orders where id=p_order_id and order_number=p_order_number) then return jsonb_build_object('outcome','order_identity_mismatch');end if;
 env:=case when p_environment in ('live','sandbox') then p_environment else 'unknown' end;
 if upper(coalesce(p_status,''))='COMPLETE' and ref is not null and char_length(ref)<=200 and p_amount is not null and p_amount>0 and p_amount<1000000000 then
 insert into brands_private.invoice_owned_retail_itn_conflicts(xlab_order_id,payment_reference,observed_environment,amount)
 values(p_order_id,ref,env,p_amount)
 on conflict(xlab_order_id,payment_reference,observed_environment,amount)
 do update set occurrence_count=brands_private.invoice_owned_retail_itn_conflicts.occurrence_count+1,last_seen_at=now();
 end if;
 return jsonb_build_object('outcome','invoice_owned_payment_review','should_sync',false);
end $$;
revoke all on function brands_private.quarantine_invoice_owned_retail_itn(uuid,text,text,text,numeric,text) from public,anon,authenticated,service_role;
do $patch$
declare d text;p text;old text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb)'::regprocedure) is distinct from '20311719221b3f6a3d44ce34acc5b9aa' or (select md5(prosrc) from pg_proc where oid='public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb,text)'::regprocedure) is distinct from '247f9f6f566178799b8038643935af99' then raise exception 'Payment ingress changed; review required';end if;
 d:=pg_get_functiondef('public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb)'::regprocedure);
 p:=replace(d,'  amount_matches := p_amount_gross', E'  declare v_brands_guard jsonb; begin\n    v_brands_guard:=brands_private.quarantine_invoice_owned_retail_itn(p_order_id,p_order_number,p_payment_status,p_pf_payment_id,p_amount_gross,\'unknown\');\n    if v_brands_guard is not null then return v_brands_guard;end if;\n  end;\n  amount_matches := p_amount_gross');
 if p=d then raise exception 'Legacy ingress anchor missing';end if;execute p;
 d:=pg_get_functiondef('public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb,text)'::regprocedure);
 p:=replace(d,'  select * into v_payment', E'  declare v_brands_guard jsonb; begin\n    v_brands_guard:=brands_private.quarantine_invoice_owned_retail_itn(p_order_id,p_order_number,p_payment_status,p_pf_payment_id,p_amount_gross,p_payment_environment);\n    if v_brands_guard is not null then return v_brands_guard;end if;\n  end;\n  select * into v_payment');
 if p=d then raise exception 'Environment ingress anchor missing';end if;execute p;
end $patch$;

-- REVIEW ONLY, NOT AN INSTALLABLE RELEASE. The existing manufacturing holds MUST remain active.
-- Rehearsal runs this private writer inside an isolated rollback transaction with the
-- two link holds temporarily suspended. No client role has execute access.
-- Deliberate pilot restriction: one untaxed, undiscounted catalogue blank product line,
-- no shipping or other fees. A later controlled path must verify payment provenance,
-- fulfilment, mirror behaviour and enforce a durable status hold before granting access.
create function brands_private.rehearse_blank_order_creation(p_request_id uuid,p_expected_revision uuid)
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
 if q.converted_order_id is not null then
 select * into o from public.orders where id=q.converted_order_id and tenant_id=q.tenant_id and client_id=q.customer_id and source_quote_id=q.id and source_invoice_id=inv.id;
 if not found or inv.source_order_id is distinct from o.id or o.source_metadata->>'brands_preparation_rehearsal' is distinct from 'true' then raise exception 'Existing order requires reconciliation' using errcode='40001';end if;
 return jsonb_build_object('order_id',o.id,'replayed',true);
 end if;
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
 -- Deliberately NOT paid: the existing invoice ledger remains authoritative.
 -- No new payment reference, no inventory_item_id (legacy stock movement path).
 insert into public.orders(id,client_name,client_email,client_phone,client_id,tenant_id,order_number,status,pipeline_stage,priority,source,products,total_amount,deposit_paid,payment_status,print_type,production_detail_stage,production_hold_reason,source_quote_id,source_invoice_id,source_metadata,is_test,excluded_from_reports)
 values(oid,q.customer_name,q.customer_email,q.customer_phone,q.customer_id,q.tenant_id,ono,'confirmed','received','normal','opps',products,total,0,'reconciliation_required','none','preflight','Rollback rehearsal: payment provenance, stock and release unresolved',q.id,inv.id,jsonb_build_object('brands_preparation_rehearsal',true,'accepted_revision_id',q.accepted_revision_id,'request_id',r.id),true,true);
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
 return jsonb_build_object('order_id',oid,'replayed',false);
end $$;
revoke all on function brands_private.rehearse_blank_order_creation(uuid,uuid) from public,anon,authenticated,service_role;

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
 insert into brands_private.manufacturing_requests(client_id,product_key,request_key,quantity,notes,snapshot,status,source_kind,source_ref) values(c,cat::text,gen_random_uuid(),10,'fixture',jsonb_build_object('product_name','Mapping rehearsal','manufacturing',jsonb_build_object('printIds','[]'::jsonb,'addonIds','[]'::jsonb),'request_selection',jsonb_build_object('source_updated_at',stamp)),'reviewing','catalogue',cat) returning id,updated_at into rid,stamp;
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
 perform public.record_manual_invoice_payment(inv,1200,'PREP-'||key,now(),'eft','Rollback only',key);
 d:=public.admin_get_brands_order_preparation(rid);
 if d->>'preparation_checks_pass'<>'true' or d->>'release_enabled'<>'false' or d->>'payment_provenance_verified'<>'false' or d->>'stock_reserved'<>'false' or d->>'order_created'<>'false' or d->'proposed_components'->0->>'inventory_variant_id'<>iv::text or d->'proposed_components'->0->>'component_type'<>'blank_garment' or (d->>'accepted_total')::numeric<>1200 or d->>'ledger_entry_count'<>'1' then raise exception 'paid manifest mismatch %',d;end if;
 begin perform public.convert_quote_to_order(q);raise exception 'order released';exception when insufficient_privilege then null;end;
 perform set_config('brands.test.order_quote',q::text,true);perform set_config('brands.test.order_invoice',inv::text,true);perform set_config('brands.test.order_revision',d->>'accepted_revision_id',true);
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_order_preparation(rid);raise exception 'merchant manifest';exception when insufficient_privilege then null;end;

end $test$;
reset role;

-- The previous authenticated test proves the original guard blocks conversion.
-- DDL locks both tables until rollback. No concurrent transaction can see the exception.
alter table public.orders disable trigger brands_manufacturing_order_hold;
alter table public.opps_invoices disable trigger brands_manufacturing_invoice_order_hold;
do $create$
declare d jsonb;o uuid;q uuid:=current_setting('brands.test.order_quote')::uuid;i uuid:=current_setting('brands.test.order_invoice')::uuid;rev uuid:=current_setting('brands.test.order_revision')::uuid;rid uuid:=current_setting('brands.test.map_rid')::uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=brands_private.rehearse_blank_order_creation(rid,rev);o:=(d->>'order_id')::uuid;
 if o is null or brands_private.rehearse_blank_order_creation(rid,rev)->>'order_id'<>o::text then raise exception 'order replay';end if;
 if not exists(select 1 from public.orders where id=o and source_quote_id=q and source_invoice_id=i and status='confirmed' and total_amount=1200 and payment_status='reconciliation_required') then raise exception 'order state';end if;
 if not exists(select 1 from public.opps_invoices where id=i and source_order_id=o) or not exists(select 1 from public.opps_quotes where id=q and converted_order_id=o) then raise exception 'reverse links';end if;
 if (select count(*) from public.order_line_component_snapshots where order_id=o and component_type='blank_garment' and resolved_inventory_variant_id in (current_setting('brands.test.iv')::uuid,current_setting('brands.test.iv2')::uuid) and cardinality(artwork_revision_ids)=0)<>2 then raise exception 'blank snapshots';end if;
 if (select jsonb_array_length(products) from public.orders where id=o)<>2 or (select sum((x->>'line_total')::numeric) from public.orders z cross join lateral jsonb_array_elements(z.products) x where z.id=o)<>1200 or (select sum((x->>'quantity')::numeric) from public.orders z cross join lateral jsonb_array_elements(z.products) x where z.id=o)<>10 then raise exception 'multi-variant line arithmetic';end if;
 if (select count(*) from public.invoice_payments where invoice_id=i)<>1 or exists(select 1 from public.inventory_variant_reservations where order_id=o) or exists(select 1 from public.inventory_movements where related_order_id=o) then raise exception 'side effects';end if;
 perform set_config('brands.test.created_order',o::text,true);
end $create$;
alter table public.orders enable trigger brands_manufacturing_order_hold;
alter table public.opps_invoices enable trigger brands_manufacturing_invoice_order_hold;

do $projection$
declare r uuid:=current_setting('brands.test.map_rid')::uuid; o uuid:=current_setting('brands.test.created_order')::uuid; x uuid; d jsonb; legacy uuid;
begin
 select id into x from public.xlab_orders where opps_order_id=o::text;
 if x is null then raise exception 'mirror missing';end if;
 perform set_config('brands.test.mirror',x::text,true);
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_brands_order_payment_projection(r);
 if d->>'ledger_state'<>'settled_recorded' or (d->>'recorded_amount')::numeric<>1200 or d->>'relation_state'<>'linked' or d->>'payment_provenance'<>'unverified' or d->>'order_checkout_allowed'<>'false' or d->>'release_enabled'<>'false' then raise exception 'projection %',d;end if;
 select id into legacy from public.xlab_orders where nullif(opps_order_id,'') is null and nullif(opps_order_number,'') is null limit 1;
 if legacy is not null then perform set_config('brands.test.legacy',legacy::text,true);end if;
end $projection$;
set local role service_role;
do $guard$
declare d jsonb;
begin
 d:=public.brands_order_checkout_guard(current_setting('brands.test.mirror')::uuid);
 if d->>'allowed'<>'false' or d->>'reason'<>'INVOICE_OWNED_PAYMENT' then raise exception 'checkout not blocked %',d;end if;
 if public.brands_order_checkout_guard(gen_random_uuid())->>'allowed'<>'false' then raise exception 'unknown order allowed';end if;
 if nullif(current_setting('brands.test.legacy',true),'') is not null and public.brands_order_checkout_guard(current_setting('brands.test.legacy')::uuid)->>'allowed'<>'true' then raise exception 'legacy changed';end if;
end $guard$;
reset role;
set local role authenticated;
do $access$
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_order_payment_projection(current_setting('brands.test.map_rid')::uuid);raise exception 'merchant projection';exception when insufficient_privilege then null;end;
 begin perform public.brands_order_checkout_guard(current_setting('brands.test.mirror')::uuid);raise exception 'customer service guard';exception when insufficient_privilege then null;end;
end $access$;
reset role;
set local role anon;
do $anon$ begin begin perform public.brands_order_checkout_guard(null);raise exception 'anon guard';exception when insufficient_privilege then null;end;end $anon$;
reset role;

do $capture$ begin
 perform set_config('brands.test.mirror_number',(select order_number from public.xlab_orders where id=current_setting('brands.test.mirror')::uuid),true);
 perform set_config('brands.test.test_ref',gen_random_uuid()::text,true);
end $capture$;
set local role service_role;
do $ingress$
declare x uuid:=current_setting('brands.test.mirror')::uuid;n text:=current_setting('brands.test.mirror_number');ref text:=current_setting('brands.test.test_ref');d jsonb;
begin
 d:=public.record_xlab_payfast_itn(x,n,'COMPLETE',ref,1200,'{}'::jsonb);
 if d->>'outcome'<>'invoice_owned_payment_review' then raise exception 'legacy ingress %',d;end if;
 perform public.record_xlab_payfast_itn(x,n,'COMPLETE',ref,1200,'{}'::jsonb);
 d:=public.record_xlab_payfast_itn(x,n,'COMPLETE',ref,1200,'{}'::jsonb,'sandbox');
 if d->>'outcome'<>'invoice_owned_payment_review' then raise exception 'sandbox ingress %',d;end if;
 d:=public.record_xlab_payfast_itn(x,n,'FAILED',ref,1200,'{}'::jsonb,'live');
 if d->>'outcome'<>'invoice_owned_payment_review' then raise exception 'failed event %',d;end if;
end $ingress$;
reset role;
do $assert$
declare x uuid:=current_setting('brands.test.mirror')::uuid;
begin
 if (select count(*) from brands_private.invoice_owned_retail_itn_conflicts where xlab_order_id=x)<>2 or (select occurrence_count from brands_private.invoice_owned_retail_itn_conflicts where xlab_order_id=x and observed_environment='unknown')<>2 then raise exception 'quarantine dedupe';end if;
 if exists(select 1 from public.xlab_payments where order_id=x) or (select count(*) from public.invoice_payments where invoice_id=current_setting('brands.test.order_invoice')::uuid)<>1 or (select payment_status from public.orders where id=current_setting('brands.test.created_order')::uuid)<>'reconciliation_required' then raise exception 'financial mutation';end if;
end $assert$;
select 'PASS: both retail ITN overloads quarantined, retries deduped, sandbox isolated, no new payment or status mutation' result;rollback;