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
