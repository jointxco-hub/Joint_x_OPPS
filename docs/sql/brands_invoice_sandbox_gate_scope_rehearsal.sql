begin;
-- BRANDS-22D3D4E5: limit sandbox rehearsal to one explicitly designated invoice and time window.
alter table brands_private.invoice_intent_gate
 add column allowed_invoice_id uuid references public.opps_invoices(id) on delete restrict,
 add column enabled_until timestamptz,
 add constraint sandbox_intent_gate_scope check(not sandbox_intents_enabled or (allowed_invoice_id is not null and enabled_until is not null));
do $patch$
declare d text;p text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.prepare_brands_invoice_intent(uuid,uuid,uuid,text)'::regprocedure) is distinct from '4577b715f8f26b28653111ea720148a7' or (select md5(prosrc) from pg_proc where oid='public.match_brands_invoice_intent(uuid,numeric,text,text,text)'::regprocedure) is distinct from '106d9f1281d5628aaf9f9b0dcecf39c4' then raise exception 'Intent functions changed; review required';end if;
 d:=pg_get_functiondef('public.prepare_brands_invoice_intent(uuid,uuid,uuid,text)'::regprocedure);
 p:=replace(d,'where singleton and sandbox_intents_enabled)','where singleton and sandbox_intents_enabled and allowed_invoice_id=p_invoice_id and enabled_until>now() and enabled_until<=now()+interval ''30 minutes'')');
 if p=d then raise exception 'Prepare gate anchor missing';end if;execute p;
 d:=pg_get_functiondef('public.match_brands_invoice_intent(uuid,numeric,text,text,text)'::regprocedure);
 p:=replace(d,'where singleton and sandbox_intents_enabled)','where singleton and sandbox_intents_enabled and allowed_invoice_id=p_invoice_id and enabled_until>now() and enabled_until<=now()+interval ''30 minutes'')');
 if p=d then raise exception 'Match gate anchor missing';end if;execute p;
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
do $invoice$
declare rid uuid:=current_setting('brands.test.rid')::uuid; stamp timestamptz:=current_setting('brands.test.stamp')::timestamptz; q uuid;i uuid;rev uuid;d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_create_brands_manufacturing_quote(rid,stamp,12000,0,0,0,0,current_date+14,'Fixture');q:=(d->>'quote_id')::uuid;
 d:=public.mark_quote_sent(q);rev:=(d->>'published_revision_id')::uuid;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 perform public.respond_my_brands_manufacturing_quote(q,1,'accept','Fixture','');
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_create_brands_manufacturing_invoice(rid,rev);i:=(d->>'invoice_id')::uuid;
 perform public.issue_invoice(i,now()+interval '14 days');
 perform set_config('brands.test.invoice_id',i::text,true);
 begin perform public.route_validated_invoice_payfast_itn(i,1200,'fixture','fixture','live','{}');raise exception 'authenticated ingress allowed';exception when insufficient_privilege then null;end;
end $invoice$;
reset role;

do $key$ begin perform set_config('brands.test.intent_key',gen_random_uuid()::text,true);end $key$;
set local role service_role;
do $disabled$ begin
 if public.prepare_brands_invoice_intent(current_setting('brands.test.customer')::uuid,current_setting('brands.test.invoice_id')::uuid,current_setting('brands.test.intent_key')::uuid,'sandbox')->>'reason' is distinct from 'INTENTS_DISABLED' then raise exception 'closed gate failed';end if;
end $disabled$;
reset role;
-- Opening an unscoped gate is impossible.
do $scope$ begin
 begin update brands_private.invoice_intent_gate set sandbox_intents_enabled=true;raise exception 'unscoped gate';exception when check_violation then null;end;
end $scope$;
update brands_private.invoice_intent_gate set sandbox_intents_enabled=true,allowed_invoice_id=current_setting('brands.test.invoice_id')::uuid,enabled_until=now()+interval '25 minutes';
set local role service_role;
do $other$ begin
 if public.prepare_brands_invoice_intent(current_setting('brands.test.customer')::uuid,gen_random_uuid(),gen_random_uuid(),'sandbox')->>'reason' is distinct from 'INTENTS_DISABLED' then raise exception 'non-designated invoice passed';end if;
end $other$;
reset role;
update brands_private.invoice_intent_gate set enabled_until=now()-interval '1 minute';
set local role service_role;
do $expired_gate$ begin
 if public.prepare_brands_invoice_intent(current_setting('brands.test.customer')::uuid,current_setting('brands.test.invoice_id')::uuid,gen_random_uuid(),'sandbox')->>'reason' is distinct from 'INTENTS_DISABLED' then raise exception 'expired gate passed';end if;
end $expired_gate$;
reset role;
update brands_private.invoice_intent_gate set enabled_until=now()+interval '25 minutes';
set local role service_role;
do $prepare$
declare i uuid:=current_setting('brands.test.invoice_id')::uuid;u uuid:=current_setting('brands.test.customer')::uuid;k uuid:=current_setting('brands.test.intent_key')::uuid;d jsonb;ref text;
begin
 if public.prepare_brands_invoice_intent(u,i,k,'live')->>'reason' is distinct from 'INTENTS_DISABLED' then raise exception 'live enabled';end if;
 if public.prepare_brands_invoice_intent(gen_random_uuid(),i,k,'sandbox')->>'ok' is distinct from 'false' then raise exception 'wrong user';end if;
 d:=public.prepare_brands_invoice_intent(u,i,k,'sandbox');ref:=d->>'reference';
 if d->>'ok' is distinct from 'true' or d->>'environment' is distinct from 'sandbox' or (d->>'amount')::numeric is distinct from 1200::numeric or d->>'checkout_url' is not null or ref is null then raise exception 'prepare %',d;end if;
 if public.prepare_brands_invoice_intent(u,i,k,'sandbox')->>'reference' is distinct from ref then raise exception 'replay';end if;
 if public.prepare_brands_invoice_intent(u,i,gen_random_uuid(),'sandbox')->>'reason' is distinct from 'EXISTING_INTENT_REVIEW' then raise exception 'second intent';end if;
 perform set_config('brands.test.intent_ref',ref,true);
end $prepare$;
reset role;
savepoint before_match;
set local role service_role;
do $match$
declare i uuid:=current_setting('brands.test.invoice_id')::uuid;ref text:=current_setting('brands.test.intent_ref');d jsonb;
begin
 d:=public.match_brands_invoice_intent(i,1200,'test-provider',ref,'sandbox');
 if d->>'reason' is distinct from 'MATCHED_SANDBOX' or d->>'credited' is distinct from 'false' then raise exception 'match %',d;end if;
 if public.match_brands_invoice_intent(i,1200,'test-provider',ref,'sandbox')->>'replayed' is distinct from 'true' then raise exception 'callback replay';end if;
 if public.match_brands_invoice_intent(i,1200,'test-provider',ref,'live')->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' then raise exception 'environment mismatch';end if;
 if public.match_brands_invoice_intent(i,1200,'test-provider',ref,'sandbox')->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' then raise exception 'conflict cleared';end if;
end $match$;
reset role;
rollback to savepoint before_match;
set local role service_role;
do $amount$ begin
 if public.match_brands_invoice_intent(current_setting('brands.test.invoice_id')::uuid,1199,'test-provider',current_setting('brands.test.intent_ref'),'sandbox')->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' then raise exception 'amount mismatch';end if;
end $amount$;
reset role;
rollback to savepoint before_match;
set local role service_role;
do $reference$ begin
 if public.match_brands_invoice_intent(current_setting('brands.test.invoice_id')::uuid,1200,'test-provider','wrong-reference','sandbox')->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' then raise exception 'reference mismatch';end if;
end $reference$;
reset role;
rollback to savepoint before_match;
update brands_private.invoice_payment_intents set created_at=now()-interval '40 minutes',expires_at=now()-interval '20 minutes' where invoice_id=current_setting('brands.test.invoice_id')::uuid;
set local role service_role;
do $expiry$ begin
 if public.match_brands_invoice_intent(current_setting('brands.test.invoice_id')::uuid,1200,'test-provider',current_setting('brands.test.intent_ref'),'sandbox')->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' then raise exception 'expiry mismatch';end if;
end $expiry$;
reset role;
rollback to savepoint before_match;
set local role authenticated;
do $change$ begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 perform public.record_manual_invoice_payment(current_setting('brands.test.invoice_id')::uuid,100,'fixture-change',now(),'eft','Rollback only','intent-change');
end $change$;
reset role;
set local role service_role;
do $balance$ begin
 if public.match_brands_invoice_intent(current_setting('brands.test.invoice_id')::uuid,1200,'test-provider',current_setting('brands.test.intent_ref'),'sandbox')->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' then raise exception 'changed ledger accepted';end if;
end $balance$;
reset role;
rollback to savepoint before_match;
set local role authenticated;
do $access$ begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_invoice_intent(current_setting('brands.test.rid')::uuid);raise exception 'customer admin read';exception when insufficient_privilege then null;end;
 begin perform public.prepare_brands_invoice_intent(current_setting('brands.test.customer')::uuid,current_setting('brands.test.invoice_id')::uuid,current_setting('brands.test.intent_key')::uuid,'sandbox');raise exception 'customer prepare';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 if public.admin_get_brands_invoice_intent(current_setting('brands.test.rid')::uuid)->'intent'->>'state' is distinct from 'prepared' then raise exception 'staff projection';end if;
end $access$;
reset role;
set local role anon;
do $anon$ begin begin perform public.match_brands_invoice_intent(null,1200,'test','test','sandbox');raise exception 'anon match';exception when insufficient_privilege then null;end;end $anon$;
reset role;
do $assert$ begin
 if exists(select 1 from public.invoice_payments where invoice_id=current_setting('brands.test.invoice_id')::uuid) or exists(select 1 from public.orders where source_invoice_id=current_setting('brands.test.invoice_id')::uuid) then raise exception 'financial or order write';end if;
end $assert$;
select 'PASS: single-invoice timed sandbox gate, closed and expired gate, original intent replay and mismatch checks, no ledger posting' result;rollback;