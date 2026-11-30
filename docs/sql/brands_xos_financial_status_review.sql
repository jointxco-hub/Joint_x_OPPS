-- XOS read-only financial projection. Preserve host authorization and non-Brands behavior.
do $patch$
declare d text;n text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.get_xos_orders_for_host(text,integer)'::regprocedure) is distinct from '916742a3a7afb3c47829cce8e2f2c3aa' or (select md5(prosrc) from pg_proc where oid='public.get_xos_order_detail_for_host(text,text)'::regprocedure) is distinct from '063c88cb92e9ec9abf678b56cfcf5cb8' or (select md5(prosrc) from pg_proc where oid='brands_private.order_financial_summary(uuid,uuid,uuid,boolean)'::regprocedure) is distinct from 'ce6782ab9922cab116cbf700f97cff31' then raise exception 'XOS or financial contract changed; review';end if;
 d:=pg_get_functiondef('public.get_xos_orders_for_host(text,integer)'::regprocedure);
 n:=replace(d,$old$      'payment_status', order_row.payment_status,$old$,$new$      'payment_status', case when order_row.financial_status is null then order_row.payment_status else 'reconciliation_required' end,
      'financial_status', order_row.financial_status,$new$);
 n:=replace(n,$old$      coalesce(o.payment_status, 'pending')::text as payment_status,$old$,$new$      coalesce(o.payment_status, 'pending')::text as payment_status,
      brands_private.order_financial_summary(o.id,o.client_id,o.tenant_id,o.portal_show_balance) as financial_status,$new$);
 if n=d or position('order_financial_summary' in n)=0 or position('order_row.financial_status' in n)=0 then raise exception 'List anchors missing';end if;execute n;
 d:=pg_get_functiondef('public.get_xos_order_detail_for_host(text,text)'::regprocedure);
 n:=replace(d,'  result jsonb;','  result jsonb; financial jsonb;');
 n:=replace(n,'  result := jsonb_build_object(', '  financial := brands_private.order_financial_summary(order_row.id,order_row.client_id,order_row.tenant_id,order_row.portal_show_balance);
  result := jsonb_build_object(');
 n:=replace(n,$old$    'payment_status', coalesce(order_row.payment_status, 'pending'),$old$,$new$    'payment_status', case when financial is null then coalesce(order_row.payment_status, 'pending') else 'reconciliation_required' end,
    'financial_status', financial,$new$);
 if n=d or position('financial := brands_private.order_financial_summary' in n)=0 or position('''financial_status'', financial' in n)=0 then raise exception 'Detail anchors missing';end if;execute n;
end $patch$;
revoke execute on function public.get_xos_orders_for_host(text,integer),public.get_xos_order_detail_for_host(text,text) from public,anon;
grant execute on function public.get_xos_orders_for_host(text,integer),public.get_xos_order_detail_for_host(text,text) to authenticated;
