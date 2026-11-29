-- BRANDS-22D3D3A: revisioned manufacturing scope and structured quantities.
-- Staff preparation only: no stock reservation, quote mutation, or release.
create table brands_private.manufacturing_configurations(
 request_id uuid not null references brands_private.manufacturing_requests(id) on delete restrict,
 revision integer not null check(revision>0),
 scope text not null check(scope in ('blank_only','garment_and_print','print_only','garment_and_embroidery','embroidery_only','custom','saved_configuration')),
 quantities jsonb not null check(jsonb_typeof(quantities)='array'),
 notes text not null check(char_length(notes)<=1500),
 created_by uuid references auth.users(id) on delete set null,
 created_at timestamptz not null default now(),
 primary key(request_id,revision)
);
alter table brands_private.manufacturing_configurations enable row level security;
revoke all on brands_private.manufacturing_configurations from public,anon,authenticated,service_role;
create function public.admin_get_brands_manufacturing_configuration(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; d brands_private.manufacturing_configurations;
begin
 perform brands_private.require_preparation_reviewer();
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients c on c.id=mr.client_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' where mr.id=p_request_id and public.can_access_tenant(t.id);
 if not found then raise exception 'Enquiry unavailable' using errcode='42501';end if;
 select * into d from brands_private.manufacturing_configurations where request_id=r.id order by revision desc limit 1;
 return jsonb_build_object('revision',coalesce(d.revision,0),'scope',d.scope,'quantities',coalesce(d.quantities,'[]'::jsonb),'notes',coalesce(d.notes,''),'request_quantity',r.quantity,'locked',r.status<>'reviewing' or exists(select 1 from brands_private.manufacturing_quote_links where request_id=r.id),'inventory_resolved',false,'release_enabled',false);
end $$;
create function public.admin_save_brands_manufacturing_configuration(p_request_id uuid,p_expected_revision integer,p_scope text,p_quantities jsonb,p_notes text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare r brands_private.manufacturing_requests; e jsonb; clean jsonb:='[]'; n integer; total integer:=0; sz text; col text; t uuid;
begin
 perform brands_private.require_preparation_reviewer();
 select mr.* into r from brands_private.manufacturing_requests mr join public.clients c on c.id=mr.client_id join public.tenants jt on jt.id=c.tenant_id and jt.slug='joint-x' and jt.status='active' where mr.id=p_request_id and public.can_access_tenant(jt.id) for update of mr;
 if not found then raise exception 'Enquiry unavailable' using errcode='42501';end if;
 select tenant_id into t from public.clients where id=r.client_id;
 if r.status<>'reviewing' or exists(select 1 from brands_private.manufacturing_quote_links where request_id=r.id) then raise exception 'Configuration locked; prepare before quotation' using errcode='40001';end if;
 select coalesce(max(revision),0) into n from brands_private.manufacturing_configurations where request_id=r.id;
 if n is distinct from p_expected_revision then raise exception 'Configuration changed; reload' using errcode='40001';end if;
 if n>=50 or p_scope is null or p_scope not in ('blank_only','garment_and_print','print_only','garment_and_embroidery','embroidery_only','custom','saved_configuration') or p_notes is null or char_length(p_notes)>1500 or p_quantities is null or jsonb_typeof(p_quantities)<>'array' or octet_length(p_quantities::text)>20000 then raise exception 'Invalid configuration' using errcode='22023';end if;
 if jsonb_array_length(p_quantities) not between 1 and 100 then raise exception 'Enter 1 to 100 size/colour rows' using errcode='22023';end if;
 if p_scope='saved_configuration' and r.source_kind<>'saved' then raise exception 'Saved product source required' using errcode='22023';end if;
 if r.source_kind='custom' and p_scope<>'custom' then raise exception 'Custom source requires custom scope' using errcode='22023';end if;
 if r.source_kind='saved' and p_scope not in ('saved_configuration','blank_only') then raise exception 'Preserve saved configuration or validate blank-only scope' using errcode='22023';end if;
 if p_scope='blank_only' then
 if r.source_kind='catalogue' then
 if jsonb_array_length(coalesce(r.snapshot->'manufacturing'->'printIds','[]'))<>0 or jsonb_array_length(coalesce(r.snapshot->'manufacturing'->'addonIds','[]'))<>0 or not exists(select 1 from public.xlab_products where id=r.source_ref and is_active and show_in_xlab_shop and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz) then raise exception 'Current undecorated catalogue source required' using errcode='22023';end if;
 elsif r.source_kind='saved' then
 if not exists(select 1 from public.client_products where id=r.source_ref and client_id=r.client_id and tenant_id=t and visible_in_account and status in ('client_approved','ready_to_order','active') and revision=(r.snapshot->>'saved_product_revision')::integer and updated_at=(r.snapshot->'request_selection'->>'source_updated_at')::timestamptz and required_artwork_placements='{}'::text[]) or not exists(select 1 from public.product_components where client_product_id=r.source_ref and tenant_id=t and is_active and component_type='blank_garment') or exists(select 1 from public.product_components where client_product_id=r.source_ref and tenant_id=t and is_active and component_type not in ('blank_garment','setup_fee')) then raise exception 'Saved product not confirmed blank-only' using errcode='22023';end if;
 else raise exception 'Blank-only requires verified catalogue or saved source' using errcode='22023';end if;
 end if;
 if p_scope<>'blank_only' and char_length(btrim(p_notes))<10 then raise exception 'Describe production requirements' using errcode='22023';end if;
 for e in select value from jsonb_array_elements(p_quantities) loop
 if jsonb_typeof(e)<>'object' or (e-array['size','colour','quantity'])<>'{}'::jsonb or jsonb_typeof(e->'size') is distinct from 'string' or jsonb_typeof(e->'colour') is distinct from 'string' or jsonb_typeof(e->'quantity') is distinct from 'number' or (e->>'quantity') !~ '^[1-9][0-9]{0,4}$' then raise exception 'Invalid size/colour row' using errcode='22023';end if;
 sz:=btrim(e->>'size');col:=btrim(e->>'colour');
 if char_length(sz) not between 1 and 60 or char_length(col) not between 1 and 60 or (e->>'quantity')::int>10000 or exists(select 1 from jsonb_array_elements(clean) x where lower(x->>'size')=lower(sz) and lower(x->>'colour')=lower(col)) then raise exception 'Invalid or duplicate size/colour' using errcode='22023';end if;
 total:=total+(e->>'quantity')::int;
 clean:=clean||jsonb_build_array(jsonb_build_object('size',sz,'colour',col,'quantity',(e->>'quantity')::int));
 end loop;
 if total<>r.quantity then raise exception 'Size/colour quantities must equal enquiry quantity' using errcode='22023';end if;
 insert into brands_private.manufacturing_configurations(request_id,revision,scope,quantities,notes,created_by) values(r.id,n+1,p_scope,clean,btrim(p_notes),auth.uid());
 return public.admin_get_brands_manufacturing_configuration(r.id);
end $$;
revoke all on function public.admin_get_brands_manufacturing_configuration(uuid),public.admin_save_brands_manufacturing_configuration(uuid,integer,text,jsonb,text) from public,anon,authenticated;
grant execute on function public.admin_get_brands_manufacturing_configuration(uuid),public.admin_save_brands_manufacturing_configuration(uuid,integer,text,jsonb,text) to authenticated;
