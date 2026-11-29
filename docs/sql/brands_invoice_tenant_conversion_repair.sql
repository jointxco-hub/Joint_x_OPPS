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
