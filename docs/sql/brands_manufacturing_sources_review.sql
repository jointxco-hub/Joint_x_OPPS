-- BRANDS-22D2B direct manufacturing sources; no commercial writes.
alter table brands_private.manufacturing_requests alter column draft_revision drop not null;
alter table brands_private.manufacturing_requests add column source_kind text not null default 'brand_draft', add column source_ref uuid;
alter table brands_private.manufacturing_requests add constraint brands_manufacturing_source_check check (
 (source_kind='brand_draft' and draft_revision is not null and source_ref is null) or
 (source_kind in ('catalogue','saved') and draft_revision is null and source_ref is not null) or
 (source_kind='custom' and draft_revision is null and source_ref is null));
create function public.get_my_brands_manufacturing_sources()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare c uuid; t uuid;
begin
 c:=brands_private.verified_workspace_client();select tenant_id into t from public.clients where id=c;
 return jsonb_build_object(
 'catalogue',coalesce((select jsonb_agg(to_jsonb(q) order by q.name,q.id) from (select id,name,category,gsm,fit,material,available_sizes,available_colors,unavailable_sizes,unavailable_colors,updated_at from public.xlab_products where is_active is true and show_in_xlab_shop is true order by name,id limit 500) q),'[]'::jsonb),
 'saved',coalesce((select jsonb_agg(to_jsonb(q) order by q.client_facing_name,q.id) from (select id,client_facing_name,status,available_variants,garment_material,garment_gsm,garment_color,print_method,placement,updated_at from public.client_products where client_id=c and tenant_id=t and visible_in_account and status in ('ready_for_client_review','client_changes_requested','client_approved','ready_to_order','active') order by client_facing_name,id limit 200) q),'[]'::jsonb),
 'prints',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name,id) from public.xlab_print_options where is_active is true),'[]'::jsonb),
 'addons',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name,id) from public.xlab_addons where is_active is true),'[]'::jsonb));
end $$;
create function public.submit_my_brands_direct_manufacturing_request(p_kind text,p_source_ref uuid,p_source_updated_at timestamptz,p_request_key uuid,p_quantity integer,p_deadline date,p_name text,p_notes text,p_print_ids uuid[],p_addon_ids uuid[])
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare c uuid; t uuid; prior brands_private.manufacturing_requests; cp public.client_products; cat public.xlab_products; snap jsonb; rid uuid; req jsonb; bn text;
begin
 c:=brands_private.verified_workspace_client();select tenant_id into t from public.clients where id=c;
 if p_kind is null or p_kind not in ('catalogue','saved','custom') or p_request_key is null or p_quantity is null or p_quantity not between 1 and 10000 or p_name is null or char_length(p_name)>100 or p_notes is null or char_length(p_notes)>1000 or (p_deadline is not null and (p_deadline<current_date or p_deadline>current_date+730)) or p_print_ids is null or p_addon_ids is null or cardinality(p_print_ids)>30 or cardinality(p_addon_ids)>30 then raise exception 'Invalid enquiry' using errcode='22023';end if;
 if (p_kind='custom' and (p_source_ref is not null or p_source_updated_at is not null or char_length(btrim(p_name))=0 or char_length(btrim(p_notes))<10)) or (p_kind<>'custom' and (p_source_ref is null or p_source_updated_at is null or btrim(p_name)<>'')) or (p_kind<>'catalogue' and (cardinality(p_print_ids)>0 or cardinality(p_addon_ids)>0)) then raise exception 'Invalid source selection' using errcode='22023';end if;
 req:=jsonb_build_object('source_updated_at',p_source_updated_at,'name',btrim(p_name),'print_ids',to_jsonb(p_print_ids),'addon_ids',to_jsonb(p_addon_ids));
 perform pg_advisory_xact_lock(hashtextextended('brands_manufacturing:'||c::text,0));
 select * into prior from brands_private.manufacturing_requests where client_id=c and request_key=p_request_key;
 if found then
 if prior.source_kind is distinct from p_kind or prior.source_ref is distinct from p_source_ref or prior.quantity is distinct from p_quantity or prior.deadline is distinct from p_deadline or prior.notes is distinct from btrim(p_notes) or prior.snapshot->'request_selection' is distinct from req then raise exception 'Request key already used' using errcode='22023';end if;
 return jsonb_build_object('id',prior.id,'status',prior.status);end if;
 select brand_name into bn from brands_private.workspace_drafts where client_id=c;
 if p_kind='saved' then
 select * into cp from public.client_products where id=p_source_ref and client_id=c and tenant_id=t and visible_in_account and status in ('ready_for_client_review','client_changes_requested','client_approved','ready_to_order','active') for share;
 if not found then raise exception 'Saved product unavailable' using errcode='42501';end if;
 if cp.updated_at is distinct from p_source_updated_at then raise exception 'Reload product' using errcode='40001';end if;
 snap:=jsonb_build_object('product_name',cp.client_facing_name,'saved_product_id',cp.id,'saved_product_revision',cp.revision,'saved_product_status',cp.status,'available_variants',cp.available_variants,'manufacturing',jsonb_build_object('garmentMaterial',cp.garment_material,'garmentGsm',cp.garment_gsm,'garmentColor',cp.garment_color,'printMethod',cp.print_method,'placement',cp.placement,'printSize',cp.print_size,'printLocations',cp.print_locations));
 elsif p_kind='catalogue' then
 select * into cat from public.xlab_products where id=p_source_ref and is_active is true and show_in_xlab_shop is true for share;
 if not found then raise exception 'Catalogue product unavailable' using errcode='22023';end if;
 if cat.updated_at is distinct from p_source_updated_at then raise exception 'Reload catalogue' using errcode='40001';end if;
 if exists(select 1 from unnest(p_print_ids) x where not exists(select 1 from public.xlab_print_options o where o.id=x and o.is_active is true)) or exists(select 1 from unnest(p_addon_ids) x where not exists(select 1 from public.xlab_addons o where o.id=x and o.is_active is true)) then raise exception 'Catalogue option unavailable' using errcode='22023';end if;
 snap:=jsonb_build_object('product_name',cat.name,'available_sizes',cat.available_sizes,'available_colors',cat.available_colors,'unavailable_sizes',cat.unavailable_sizes,'unavailable_colors',cat.unavailable_colors,'manufacturing',jsonb_build_object('blankId',cat.id,'garmentMaterial',cat.material,'garmentGsm',cat.gsm,'fit',cat.fit,'printIds',p_print_ids,'addonIds',p_addon_ids,'printNames',coalesce((select jsonb_agg(name order by name) from public.xlab_print_options where id=any(p_print_ids)),'[]'::jsonb),'addonNames',coalesce((select jsonb_agg(name order by name) from public.xlab_addons where id=any(p_addon_ids)),'[]'::jsonb)));
 else snap:=jsonb_build_object('product_name',btrim(p_name),'manufacturing',jsonb_build_object('notes',btrim(p_notes)));end if;
 if (select count(*) from brands_private.manufacturing_requests where client_id=c and status<>'closed')>=10 or (select count(*) from brands_private.manufacturing_requests where client_id=c and created_at>now()-interval '24 hours')>=20 then raise exception 'Enquiry limit reached' using errcode='22023';end if;
 insert into brands_private.manufacturing_requests(client_id,draft_revision,product_key,request_key,quantity,deadline,notes,snapshot,source_kind,source_ref)
 values(c,null,coalesce(p_source_ref::text,'custom'),p_request_key,p_quantity,p_deadline,btrim(p_notes),snap||jsonb_build_object('brand_name',bn,'source_kind',p_kind,'request_selection',req),p_kind,p_source_ref) returning id into rid;
 return jsonb_build_object('id',rid,'status','new');
end $$;
revoke all on function public.get_my_brands_manufacturing_sources(),public.submit_my_brands_direct_manufacturing_request(text,uuid,timestamptz,uuid,integer,date,text,text,uuid[],uuid[]) from public,anon,authenticated;
grant execute on function public.get_my_brands_manufacturing_sources(),public.submit_my_brands_direct_manufacturing_request(text,uuid,timestamptz,uuid,integer,date,text,text,uuid[],uuid[]) to authenticated;
