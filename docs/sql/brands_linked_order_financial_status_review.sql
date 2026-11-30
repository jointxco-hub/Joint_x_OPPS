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
