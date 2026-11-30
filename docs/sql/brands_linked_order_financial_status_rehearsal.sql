begin;
-- BRANDS-22D3D4F2: read-only linked manufacturing order projection.
do $$ begin
 if (select md5(prosrc) from pg_proc where oid='brands_private.manufacturing_financial_status(uuid,uuid,uuid)'::regprocedure) is distinct from '4ae3a0791461706c4657a23d92ab20ae' then raise exception 'Financial contract changed; review';end if;
end $$;
CREATE OR REPLACE FUNCTION brands_private.manufacturing_financial_status(p_invoice_id uuid, p_client_id uuid, p_tenant_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
declare i public.opps_invoices;q public.opps_quotes;v public.opps_quote_revisions;a brands_private.invoice_payment_intents;paid numeric;cnt integer;bad boolean;reviewed boolean;adverse boolean;stale boolean;obs boolean;conflict boolean;ledger jsonb;snap jsonb;state text;test_state text:='none';commercial_ok boolean:=false;linked boolean; ord public.orders; mirror public.xlab_orders; relation_state text:='unlinked';
begin
 select inv.* into i from public.opps_invoices inv join public.opps_quotes oq on oq.id=inv.source_quote_id and oq.converted_invoice_id=inv.id and oq.customer_id=p_client_id and oq.tenant_id=p_tenant_id join brands_private.manufacturing_quote_links l on l.quote_id=oq.id join brands_private.manufacturing_requests r on r.id=l.request_id and r.client_id=p_client_id join public.clients c on c.id=r.client_id and c.tenant_id=p_tenant_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' where inv.id=p_invoice_id and inv.customer_id=p_client_id and inv.tenant_id=p_tenant_id and inv.status not in ('draft','void');
 if not found then return jsonb_build_object('financial_state','unavailable','release_enabled',false);end if;
 select * into q from public.opps_quotes where id=i.source_quote_id;
 select rv.* into v from public.opps_quote_revisions rv join public.clients c on c.id=p_client_id and c.tenant_id=p_tenant_id where rv.id=q.accepted_revision_id and rv.quote_id=q.id and rv.tenant_id=p_tenant_id and q.status in ('accepted','converted') and q.accepted_actor_kind='customer' and q.accepted_actor_user_id=c.xlab_auth_user_id and q.accepted_revision_id=q.current_revision_id and q.accepted_revision_id=q.published_revision_id;
 linked:=i.source_order_id is not null or q.converted_order_id is not null or exists(select 1 from public.orders o where o.source_invoice_id=i.id or o.source_quote_id=q.id);
 if linked then
 select * into ord from public.orders where id=i.source_order_id and id=q.converted_order_id and tenant_id=p_tenant_id and client_id=p_client_id and source_invoice_id=i.id and source_quote_id=q.id and total_amount=i.total;
 relation_state:='review';
 if ord.id is not null and q.status='converted' and (select count(*) from public.orders z where z.source_invoice_id=i.id or z.source_quote_id=q.id)=1
 and (select count(*) from public.opps_invoices z where z.source_order_id=ord.id or z.source_quote_id=q.id)=1
 and (select count(*) from public.xlab_orders z where z.opps_order_id=ord.id::text or z.opps_order_number=ord.order_number)=1 then
 select * into mirror from public.xlab_orders where opps_order_id=ord.id::text and opps_order_number=ord.order_number and tenant_id=p_tenant_id and total_amount=i.total;
 if mirror.id is not null and not exists(select 1 from public.xlab_payments where order_id=mirror.id)
 and not exists(select 1 from public.transactions where order_id=ord.id and type='income' and payment_status='completed')
 and not exists(select 1 from brands_private.invoice_owned_retail_itn_conflicts where xlab_order_id=mirror.id) then relation_state:='linked';end if;
 end if;
 elsif q.status is distinct from 'accepted' then relation_state:='review';end if;
 if v.id is not null and i.status in ('approved','partially_paid','paid','overdue','exported','imported_to_zoho') and i.currency_code='ZAR' and v.snapshot->>'currency_code'='ZAR' and i.total>0 and i.total=(v.snapshot->>'total')::numeric and jsonb_typeof(v.snapshot->'items')='array' then
 commercial_ok:=jsonb_array_length(v.snapshot->'items')>0 and not exists(select 1 from public.opps_invoice_items where invoice_id=i.id and tenant_id is distinct from p_tenant_id) and not exists(
 (select ii.line_number,ii.item_name,ii.quantity,ii.rate,ii.discount,ii.tax_percentage,ii.item_total from public.opps_invoice_items ii where ii.invoice_id=i.id except all select (x->>'line_number')::integer,x->>'item_name',(x->>'quantity')::numeric,(x->>'rate')::numeric,(x->>'discount')::numeric,(x->>'tax_percentage')::numeric,(x->>'item_total')::numeric from jsonb_array_elements(v.snapshot->'items') x)
 union all
 (select (x->>'line_number')::integer,x->>'item_name',(x->>'quantity')::numeric,(x->>'rate')::numeric,(x->>'discount')::numeric,(x->>'tax_percentage')::numeric,(x->>'item_total')::numeric from jsonb_array_elements(v.snapshot->'items') x except all select ii.line_number,ii.item_name,ii.quantity,ii.rate,ii.discount,ii.tax_percentage,ii.item_total from public.opps_invoice_items ii where ii.invoice_id=i.id));
 end if;
 select coalesce(sum(p.amount) filter(where p.tenant_id=p_tenant_id),0),count(*),coalesce(bool_or(p.tenant_id is distinct from p_tenant_id or p.amount<=0 or p.order_id is not null),false),coalesce(bool_and(coalesce(e.assessment='manual_evidence_reviewed' and e.ledger_snapshot=to_jsonb(p) and p.source='manual' and p.method in ('eft','cash') and e.reviewed_by<>p.created_by and p.xlab_payment_id is null and p.qs_payment_id is null,false)),false),coalesce(bool_or(e.assessment in ('sandbox','disputed','refunded')),false),coalesce(bool_or(e.revision is not null and e.ledger_snapshot is distinct from to_jsonb(p)),false),coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]')
 into paid,cnt,bad,reviewed,adverse,stale,ledger from public.invoice_payments p left join lateral(select * from brands_private.invoice_payment_evidence_reviews z where z.payment_id=p.id and z.invoice_id=i.id and z.tenant_id=p_tenant_id order by revision desc limit 1) e on true where p.invoice_id=i.id;
 select * into a from brands_private.invoice_payment_intents where invoice_id=i.id and tenant_id=p_tenant_id and client_id=p_client_id;
 obs:=exists(select 1 from brands_private.invoice_provider_observations o where o.invoice_id=i.id);
 snap:=jsonb_build_object('invoice_id',i.id,'invoice_number',i.invoice_number,'total',i.total,'currency',i.currency_code,'customer_id',i.customer_id,'tenant_id',i.tenant_id,'quote_id',q.id,'accepted_revision_id',q.accepted_revision_id,'status',i.status);
 conflict:=false;
 if a.id is not null then
 if a.state='matched_sandbox' and a.environment='sandbox' and a.invoice_snapshot=snap and a.ledger_snapshot=ledger and a.matched_at is not null and exists(select 1 from brands_private.invoice_provider_observations o where o.invoice_id=i.id and o.tenant_id=p_tenant_id and o.provider_reference=a.matched_provider_reference and o.environment='sandbox' and o.invoice_reference=a.reference and o.amount=a.amount) and not exists(select 1 from brands_private.invoice_provider_observations o where (o.invoice_id=i.id or o.provider_reference=a.matched_provider_reference) and (o.invoice_id,o.provider_reference,o.environment,o.invoice_reference,o.amount) is distinct from (i.id,a.matched_provider_reference,a.environment,a.reference,a.amount)) then test_state:='matched_sandbox';
 elsif a.state='prepared' and a.expires_at>now() and a.invoice_snapshot=snap and a.ledger_snapshot=ledger and not obs then test_state:='awaiting_confirmation';
 else test_state:='review_required';conflict:=true;end if;
 elsif obs then conflict:=true;end if;
 state:=case when not commercial_ok or bad or adverse or stale or conflict or relation_state='review' or (linked and a.id is not null) or paid>i.total or paid<0 or public.invoice_balance_due(i.id) is distinct from greatest(i.total-paid,0) then 'review_required'
 when paid=0 then 'unpaid'
 when paid<i.total then 'partial_recorded'
 when reviewed and cnt>0 then 'manual_evidence_reviewed'
 else 'settled_recorded' end;
 return jsonb_build_object('contract_version',1,'invoice_id',i.id,'invoice_number',i.invoice_number,'quote_id',q.id,'currency','ZAR','invoice_total',i.total,'recorded_amount',case when bad then null else paid end,'recorded_balance',case when bad then null else i.total-paid end,'financial_state',state,'sandbox_state',test_state,'order_id',case when relation_state='linked' then ord.id end,'relation_state',relation_state,'payment_authority','invoice_ledger','order_checkout_allowed',false,'provider_live_verified',false,'release_enabled',false);
end $function$;
create function brands_private.order_financial_summary(p_order_id uuid,p_client_id uuid,p_tenant_id uuid,p_show_balance boolean)
returns jsonb language plpgsql stable set search_path=pg_catalog as $$
declare ord public.orders;i uuid;d jsonb;n integer;
begin
 select * into ord from public.orders where id=p_order_id and client_id=p_client_id and tenant_id=p_tenant_id;
 if not found then return null;end if;
 select count(*),(array_agg(inv.id))[1] into n,i from public.opps_invoices inv join public.opps_quotes q on q.id=inv.source_quote_id join brands_private.manufacturing_quote_links l on l.quote_id=q.id where inv.id=ord.source_invoice_id or inv.source_order_id=ord.id or q.id=ord.source_quote_id or q.converted_order_id=ord.id;
 if n=0 then
 if exists(select 1 from brands_private.manufacturing_quote_links l join public.opps_quotes q on q.id=l.quote_id where q.id=ord.source_quote_id or q.converted_order_id=ord.id) then return jsonb_build_object('financial_state','review_required','order_checkout_allowed',false,'release_enabled',false);end if;
 return null;
 end if;
 if n<>1 then return jsonb_build_object('financial_state','review_required','order_checkout_allowed',false,'release_enabled',false);end if;
 d:=brands_private.manufacturing_financial_status(i,p_client_id,p_tenant_id);
 if d->>'relation_state' is distinct from 'linked' or d->>'order_id' is distinct from ord.id::text then return jsonb_build_object('financial_state','review_required','order_checkout_allowed',false,'release_enabled',false);end if;
 if not coalesce(p_show_balance,false) then d:=d-'invoice_total'-'recorded_amount'-'recorded_balance';end if;
 return d;
end $$;
revoke all on function brands_private.order_financial_summary(uuid,uuid,uuid,boolean) from public,anon,authenticated,service_role;
create function public.admin_get_manufacturing_order_financial_status(p_order_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare ord public.orders;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance access required' using errcode='42501';end if;
 select z.* into ord from public.orders z join public.tenants t on t.id=z.tenant_id and t.slug='joint-x' and t.status='active' where z.id=p_order_id and public.can_access_tenant(t.id);
 if not found then raise exception 'Order unavailable' using errcode='42501';end if;
 return coalesce(brands_private.order_financial_summary(ord.id,ord.client_id,ord.tenant_id,true),jsonb_build_object('financial_state','not_applicable','release_enabled',false));
end $$;
revoke all on function public.admin_get_manufacturing_order_financial_status(uuid) from public,anon,authenticated,service_role;
grant execute on function public.admin_get_manufacturing_order_financial_status(uuid) to authenticated;
do $history$
declare d text;p text;
begin
 d:=pg_get_functiondef('public.get_my_xlab_order_history()'::regprocedure);
 p:=replace(d,' o.fulfillment_type',' o.fulfillment_type, brands_private.order_financial_summary(o.id,c,t,o.portal_show_balance) as financial_status');
 if p=d then raise exception 'History anchor missing';end if;execute p;
end $history$;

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

do $verify$
declare o uuid:=current_setting('brands.test.created_order')::uuid;i uuid:=current_setting('brands.test.order_invoice')::uuid;r uuid:=current_setting('brands.test.map_rid')::uuid;d jsonb;z jsonb;cl uuid;t uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_manufacturing_order_financial_status(o);
 if d->>'financial_state' is distinct from 'settled_recorded' or d->>'relation_state' is distinct from 'linked' or (d->>'recorded_amount')::numeric is distinct from 1200::numeric or d->>'release_enabled' is distinct from 'false' then raise exception 'order status %',d;end if;
 if public.admin_get_brands_financial_status(r) is distinct from d then raise exception 'staff order and invoice differ';end if;
 select client_id,tenant_id into cl,t from public.orders where id=o;
 z:=brands_private.order_financial_summary(o,cl,t,false);
 if z ? 'recorded_amount' or z ? 'recorded_balance' or z ? 'invoice_total' then raise exception 'hidden balance leaked';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 if public.get_my_brands_financial_status(i) is distinct from d then raise exception 'customer invoice differs';end if;
end $verify$;
set local role authenticated;
do $deny$ begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_manufacturing_order_financial_status(current_setting('brands.test.created_order')::uuid);raise exception 'customer staff read';exception when insufficient_privilege then null;end;
end $deny$;
reset role;
savepoint before_conflict;
update public.xlab_orders set total_amount=1201 where opps_order_id=current_setting('brands.test.created_order');
do $conflict$ begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 if public.admin_get_manufacturing_order_financial_status(current_setting('brands.test.created_order')::uuid)->>'financial_state' is distinct from 'review_required' then raise exception 'mirror mismatch ignored';end if;
end $conflict$;
rollback to savepoint before_conflict;
set local role anon;
do $anon$ begin begin perform public.admin_get_manufacturing_order_financial_status(null);raise exception 'anonymous access';exception when insufficient_privilege then null;end;end $anon$;
reset role;
select 'PASS: exact linked order invoice and customer status, balance privacy, mismatched mirror review, no release' result;
rollback;