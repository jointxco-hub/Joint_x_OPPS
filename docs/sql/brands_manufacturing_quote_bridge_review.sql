-- BRANDS-22D3A: manufacturing enquiry -> canonical OPPS draft quote only.
create table brands_private.manufacturing_quote_links(
 request_id uuid primary key references brands_private.manufacturing_requests(id) on delete restrict,
 quote_id uuid not null unique references public.opps_quotes(id) on delete restrict,
 initial_revision_id uuid not null references public.opps_quote_revisions(id) on delete restrict,
 created_at timestamptz not null default now()
);
alter table brands_private.manufacturing_quote_links enable row level security;
revoke all on brands_private.manufacturing_quote_links from public,anon,authenticated,service_role;
create function public.admin_create_brands_manufacturing_quote(p_request_id uuid,p_expected_updated_at timestamptz,p_unit_cents integer,p_setup_cents integer,p_sample_cents integer,p_shipping_cents integer,p_tax_basis_points integer,p_valid_until date,p_terms text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; c public.clients; t uuid; link brands_private.manufacturing_quote_links; q public.opps_quotes; items jsonb; res jsonb; tax numeric; total numeric; product_name text; cp uuid;
begin
 perform brands_private.require_preparation_reviewer();
 -- Explicit database role, not a JWT email override; canonical quote RPC also checks finance access.
 if public.current_user_app_role() is null or public.current_user_app_role() not in ('admin','finance_admin','finance','manager') then raise exception 'Finance quotation access required' using errcode='42501';end if;
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients cl on cl.id=mr.client_id join public.tenants jt on jt.id=cl.tenant_id and jt.slug='joint-x' and jt.status='active' where mr.id=p_request_id for update of mr;
 if not found then raise exception 'Enquiry unavailable' using errcode='42501';end if;
 select * into c from public.clients where id=r.client_id; t:=c.tenant_id;
 if not public.can_access_tenant(t) then raise exception 'Tenant unavailable' using errcode='42501';end if;
 select * into link from brands_private.manufacturing_quote_links where request_id=r.id;
 if found then
 select * into q from public.opps_quotes where id=link.quote_id and tenant_id=t and customer_id=c.id;
 if not found then raise exception 'Quote linkage requires staff review' using errcode='42501';end if;
 return jsonb_build_object('quote_id',q.id,'quote_number',q.quote_number,'status',q.status,'existing',true);
 end if;
 if r.status<>'reviewing' or r.updated_at is distinct from p_expected_updated_at then raise exception 'Refresh and mark enquiry reviewing first' using errcode='40001';end if;
 if p_unit_cents is null or p_unit_cents not between 1 and 10000000 or p_setup_cents is null or p_setup_cents not between 0 and 10000000 or p_sample_cents is null or p_sample_cents not between 0 and 10000000 or p_shipping_cents is null or p_shipping_cents not between 0 and 10000000 or p_tax_basis_points is null or p_tax_basis_points not between 0 and 10000 or p_valid_until is null or p_valid_until not between current_date and current_date+365 or p_terms is null or char_length(btrim(p_terms)) not between 1 and 1500 then raise exception 'Invalid quotation values' using errcode='22023';end if;
 if r.source_kind='saved' then
 select id into cp from public.client_products where id=r.source_ref and client_id=c.id and tenant_id=t and visible_in_account and status in ('client_approved','ready_to_order','active') and revision=(r.snapshot->>'saved_product_revision')::integer and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz for share;
 if cp is null then raise exception 'Saved product changed or not approved; request fresh configuration' using errcode='40001';end if;
 end if;
 if r.source_kind='catalogue' and not exists(select 1 from public.xlab_products where id=r.source_ref and is_active and show_in_xlab_shop and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz) then raise exception 'Catalogue changed; request fresh configuration' using errcode='40001';end if;
 product_name:=left(coalesce(nullif(btrim(r.snapshot->>'product_name'),''),'Manufacturing service'),100);
 tax:=p_tax_basis_points::numeric/100;
 items:=jsonb_build_array(jsonb_build_object('role','product','item_name',product_name,'quantity',r.quantity,'unit','unit','rate',p_unit_cents::numeric/100,'tax_percentage',tax,'source_client_product_id',cp,'source_metadata',jsonb_build_object('brands_manufacturing_request_id',r.id,'source_kind',r.source_kind)));
 if p_setup_cents>0 then items:=items||jsonb_build_array(jsonb_build_object('role','setup_fee','item_name','Once-off setup','quantity',1,'rate',p_setup_cents::numeric/100,'tax_percentage',tax));end if;
 if p_sample_cents>0 then items:=items||jsonb_build_array(jsonb_build_object('role','addon','item_name','Sampling','quantity',1,'rate',p_sample_cents::numeric/100,'tax_percentage',tax));end if;
 if p_shipping_cents>0 then items:=items||jsonb_build_array(jsonb_build_object('role','shipping','item_name','Shipping','quantity',1,'rate',p_shipping_cents::numeric/100,'tax_percentage',tax));end if;
 select sum(round((x->>'quantity')::numeric*(x->>'rate')::numeric,2)+round(round((x->>'quantity')::numeric*(x->>'rate')::numeric,2)*tax/100,2)) into total from jsonb_array_elements(items) x;
 res:=public.save_opps_quote_with_items(t,null,jsonb_build_object('customer_id',c.id,'customer_name',c.name,'customer_email',c.email,'currency_code','ZAR','valid_until',p_valid_until,'reference_number','BRANDS-MFG-'||r.id::text,'terms',btrim(p_terms),'total',total),items,null,null,false);
 if res->>'status'<>'draft' or (res->>'quote_id') is null then raise exception 'Draft quote creation failed';end if;
 insert into brands_private.manufacturing_quote_links(request_id,quote_id,initial_revision_id) values(r.id,(res->>'quote_id')::uuid,(res->>'current_revision_id')::uuid);
 return jsonb_build_object('quote_id',res->'quote_id','quote_number',res->'quote_number','status','draft','existing',false);
end $$;
create function public.admin_get_brands_manufacturing_quote(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare result jsonb;
begin
 perform brands_private.require_preparation_reviewer();
 if public.current_user_app_role() is null or public.current_user_app_role() not in ('admin','finance_admin','finance','manager') then raise exception 'Finance quotation access required' using errcode='42501';end if;
 select jsonb_build_object('quote_id',q.id,'quote_number',q.quote_number,'status',q.status,'total',q.total,'currency',q.currency_code)
 into result from brands_private.manufacturing_quote_links l join brands_private.manufacturing_requests r on r.id=l.request_id join public.clients c on c.id=r.client_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' join public.opps_quotes q on q.id=l.quote_id and q.tenant_id=t.id and q.customer_id=c.id where r.id=p_request_id and public.can_access_tenant(t.id);
 return result;
end $$;
revoke all on function public.admin_create_brands_manufacturing_quote(uuid,timestamptz,integer,integer,integer,integer,integer,date,text),public.admin_get_brands_manufacturing_quote(uuid) from public,anon,authenticated;
grant execute on function public.admin_create_brands_manufacturing_quote(uuid,timestamptz,integer,integer,integer,integer,integer,date,text),public.admin_get_brands_manufacturing_quote(uuid) to authenticated;
