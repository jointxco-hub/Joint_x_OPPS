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
