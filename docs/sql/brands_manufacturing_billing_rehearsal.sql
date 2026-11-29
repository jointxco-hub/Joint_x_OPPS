begin;
-- BRANDS-22D3C: canonical draft invoice and ledger-derived status; production remains held.
create function brands_private.guard_manufacturing_order()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if exists(select 1 from brands_private.manufacturing_quote_links l where l.quote_id=new.source_quote_id or l.quote_id=(select i.source_quote_id from public.opps_invoices i where i.id=new.source_invoice_id)) then
 raise exception 'Brands manufacturing order release is not enabled' using errcode='42501';end if;
 return new;
end $$;
create trigger brands_manufacturing_order_hold before insert or update of source_quote_id,source_invoice_id on public.orders for each row execute function brands_private.guard_manufacturing_order();
revoke all on function brands_private.guard_manufacturing_order() from public,anon,authenticated;
create function brands_private.guard_manufacturing_invoice_order_link()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if new.source_order_id is not null and exists(select 1 from brands_private.manufacturing_quote_links l where l.quote_id=new.source_quote_id) then
 raise exception 'Brands manufacturing order release is not enabled' using errcode='42501';end if;
 return new;
end $$;
create trigger brands_manufacturing_invoice_order_hold before insert or update of source_order_id,source_quote_id on public.opps_invoices for each row execute function brands_private.guard_manufacturing_invoice_order_link();
revoke all on function brands_private.guard_manufacturing_invoice_order_link() from public,anon,authenticated;
create function public.admin_create_brands_manufacturing_invoice(p_request_id uuid,p_expected_revision uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare q public.opps_quotes;i public.opps_invoices;v public.opps_quote_revisions;r jsonb;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance access required' using errcode='42501';end if;
 select oq.* into q from brands_private.manufacturing_quote_links l join brands_private.manufacturing_requests mr on mr.id=l.request_id join public.clients c on c.id=mr.client_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' join public.opps_quotes oq on oq.id=l.quote_id and oq.customer_id=c.id and oq.tenant_id=t.id where l.request_id=p_request_id and public.can_access_tenant(t.id) for update of oq;
 if not found then raise exception 'Quote unavailable' using errcode='42501';end if;
 if q.status<>'accepted' or q.accepted_revision_id is null or q.accepted_revision_id is distinct from p_expected_revision or q.converted_order_id is not null then raise exception 'Accepted quote revision required' using errcode='40001';end if;
 select * into v from public.opps_quote_revisions where id=q.accepted_revision_id and quote_id=q.id and tenant_id=q.tenant_id;
 if not found or (v.snapshot->>'total')::numeric<=0 or v.snapshot->>'currency_code' is distinct from 'ZAR' then raise exception 'Invalid accepted commercial snapshot' using errcode='22023';end if;
 r:=public.convert_quote_to_invoice(q.id);
 select * into i from public.opps_invoices where id=(r->>'invoice_id')::uuid and source_quote_id=q.id and customer_id=q.customer_id and tenant_id=q.tenant_id and source_order_id is null;
 if not found or i.status='void' or i.total is distinct from (v.snapshot->>'total')::numeric or i.currency_code is distinct from v.snapshot->>'currency_code' then raise exception 'Invoice requires reconciliation' using errcode='40001';end if;
 return jsonb_build_object('invoice_id',i.id,'invoice_number',i.invoice_number,'status',i.status,'replayed',r->'replayed');
end $$;
create function public.admin_get_brands_manufacturing_billing(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare result jsonb;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','finance_admin','finance','manager') then raise exception 'Finance access required' using errcode='42501';end if;
 select jsonb_build_object('quote_id',q.id,'quote_number',q.quote_number,'quote_status',q.status,'accepted_revision_id',q.accepted_revision_id,'invoice_id',i.id,'invoice_number',i.invoice_number,'invoice_status',i.status,'total',i.total,'amount_paid',case when i.id is not null then public.invoice_amount_paid(i.id) end,'balance_due',case when i.id is not null then public.invoice_balance_due(i.id) end,'payment_status',case when i.id is not null then public.invoice_payment_status(i.id) end,'production_released',false)
 into result from brands_private.manufacturing_quote_links l join brands_private.manufacturing_requests r on r.id=l.request_id join public.clients c on c.id=r.client_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' join public.opps_quotes q on q.id=l.quote_id and q.tenant_id=t.id and q.customer_id=c.id
 left join public.opps_invoices i on i.id=q.converted_invoice_id and i.source_quote_id=q.id and i.tenant_id=t.id and i.customer_id=c.id
 where r.id=p_request_id and public.can_access_tenant(t.id);
 return result;
end $$;
create function public.get_my_brands_manufacturing_billing()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare c uuid;t uuid;result jsonb;
begin
 c:=brands_private.verified_workspace_client();select tenant_id into t from public.clients where id=c;
 select coalesce(jsonb_agg(to_jsonb(z) order by z.invoice_date desc,z.invoice_number),'[]'::jsonb) into result from (
 select q.id quote_id,q.quote_number,i.id invoice_id,i.invoice_number,i.invoice_date,i.due_date,i.status,i.currency_code,i.total,public.invoice_amount_paid(i.id) amount_paid,public.invoice_balance_due(i.id) balance_due,public.invoice_payment_status(i.id) payment_status
 from brands_private.manufacturing_quote_links l join brands_private.manufacturing_requests r on r.id=l.request_id and r.client_id=c join public.opps_quotes q on q.id=l.quote_id and q.customer_id=c and q.tenant_id=t and q.accepted_revision_id is not null join public.opps_invoices i on i.id=q.converted_invoice_id and i.source_quote_id=q.id and i.customer_id=c and i.tenant_id=t and i.status not in ('draft','void')
 order by i.invoice_date desc,i.invoice_number limit 100) z;
 return result;
end $$;
revoke all on function public.admin_create_brands_manufacturing_invoice(uuid,uuid),public.admin_get_brands_manufacturing_billing(uuid),public.get_my_brands_manufacturing_billing() from public,anon,authenticated;
grant execute on function public.admin_create_brands_manufacturing_invoice(uuid,uuid),public.admin_get_brands_manufacturing_billing(uuid),public.get_my_brands_manufacturing_billing() to authenticated;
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
 perform public.record_manual_invoice_payment(i,849,'REHEARSAL-B-'||k,now(),'eft','Rollback only',k||'-b');
 d:=public.admin_get_brands_manufacturing_billing(rid);
 if d->>'payment_status'<>'paid' or (d->>'balance_due')::numeric<>0 or d->>'production_released'<>'false' then raise exception 'paid boundary';end if;
 begin perform public.convert_quote_to_order(q);raise exception 'paid order released';exception when insufficient_privilege then null;end;
 perform set_config('brands.test.invoice',i::text,true);perform set_config('brands.test.quote',q::text,true);
end $test$;
reset role;
do $assert$ begin
 if exists(select 1 from public.orders where source_quote_id=current_setting('brands.test.quote')::uuid or source_invoice_id=current_setting('brands.test.invoice')::uuid) then raise exception 'order created';end if;
 if (select count(*) from public.invoice_payments where invoice_id=current_setting('brands.test.invoice')::uuid)<>2 then raise exception 'ledger count';end if;
end $assert$;
set local role anon;
do $anon$ begin begin perform public.get_my_brands_manufacturing_billing();raise exception 'anon allowed';exception when insufficient_privilege then null;end;end $anon$;
reset role;select 'PASS: canonical draft invoice, accepted revision, replay, hidden drafts, partial and paid ledger, order release held, anonymous denied' result;rollback;