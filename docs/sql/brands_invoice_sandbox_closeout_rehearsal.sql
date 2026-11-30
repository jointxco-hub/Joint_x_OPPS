begin;
-- Post-sandbox closeout: use the designated existing staging test, never a live invoice.
do $fixture$
declare a brands_private.invoice_payment_intents;i public.opps_invoices;q public.opps_quotes;c public.clients;n int;
begin
 select count(*) into n from brands_private.invoice_payment_intents where environment='sandbox' and state='matched_sandbox';
 if n<>1 then raise exception 'Exactly one matched sandbox intent required; review test selection';end if;
 select * into a from brands_private.invoice_payment_intents where environment='sandbox' and state='matched_sandbox';
 select * into i from public.opps_invoices where id=a.invoice_id;
 select * into q from public.opps_quotes where id=i.source_quote_id;
 select * into c from public.clients where id=i.customer_id;
 if i.invoice_number<>'OPPS-INV-2026-0010' or a.amount<>60 or i.total<>60 or q.status<>'accepted' or c.xlab_auth_user_id is null or a.matched_at is null or a.matched_at>a.expires_at or a.matched_provider_reference is null or exists(select 1 from brands_private.invoice_intent_gate where sandbox_intents_enabled or allowed_invoice_id is not null or enabled_until is not null) or exists(select 1 from public.invoice_payments where invoice_id=i.id) or exists(select 1 from public.orders where source_invoice_id=i.id or source_quote_id=q.id) then raise exception 'Unexpected fixture or gate state';end if;
 perform set_config('brands.closeout.invoice',i.id::text,true);perform set_config('brands.closeout.uid',c.xlab_auth_user_id::text,true);perform set_config('brands.closeout.ref',a.reference,true);perform set_config('brands.closeout.provider',a.matched_provider_reference,true);
 select occurrence_count into n from brands_private.invoice_provider_observations where invoice_id=i.id and provider_reference=a.matched_provider_reference and environment='sandbox' and invoice_reference=a.reference and amount=a.amount;
 if n is null then raise exception 'Matching observation absent';end if;
 perform set_config('brands.closeout.count',n::text,true);
end $fixture$;
set local role authenticated;
do $customer$
declare d jsonb;i uuid:=current_setting('brands.closeout.invoice')::uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.closeout.uid'),true);
 d:=public.get_my_brands_invoice_test_result(i);
 if d->>'state' is distinct from 'matched_sandbox' or d->>'invoice_credited' is distinct from 'false' or d->>'release_enabled' is distinct from 'false' or (d->>'amount')::numeric is distinct from 60::numeric then raise exception 'Customer receipt mismatch';end if;
 if public.get_my_brands_invoice_test_result(gen_random_uuid())->>'state' is distinct from 'unavailable' then raise exception 'Unrelated invoice exposed';end if;
end $customer$;
reset role;
set local role service_role;
do $replay$
declare d jsonb;
begin
 d:=public.match_brands_invoice_intent(current_setting('brands.closeout.invoice')::uuid,60,current_setting('brands.closeout.provider'),current_setting('brands.closeout.ref'),'sandbox');
 if d->>'reason' is distinct from 'MATCHED_SANDBOX' or d->>'replayed' is distinct from 'true' or d->>'credited' is distinct from 'false' then raise exception 'Late replay failed';end if;
end $replay$;
reset role;
do $assert$
begin
 if (select occurrence_count from brands_private.invoice_provider_observations where invoice_id=current_setting('brands.closeout.invoice')::uuid and environment='sandbox' and provider_reference=current_setting('brands.closeout.provider')) is distinct from current_setting('brands.closeout.count')::bigint+1 then raise exception 'Replay count mismatch';end if;
end $assert$;
set local role service_role;
do $conflict$
declare d jsonb;
begin
 d:=public.match_brands_invoice_intent(current_setting('brands.closeout.invoice')::uuid,60,current_setting('brands.closeout.provider'),current_setting('brands.closeout.ref'),'live');
 if d->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' or d->>'credited' is distinct from 'false' then raise exception 'Conflicting environment not held';end if;
end $conflict$;
reset role;
set local role authenticated;
do $conflict_customer$
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.closeout.uid'),true);
 if public.get_my_brands_invoice_test_result(current_setting('brands.closeout.invoice')::uuid)->>'state' is distinct from 'review_required' then raise exception 'Conflict not projected';end if;
end $conflict_customer$;
reset role;
do $final$
declare i uuid:=current_setting('brands.closeout.invoice')::uuid;
begin
 if exists(select 1 from public.invoice_payments where invoice_id=i) or exists(select 1 from public.orders where source_invoice_id=i) or public.invoice_balance_due(i)<>60 then raise exception 'Sandbox financial mutation';end if;
end $final$;
select 'PASS: actual staging sandbox fixture, customer result, closed-gate late replay, live conflict visible, no financial posting or order' result;
rollback;