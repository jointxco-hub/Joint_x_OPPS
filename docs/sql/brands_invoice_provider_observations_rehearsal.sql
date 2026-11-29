begin;
-- BRANDS-22D3D4E2: validated callback observations, NOT a payment ledger.
-- Until an environment-bound checkout intent exists, all manufacturing ITNs are held for review.
create table brands_private.invoice_provider_observations(
 invoice_id uuid not null references public.opps_invoices(id) on delete restrict,
 tenant_id uuid not null references public.tenants(id) on delete restrict,
 provider_reference text not null check(char_length(provider_reference) between 1 and 128),
 environment text not null check(environment in ('live','sandbox')),
 invoice_reference text not null check(char_length(invoice_reference) between 1 and 200),
 amount numeric(14,2) not null check(amount>0),
 first_seen_at timestamptz not null default now(),
 last_seen_at timestamptz not null default now(),
 occurrence_count bigint not null default 1,
 primary key(invoice_id,provider_reference,environment,invoice_reference,amount)
);
alter table brands_private.invoice_provider_observations enable row level security;
revoke all on brands_private.invoice_provider_observations from public,anon,authenticated,service_role;
create function brands_private.is_manufacturing_invoice(p_id uuid)
returns boolean language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from public.opps_invoices i join public.opps_quotes q on q.id=i.source_quote_id or q.converted_invoice_id=i.id join brands_private.manufacturing_quote_links l on l.quote_id=q.id where i.id=p_id)
$$;
revoke all on function brands_private.is_manufacturing_invoice(uuid) from public,anon,authenticated,service_role;
create function public.route_validated_invoice_payfast_itn(p_invoice_id uuid,p_amount numeric,p_pf_payment_id text,p_invoice_reference text,p_environment text,p_raw_itn jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare i public.opps_invoices; ref text:=btrim(p_pf_payment_id); inv_ref text:=btrim(p_invoice_reference);
begin
 if not brands_private.is_manufacturing_invoice(p_invoice_id) then
 return public.apply_invoice_payfast_payment(p_invoice_id,p_amount,p_pf_payment_id,p_raw_itn);
 end if;
 if p_environment is null or p_environment not in ('live','sandbox') or ref is null or char_length(ref) not between 1 and 128 or inv_ref is null or char_length(inv_ref) not between 1 and 200 or p_amount is null or p_amount<=0 or p_amount>=1000000000 or p_amount<>round(p_amount,2) then return jsonb_build_object('ok',false,'reason','INVALID_PROVIDER_EVIDENCE');end if;
 select * into i from public.opps_invoices where id=p_invoice_id for update;
 if not found then return jsonb_build_object('ok',false,'reason','INVOICE_NOT_FOUND');end if;
 insert into brands_private.invoice_provider_observations(invoice_id,tenant_id,provider_reference,environment,invoice_reference,amount)
 values(i.id,i.tenant_id,ref,p_environment,inv_ref,p_amount)
 on conflict(invoice_id,provider_reference,environment,invoice_reference,amount) do update set occurrence_count=brands_private.invoice_provider_observations.occurrence_count+1,last_seen_at=now();
 return jsonb_build_object('ok',true,'ignored',true,'reason','PROVIDER_OBSERVATION_REVIEW_REQUIRED','environment',p_environment,'reference_matches',inv_ref=i.invoice_number,'credited',false);
end $$;
revoke all on function public.route_validated_invoice_payfast_itn(uuid,numeric,text,text,text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.route_validated_invoice_payfast_itn(uuid,numeric,text,text,text,jsonb) to service_role;
create function public.admin_get_brands_provider_observations(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare base jsonb; inv uuid; rows jsonb;
begin
 base:=public.admin_get_brands_order_payment_projection(p_request_id);inv:=(base->>'invoice_id')::uuid;
 select coalesce(jsonb_agg(jsonb_build_object('provider_reference',o.provider_reference,'environment',o.environment,'amount',o.amount,'invoice_reference_matches',o.invoice_reference=i.invoice_number,'occurrence_count',o.occurrence_count,'first_seen_at',o.first_seen_at,'last_seen_at',o.last_seen_at,'reference_conflict',exists(select 1 from brands_private.invoice_provider_observations b where b.provider_reference=o.provider_reference and (b.invoice_id,b.environment,b.invoice_reference,b.amount) is distinct from (o.invoice_id,o.environment,o.invoice_reference,o.amount))) order by o.last_seen_at desc),'[]') into rows
 from (select * from brands_private.invoice_provider_observations where invoice_id=inv order by last_seen_at desc limit 100) o join public.opps_invoices i on i.id=o.invoice_id and i.tenant_id=o.tenant_id;
 return jsonb_build_object('invoice_id',inv,'observations',rows,'provider_live_verified',false,'checkout_enabled',false,'release_enabled',false);
end $$;
revoke all on function public.admin_get_brands_provider_observations(uuid) from public,anon,authenticated,service_role;
grant execute on function public.admin_get_brands_provider_observations(uuid) to authenticated;
-- Close both legacy entry points while the new payment-intent contract is under review.
do $patch$
declare d text;p text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.apply_invoice_payfast_payment(uuid,numeric,text,jsonb)'::regprocedure) is distinct from 'ffbf05bee0c6bba104db3c5257d1f1b8' or (select md5(prosrc) from pg_proc where oid='public.begin_invoice_payment(text)'::regprocedure) is distinct from '16d08f9124b9340acce039bdf24a3780' then raise exception 'Invoice payment entry points changed; review';end if;
 d:=pg_get_functiondef('public.apply_invoice_payfast_payment(uuid,numeric,text,jsonb)'::regprocedure);
 p:=replace(d,'  -- Resolve before the legacy invoice lock',E'  if brands_private.is_manufacturing_invoice(p_invoice_id) then return jsonb_build_object(\'ok\',false,\'reason\',\'PROVIDER_ENVIRONMENT_REQUIRED\');end if;\n  -- Resolve before the legacy invoice lock');
 if p=d then raise exception 'Callback patch anchor missing';end if;execute p;
 d:=pg_get_functiondef('public.begin_invoice_payment(text)'::regprocedure);
 p:=replace(d,'  v_balance := public.invoice_balance_due(v_invoice.id);',E'  if brands_private.is_manufacturing_invoice(v_invoice.id) then return jsonb_build_object(\'ok\',false,\'reason\',\'UNAVAILABLE\');end if;\n  v_balance := public.invoice_balance_due(v_invoice.id);');
 if p=d then raise exception 'Checkout patch anchor missing';end if;execute p;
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
do $details$ begin
 perform set_config('brands.test.inv_num',(select invoice_number from public.opps_invoices where id=current_setting('brands.test.invoice_id')::uuid),true);
 perform set_config('brands.test.token',(select share_token from public.opps_invoices where id=current_setting('brands.test.invoice_id')::uuid),true);
end $details$;
set local role service_role;
do $ingress$
declare i uuid:=current_setting('brands.test.invoice_id')::uuid;n text:=current_setting('brands.test.inv_num'); d jsonb;
begin
 if public.begin_invoice_payment(current_setting('brands.test.token'))->>'ok'<>'false' then raise exception 'legacy checkout allowed';end if;
 if public.apply_invoice_payfast_payment(i,1200,'fixture-legacy','{}')->>'reason'<>'PROVIDER_ENVIRONMENT_REQUIRED' then raise exception 'legacy bypass';end if;
 d:=public.route_validated_invoice_payfast_itn(i,1200,'fixture-1',n,'sandbox','{"signature":"not stored"}');
 if d->>'credited'<>'false' or d->>'environment'<>'sandbox' then raise exception 'sandbox credited';end if;
 perform public.route_validated_invoice_payfast_itn(i,1200,'fixture-1',n,'sandbox','{}');
 d:=public.route_validated_invoice_payfast_itn(i,1200,'fixture-1',n,'live','{}');
 if d->>'credited'<>'false' or d->>'environment'<>'live' then raise exception 'live prematurely credited';end if;
 if public.route_validated_invoice_payfast_itn(i,1200,'fixture-2',n,'unknown','{}')->>'ok'<>'false' then raise exception 'unknown environment';end if;
 if public.route_validated_invoice_payfast_itn(i,1200,'fixture-3','wrong-reference','live','{}')->>'reference_matches'<>'false' then raise exception 'wrong reference';end if;
 if public.route_validated_invoice_payfast_itn(gen_random_uuid(),1200,'fixture','unknown','live','{}')->>'reason'<>'INVOICE_NOT_FOUND' then raise exception 'legacy unknown behavior';end if;
end $ingress$;
reset role;
do $assert$ begin
 if (select count(*) from brands_private.invoice_provider_observations where invoice_id=current_setting('brands.test.invoice_id')::uuid)<>3 or (select occurrence_count from brands_private.invoice_provider_observations where invoice_id=current_setting('brands.test.invoice_id')::uuid and environment='sandbox')<>2 or exists(select 1 from public.invoice_payments where invoice_id=current_setting('brands.test.invoice_id')::uuid) then raise exception 'observation or ledger mismatch';end if;
end $assert$;
set local role authenticated;
do $review$ declare d jsonb;begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_get_brands_provider_observations(current_setting('brands.test.rid')::uuid);
 if d->>'provider_live_verified'<>'false' or d->>'release_enabled'<>'false' or (select count(*) from jsonb_array_elements(d->'observations') x where x->>'reference_conflict'='true')<>2 then raise exception 'review %',d;end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_provider_observations(current_setting('brands.test.rid')::uuid);raise exception 'customer read';exception when insufficient_privilege then null;end;
end $review$;
reset role;
set local role anon;
do $anon$ begin begin perform public.route_validated_invoice_payfast_itn(null,1200,'fixture','fixture','live','{}');raise exception 'anonymous ingress';exception when insufficient_privilege then null;end;end $anon$;
reset role;
select 'PASS: environment-separated provider observations, replay, mismatch and conflict visibility, legacy checkout and callback blocked, no payment posting' result;rollback;