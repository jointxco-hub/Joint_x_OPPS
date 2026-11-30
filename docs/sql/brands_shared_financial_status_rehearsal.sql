begin;
-- BRANDS-22D3D4F1: shared, read-only financial status contract.
-- Scope: manufacturing invoice before order conversion. No finance mutations,
-- no provider live settlement claim, no order authority, no new payment ledger.
create function brands_private.manufacturing_financial_status(p_invoice_id uuid,p_client_id uuid,p_tenant_id uuid)
returns jsonb language plpgsql stable set search_path=pg_catalog as $$
declare i public.opps_invoices;q public.opps_quotes;v public.opps_quote_revisions;a brands_private.invoice_payment_intents;paid numeric;cnt integer;bad boolean;reviewed boolean;adverse boolean;stale boolean;obs boolean;conflict boolean;ledger jsonb;snap jsonb;state text;test_state text:='none';commercial_ok boolean:=false;linked boolean;
begin
 select inv.* into i from public.opps_invoices inv join public.opps_quotes oq on oq.id=inv.source_quote_id and oq.converted_invoice_id=inv.id and oq.customer_id=p_client_id and oq.tenant_id=p_tenant_id join brands_private.manufacturing_quote_links l on l.quote_id=oq.id join brands_private.manufacturing_requests r on r.id=l.request_id and r.client_id=p_client_id join public.clients c on c.id=r.client_id and c.tenant_id=p_tenant_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' where inv.id=p_invoice_id and inv.customer_id=p_client_id and inv.tenant_id=p_tenant_id and inv.status not in ('draft','void');
 if not found then return jsonb_build_object('financial_state','unavailable','release_enabled',false);end if;
 select * into q from public.opps_quotes where id=i.source_quote_id;
 select rv.* into v from public.opps_quote_revisions rv join public.clients c on c.id=p_client_id and c.tenant_id=p_tenant_id where rv.id=q.accepted_revision_id and rv.quote_id=q.id and rv.tenant_id=p_tenant_id and q.status='accepted' and q.accepted_actor_kind='customer' and q.accepted_actor_user_id=c.xlab_auth_user_id and q.accepted_revision_id=q.current_revision_id and q.accepted_revision_id=q.published_revision_id;
 linked:=i.source_order_id is not null or q.converted_order_id is not null or exists(select 1 from public.orders o where o.source_invoice_id=i.id or o.source_quote_id=q.id);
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
 state:=case when not commercial_ok or bad or adverse or stale or conflict or linked or paid>i.total or paid<0 or public.invoice_balance_due(i.id) is distinct from greatest(i.total-paid,0) then 'review_required'
 when paid=0 then 'unpaid'
 when paid<i.total then 'partial_recorded'
 when reviewed and cnt>0 then 'manual_evidence_reviewed'
 else 'settled_recorded' end;
 return jsonb_build_object('contract_version',1,'invoice_id',i.id,'invoice_number',i.invoice_number,'quote_id',q.id,'currency','ZAR','invoice_total',i.total,'recorded_amount',case when bad then null else paid end,'recorded_balance',case when bad then null else i.total-paid end,'financial_state',state,'sandbox_state',test_state,'payment_authority','invoice_ledger','order_checkout_allowed',false,'provider_live_verified',false,'release_enabled',false);
end $$;
revoke all on function brands_private.manufacturing_financial_status(uuid,uuid,uuid) from public,anon,authenticated,service_role;
create function public.get_my_brands_financial_status(p_invoice_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare c uuid;t uuid;
begin
 c:=brands_private.verified_workspace_client();
 select tenant_id into t from public.clients where id=c and xlab_auth_user_id=auth.uid() and portal_enabled;
 if t is null then return jsonb_build_object('financial_state','unavailable','release_enabled',false);end if;
 return brands_private.manufacturing_financial_status(p_invoice_id,c,t);
end $$;
create function public.admin_get_brands_financial_status(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare b jsonb;c uuid;t uuid;
begin
 b:=public.admin_get_brands_order_payment_projection(p_request_id);
 select r.client_id,cl.tenant_id into c,t from brands_private.manufacturing_requests r join public.clients cl on cl.id=r.client_id where r.id=p_request_id;
 return brands_private.manufacturing_financial_status((b->>'invoice_id')::uuid,c,t);
end $$;
revoke all on function public.get_my_brands_financial_status(uuid),public.admin_get_brands_financial_status(uuid) from public,anon,authenticated,service_role;
grant execute on function public.get_my_brands_financial_status(uuid),public.admin_get_brands_financial_status(uuid) to authenticated;

do $fixture$
declare u uuid; c uuid; t uuid; staff uuid; rid uuid; stamp timestamptz;
begin
 select cl.xlab_auth_user_id,cl.id,cl.tenant_id into u,c,t from public.clients cl join public.tenants jt on jt.id=cl.tenant_id and jt.slug='joint-x' join auth.users a on a.id=cl.xlab_auth_user_id where cl.portal_enabled and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and not exists(select 1 from public.users x where x.auth_user_id=a.id and x.is_active is true) limit 1;
 select a.id into staff from auth.users a join public.users x on x.auth_user_id=a.id and x.is_active and x.role in ('admin','manager','finance_admin','finance') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) limit 1;
 if u is null or staff is null then raise exception 'fixtures unavailable';end if;
 insert into brands_private.manufacturing_requests(client_id,product_key,request_key,quantity,notes,snapshot,status,source_kind) values(c,'custom',gen_random_uuid(),10,'fixture',jsonb_build_object('product_name','Quote rehearsal','source_kind','custom'),'reviewing','custom') returning id,updated_at into rid,stamp;
 perform set_config('brands.test.customer',u::text,true);perform set_config('brands.test.rid',rid::text,true);perform set_config('brands.test.stamp',stamp::text,true);perform set_config('brands.test.staff',staff::text,true);perform set_config('request.jwt.claim.sub',u::text,true);
end $fixture$;



do $second$
declare staff uuid;t uuid;
begin
 select c.tenant_id into t from public.clients c join brands_private.manufacturing_requests r on r.client_id=c.id where r.id=current_setting('brands.test.rid')::uuid;
 select a.id into staff from auth.users a join public.users u on u.auth_user_id=a.id and u.is_active and u.role in ('admin','manager','finance_admin','finance') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and a.id<>current_setting('brands.test.staff')::uuid limit 1;
 if staff is null then raise exception 'Second reviewer unavailable';end if;
 perform set_config('brands.test.second',staff::text,true);
end $second$;
set local role authenticated;
do $test$
declare rid uuid:=current_setting('brands.test.rid')::uuid; stamp timestamptz:=current_setting('brands.test.stamp')::timestamptz; q uuid; i uuid; rev uuid; d jsonb; a uuid; b uuid; k text:=gen_random_uuid()::text;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_create_brands_manufacturing_quote(rid,stamp,12000,0,0,0,0,current_date+14,'Fixture');q:=(d->>'quote_id')::uuid;
 d:=public.mark_quote_sent(q);rev:=(d->>'published_revision_id')::uuid;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 perform public.respond_my_brands_manufacturing_quote(q,1,'accept','Fixture','');
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_create_brands_manufacturing_invoice(rid,rev);i:=(d->>'invoice_id')::uuid;
 perform public.issue_invoice(i,now()+interval '14 days');
 if public.admin_get_brands_financial_status(rid)->>'financial_state' is distinct from 'unpaid' then raise exception 'unpaid';end if;
 d:=public.record_manual_invoice_payment(i,500,'FIXTURE-EFT-'||k,now(),'eft','Rollback only',k);a:=(d->>'payment_id')::uuid;
 if public.admin_get_brands_financial_status(rid)->>'financial_state' is distinct from 'partial_recorded' then raise exception 'partial';end if;
 d:=public.record_manual_invoice_payment(i,700,'FIXTURE-CASH-'||k,now(),'cash','Rollback only',k||'-b');b:=(d->>'payment_id')::uuid;
 if public.admin_get_brands_financial_status(rid)->>'financial_state' is distinct from 'settled_recorded' then raise exception 'settled';end if;
 begin perform public.admin_review_brands_payment_evidence(rid,a,0,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');raise exception 'self review accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_payment_evidence(rid);raise exception 'customer read';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 begin perform public.admin_review_brands_payment_evidence(rid,gen_random_uuid(),0,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');raise exception 'foreign id accepted';exception when insufficient_privilege then null;end;
 d:=public.admin_review_brands_payment_evidence(rid,a,0,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');
 if d->>'manual_review_complete'<>'false' then raise exception 'unreviewed payment ignored';end if;
 begin perform public.admin_review_brands_payment_evidence(rid,a,0,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');raise exception 'stale accepted';exception when serialization_failure then null;end;
 d:=public.admin_review_brands_payment_evidence(rid,b,0,'manual_evidence_reviewed','Fixture cash receipt','Independent check fixture');
 if d->>'manual_review_complete'<>'true' or d->>'provider_live_verified'<>'false' or d->>'release_enabled'<>'false' then raise exception 'review status %',d;end if;
 if public.admin_get_brands_financial_status(rid)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'independent review';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 if public.get_my_brands_financial_status(i)->>'financial_state' is distinct from 'manual_evidence_reviewed' or public.get_my_brands_financial_status(i)->>'provider_live_verified' is distinct from 'false' or public.get_my_brands_financial_status(i)->>'release_enabled' is distinct from 'false' then raise exception 'customer projection';end if;
 if public.get_my_brands_financial_status(gen_random_uuid())->>'financial_state' is distinct from 'unavailable' then raise exception 'foreign invoice';end if;
 begin perform public.admin_get_brands_financial_status(rid);raise exception 'customer staff access';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 d:=public.admin_review_brands_payment_evidence(rid,a,1,'disputed','Fixture dispute notice','Rollback adverse evidence');
 if d->>'manual_review_complete'<>'false' or d->>'adverse_evidence'<>'true' then raise exception 'adverse state %',d;end if;
 begin perform public.admin_review_brands_payment_evidence(rid,a,2,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');raise exception 'adverse cleared';exception when insufficient_privilege then null;end;
 if public.admin_get_brands_financial_status(rid)->>'financial_state' is distinct from 'review_required' then raise exception 'adverse projection';end if;
 perform set_config('brands.test.payment_b',b::text,true);perform set_config('brands.test.invoice_id',i::text,true);
end $test$;
reset role;
do $assert$ begin
 if (select count(*) from public.invoice_payments where invoice_id=current_setting('brands.test.invoice_id')::uuid)<>2 or (select sum(amount) from public.invoice_payments where invoice_id=current_setting('brands.test.invoice_id')::uuid)<>1200 then raise exception 'ledger changed';end if;
 update public.invoice_payments set metadata=coalesce(metadata,'{}'::jsonb)||'{"fixture_changed":true}'::jsonb where id=current_setting('brands.test.payment_b')::uuid;
end $assert$;
set local role authenticated;
do $stale$ declare d jsonb; begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 d:=public.admin_get_brands_payment_evidence(current_setting('brands.test.rid')::uuid);
 if not exists(select 1 from jsonb_array_elements(d->'payments') x where x->>'payment_id'=current_setting('brands.test.payment_b') and x->>'assessment'='stale_review') then raise exception 'changed ledger not detected';end if;
end $stale$;
reset role;
set local role anon;
do $anon$ begin begin perform public.admin_get_brands_payment_evidence(null);raise exception 'anon access';exception when insufficient_privilege then null;end;end $anon$;
reset role;
do $sandbox$
declare i uuid;u uuid;d jsonb;
begin
 select inv.id,c.xlab_auth_user_id into strict i,u from brands_private.manufacturing_requests r join brands_private.manufacturing_quote_links l on l.request_id=r.id join public.opps_quotes q on q.id=l.quote_id join public.opps_invoices inv on inv.id=q.converted_invoice_id join public.clients c on c.id=r.client_id where r.request_key='f3fd3a6a-f8a4-4b7c-bd31-202611300001' and inv.invoice_number='OPPS-INV-2026-0010';
 perform set_config('request.jwt.claim.sub',u::text,true);
 d:=public.get_my_brands_financial_status(i);
 if d->>'financial_state' is distinct from 'unpaid' or d->>'sandbox_state' is distinct from 'matched_sandbox' or (d->>'recorded_amount')::numeric is distinct from 0::numeric or d->>'release_enabled' is distinct from 'false' then raise exception 'sandbox projection %',d;end if;
end $sandbox$;
set local role anon;
do $deny$ begin begin perform public.get_my_brands_financial_status(null);raise exception 'anon';exception when insufficient_privilege then null;end;end $deny$;
reset role;
select 'PASS: shared financial contract, unpaid partial settled independent review adverse and real sandbox separation; no release' result;rollback;