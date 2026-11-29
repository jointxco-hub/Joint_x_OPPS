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
