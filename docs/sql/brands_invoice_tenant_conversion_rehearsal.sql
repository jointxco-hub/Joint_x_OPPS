begin;
-- OPPS/BRANDS-22D3D2. Narrow canonical conversion fix. No historical data writes.
-- Fail closed if the canonical function has changed since review.
do $patch$
declare definition text; patched text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.convert_quote_to_invoice(uuid)'::regprocedure) is distinct from 'b4d8a4533879519ec5d05207e7316fb2' then raise exception 'Unexpected canonical conversion version; review before applying';end if;
 definition:=pg_get_functiondef('public.convert_quote_to_invoice(uuid)'::regprocedure);
 patched:=replace(definition,'invoice_id, line_number, item_name, item_description, item_type,','invoice_id, tenant_id, line_number, item_name, item_description, item_type,');
 patched:=replace(patched,'v_invoice_id, v_line_number,','v_invoice_id, v_quote.tenant_id, v_line_number,');
 if patched=definition or strpos(patched,'invoice_id, tenant_id, line_number, item_name, item_description, item_type,')=0 or strpos(patched,'v_invoice_id, v_quote.tenant_id, v_line_number,')=0 then raise exception 'Conversion patch anchors missing';end if;
 execute patched;
end $patch$;

do $fixture$
declare u uuid; c uuid; t uuid; staff uuid; rid uuid; stamp timestamptz;
begin
 select cl.xlab_auth_user_id,cl.id,cl.tenant_id into u,c,t from public.clients cl join public.tenants jt on jt.id=cl.tenant_id and jt.slug='joint-x' join auth.users a on a.id=cl.xlab_auth_user_id where cl.portal_enabled and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and not exists(select 1 from public.users x where x.auth_user_id=a.id and x.is_active is true) limit 1;
 select a.id into staff from auth.users a join public.users x on x.auth_user_id=a.id and x.is_active and x.role in ('admin','manager','finance_admin','finance') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) limit 1;
 if u is null or staff is null then raise exception 'fixtures unavailable';end if;
 insert into brands_private.manufacturing_requests(client_id,product_key,request_key,quantity,notes,snapshot,status,source_kind) values(c,'custom',gen_random_uuid(),10,'fixture',jsonb_build_object('product_name','Quote rehearsal','source_kind','custom'),'reviewing','custom') returning id,updated_at into rid,stamp;
 perform set_config('brands.test.customer',u::text,true);perform set_config('brands.test.rid',rid::text,true);perform set_config('brands.test.stamp',stamp::text,true);perform set_config('brands.test.staff',staff::text,true);perform set_config('request.jwt.claim.sub',u::text,true);
end $fixture$;
set local role authenticated;
do $test$
declare rid uuid:=current_setting('brands.test.rid')::uuid;stamp timestamptz:=current_setting('brands.test.stamp')::timestamptz;q uuid;i uuid;rev uuid;d jsonb;k text:=gen_random_uuid()::text;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_create_brands_manufacturing_quote(rid,stamp,12000,14900,0,0,0,current_date+14,'Rehearsal terms');q:=(d->>'quote_id')::uuid;
 begin perform public.admin_create_brands_manufacturing_invoice(rid,null);raise exception 'unaccepted invoice';exception when serialization_failure then null;end;
 d:=public.mark_quote_sent(q);rev:=(d->>'published_revision_id')::uuid;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 perform public.respond_my_brands_manufacturing_quote(q,1,'accept','Test','');
 begin perform public.admin_get_brands_manufacturing_preflight(rid);raise exception 'merchant preflight';exception when insufficient_privilege then null;end;
 begin perform public.admin_create_brands_manufacturing_invoice(rid,rev);raise exception 'merchant invoice';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 begin perform public.convert_quote_to_order(q);raise exception 'unpaid order';exception when insufficient_privilege then null;end;
 begin perform public.admin_create_brands_manufacturing_invoice(rid,gen_random_uuid());raise exception 'wrong revision';exception when serialization_failure then null;end;
 d:=public.admin_create_brands_manufacturing_invoice(rid,rev);i:=(d->>'invoice_id')::uuid;
 if i is null or d->>'status'<>'draft' or public.admin_create_brands_manufacturing_invoice(rid,rev)->>'invoice_id'<>i::text then raise exception 'invoice creation or replay';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 if exists(select 1 from jsonb_array_elements(public.get_my_brands_manufacturing_billing()) x where x->>'invoice_id'=i::text) then raise exception 'draft visible';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 perform public.issue_invoice(i,now()+interval '14 days');
 perform public.record_manual_invoice_payment(i,500,'REHEARSAL-'||k,now(),'eft','Rollback only',k);
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 if not exists(select 1 from jsonb_array_elements(public.get_my_brands_manufacturing_billing()) x where x->>'invoice_id'=i::text and x->>'payment_status'='partial' and (x->>'balance_due')::numeric=849) then raise exception 'partial ledger';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_brands_manufacturing_preflight(rid);
 if d->>'financial_checks_pass'<>'false' or not exists(select 1 from jsonb_array_elements(d->'checks') x where x->>'code'='INVOICE_MATCH' and x->>'status'='pass') or not exists(select 1 from jsonb_array_elements(d->'checks') x where x->>'code'='INVOICE_LINE_TENANT' and x->>'status'='pass') then raise exception 'partial preflight %',d;end if;
 perform public.record_manual_invoice_payment(i,849,'REHEARSAL-B-'||k,now(),'eft','Rollback only',k||'-b');
 d:=public.admin_get_brands_manufacturing_billing(rid);
 if d->>'payment_status'<>'paid' or (d->>'balance_due')::numeric<>0 or d->>'production_released'<>'false' then raise exception 'paid boundary';end if;
 d:=public.admin_get_brands_manufacturing_preflight(rid);
 if d->>'financial_checks_pass'<>'true' or d->>'release_enabled'<>'false' then raise exception 'scoped paid invoice check failed';end if;
 begin perform public.convert_quote_to_order(q);raise exception 'paid order released';exception when insufficient_privilege then null;end;
 perform set_config('brands.test.invoice',i::text,true);perform set_config('brands.test.quote',q::text,true);
end $test$;
reset role;
do $assert$ begin
 if exists(select 1 from public.orders where source_quote_id=current_setting('brands.test.quote')::uuid or source_invoice_id=current_setting('brands.test.invoice')::uuid) then raise exception 'order created';end if;
 if (select count(*) from public.invoice_payments where invoice_id=current_setting('brands.test.invoice')::uuid)<>2 then raise exception 'ledger count';end if;
end $assert$;
do $scope$ begin
 if exists(select 1 from public.opps_invoice_items ii join public.opps_invoices i on i.id=ii.invoice_id where i.id=current_setting('brands.test.invoice')::uuid and ii.tenant_id is distinct from i.tenant_id) then raise exception 'child tenant mismatch';end if;
end $scope$;
set local role anon;
do $anon$ begin begin perform public.admin_get_brands_manufacturing_preflight(null);raise exception 'anon allowed';exception when insufficient_privilege then null;end;end $anon$;
reset role;select 'PASS: canonical invoice items tenant-scoped, totals preserved, partial and paid ledger reconciled, duplicate prevention and release held' result;rollback;