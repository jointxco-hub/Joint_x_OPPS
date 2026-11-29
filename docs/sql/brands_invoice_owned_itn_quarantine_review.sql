-- BRANDS-22D3D4D2: quarantine verified retail ITNs addressed to invoice-owned orders.
-- No financial posting, no paid transition. Six-argument legacy ingress has unknown environment.
create table brands_private.invoice_owned_retail_itn_conflicts(
 xlab_order_id uuid not null references public.xlab_orders(id) on delete restrict,
 payment_reference text not null check(char_length(payment_reference) between 1 and 200),
 observed_environment text not null check(observed_environment in ('unknown','live','sandbox')),
 amount numeric not null check(amount>0),
 first_seen_at timestamptz not null default now(),last_seen_at timestamptz not null default now(),
 occurrence_count bigint not null default 1,
 primary key(xlab_order_id,payment_reference,observed_environment,amount)
);
alter table brands_private.invoice_owned_retail_itn_conflicts enable row level security;
revoke all on brands_private.invoice_owned_retail_itn_conflicts from public,anon,authenticated,service_role;
create function brands_private.quarantine_invoice_owned_retail_itn(p_order_id uuid,p_order_number text,p_status text,p_reference text,p_amount numeric,p_environment text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare g jsonb; ref text:=nullif(btrim(p_reference),''); env text;
begin
 g:=public.brands_order_checkout_guard(p_order_id);
 if g->>'reason' is distinct from 'INVOICE_OWNED_PAYMENT' then return null;end if;
 if not exists(select 1 from public.xlab_orders where id=p_order_id and order_number=p_order_number) then return jsonb_build_object('outcome','order_identity_mismatch');end if;
 env:=case when p_environment in ('live','sandbox') then p_environment else 'unknown' end;
 if upper(coalesce(p_status,''))='COMPLETE' and ref is not null and char_length(ref)<=200 and p_amount is not null and p_amount>0 and p_amount<1000000000 then
 insert into brands_private.invoice_owned_retail_itn_conflicts(xlab_order_id,payment_reference,observed_environment,amount)
 values(p_order_id,ref,env,p_amount)
 on conflict(xlab_order_id,payment_reference,observed_environment,amount)
 do update set occurrence_count=brands_private.invoice_owned_retail_itn_conflicts.occurrence_count+1,last_seen_at=now();
 end if;
 return jsonb_build_object('outcome','invoice_owned_payment_review','should_sync',false);
end $$;
revoke all on function brands_private.quarantine_invoice_owned_retail_itn(uuid,text,text,text,numeric,text) from public,anon,authenticated,service_role;
do $patch$
declare d text;p text;old text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb)'::regprocedure) is distinct from '20311719221b3f6a3d44ce34acc5b9aa' or (select md5(prosrc) from pg_proc where oid='public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb,text)'::regprocedure) is distinct from '247f9f6f566178799b8038643935af99' then raise exception 'Payment ingress changed; review required';end if;
 d:=pg_get_functiondef('public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb)'::regprocedure);
 p:=replace(d,'  amount_matches := p_amount_gross', E'  declare v_brands_guard jsonb; begin\n    v_brands_guard:=brands_private.quarantine_invoice_owned_retail_itn(p_order_id,p_order_number,p_payment_status,p_pf_payment_id,p_amount_gross,\'unknown\');\n    if v_brands_guard is not null then return v_brands_guard;end if;\n  end;\n  amount_matches := p_amount_gross');
 if p=d then raise exception 'Legacy ingress anchor missing';end if;execute p;
 d:=pg_get_functiondef('public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb,text)'::regprocedure);
 p:=replace(d,'  select * into v_payment', E'  declare v_brands_guard jsonb; begin\n    v_brands_guard:=brands_private.quarantine_invoice_owned_retail_itn(p_order_id,p_order_number,p_payment_status,p_pf_payment_id,p_amount_gross,p_payment_environment);\n    if v_brands_guard is not null then return v_brands_guard;end if;\n  end;\n  select * into v_payment');
 if p=d then raise exception 'Environment ingress anchor missing';end if;execute p;
end $patch$;
