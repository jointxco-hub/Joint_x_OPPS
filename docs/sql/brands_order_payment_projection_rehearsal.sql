begin;
-- BRANDS-22D3D4D1: invoice-owned payment routing. No ledger or order mutations.
-- Service-role-only guard for both retail payment initiation and ITN ingress.
create function public.brands_order_checkout_guard(p_xlab_order_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare x public.xlab_orders; n integer; oid uuid; brands boolean;
begin
 select * into x from public.xlab_orders where id=p_xlab_order_id;
 if not found then return jsonb_build_object('allowed',false,'reason','ORDER_UNAVAILABLE');end if;
 -- Both reference directions are checked. Inconsistent or missing mirrors fail closed.
 select count(*), (array_agg(o.id))[1],coalesce(bool_or(exists(
 select 1 from brands_private.manufacturing_quote_links l
 join public.opps_quotes q on q.id=l.quote_id
 where l.quote_id=o.source_quote_id or q.converted_order_id=o.id
 or exists(select 1 from public.opps_invoices i where i.source_quote_id=l.quote_id and (i.id=o.source_invoice_id or i.source_order_id=o.id or i.id=q.converted_invoice_id and i.id=o.source_invoice_id))
 )),false)
 into n,oid,brands from public.orders o
 where o.id::text=nullif(x.opps_order_id,'') or o.order_number=nullif(x.opps_order_number,'');
 if brands then return jsonb_build_object('allowed',false,'reason','INVOICE_OWNED_PAYMENT');end if;
 if n>1 or (n=0 and (nullif(x.opps_order_id,'') is not null or nullif(x.opps_order_number,'') is not null)) or (n=1 and not exists(select 1 from public.orders o where o.id=oid and o.tenant_id=x.tenant_id and (nullif(x.opps_order_id,'') is null or o.id::text=x.opps_order_id) and (nullif(x.opps_order_number,'') is null or o.order_number=x.opps_order_number))) then return jsonb_build_object('allowed',false,'reason','ORDER_LINK_REVIEW');end if;
 return jsonb_build_object('allowed',true,'reason','LEGACY_ORDER_PATH');
end $$;
revoke all on function public.brands_order_checkout_guard(uuid) from public,anon,authenticated,service_role;
grant execute on function public.brands_order_checkout_guard(uuid) to service_role;
create function public.admin_get_brands_order_payment_projection(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; q public.opps_quotes; i public.opps_invoices; o public.orders; t uuid; paid numeric; cnt int; bad int; retail_count int:=0; transaction_count int:=0; ledger_state text:='unavailable'; relation_state text:='unlinked'; mirror_count int:=0;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance access required' using errcode='42501';end if;
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients c on c.id=mr.client_id join public.tenants jt on jt.id=c.tenant_id and jt.slug='joint-x' and jt.status='active' where mr.id=p_request_id and public.can_access_tenant(jt.id);
 if not found then raise exception 'Enquiry unavailable' using errcode='42501';end if;
 select tenant_id into t from public.clients where id=r.client_id;
 select oq.* into q from brands_private.manufacturing_quote_links l join public.opps_quotes oq on oq.id=l.quote_id and oq.tenant_id=t and oq.customer_id=r.client_id where l.request_id=r.id;
 select * into i from public.opps_invoices where id=q.converted_invoice_id and source_quote_id=q.id and tenant_id=t and customer_id=r.client_id;
 if i.id is not null then
 select coalesce(sum(p.amount),0),count(*),count(*) filter(where p.tenant_id is distinct from t or p.amount<=0 or (p.order_id is not null and p.order_id is distinct from i.source_order_id)) into paid,cnt,bad from public.invoice_payments p where p.invoice_id=i.id;
 ledger_state:=case when i.status in ('draft','void') or i.total<=0 or i.currency_code<>'ZAR' or bad>0 or paid>i.total then 'review' when paid=i.total then 'settled_recorded' when paid>0 then 'partial_recorded' else 'unpaid' end;
 end if;
 if q.converted_order_id is not null or i.source_order_id is not null then
 select * into o from public.orders where id=q.converted_order_id and id=i.source_order_id and source_quote_id=q.id and source_invoice_id=i.id and tenant_id=t and client_id=r.client_id and total_amount=i.total;
 relation_state:=case when o.id is null then 'review' else 'linked' end;
 end if;
 if o.id is not null then
 select count(*) into mirror_count from public.xlab_orders x where x.opps_order_id=o.id::text or x.opps_order_number=o.order_number;
 select count(*) into retail_count from public.xlab_payments p join public.xlab_orders x on x.id=p.order_id where x.opps_order_id=o.id::text or x.opps_order_number=o.order_number;
 select count(*) into transaction_count from public.transactions where order_id=o.id and type='income' and payment_status='completed';
 if mirror_count<>1 or retail_count>0 or transaction_count>0 then relation_state:='review';end if;
 end if;
 -- Invoice rows currently do not contain trusted provider environment evidence.
 -- Do NOT label the order paid or infer live provenance from its default environment.
 return jsonb_build_object('request_id',r.id,'invoice_id',i.id,'order_id',o.id,'invoice_total',i.total,'recorded_amount',paid,'recorded_balance',case when i.id is not null then i.total-paid end,'ledger_state',ledger_state,'ledger_entry_count',coalesce(cnt,0),'relation_state',relation_state,'retail_payment_count',retail_count,'completed_transaction_count',transaction_count,'mirror_count',mirror_count,'payment_provenance','unverified','order_payment_environment',o.payment_environment,'payment_route','invoice_only','order_checkout_allowed',false,'release_enabled',false);
end $$;
revoke all on function public.admin_get_brands_order_payment_projection(uuid) from public,anon,authenticated,service_role;
grant execute on function public.admin_get_brands_order_payment_projection(uuid) to authenticated;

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
select 'PASS: invoice ledger projection, no paid authority without provenance, service-only retail checkout guard, customer isolation, unknown order denied' result;
rollback;