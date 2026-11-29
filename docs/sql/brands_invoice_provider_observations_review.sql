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
