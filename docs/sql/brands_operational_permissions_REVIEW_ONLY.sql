-- REVIEW ONLY: explicit per-member pilot capability overlay; does not change canonical workspace roles.
create table brands_private.rehearsal_action_grants(
 tenant_id uuid not null references public.tenants(id),actor_id uuid not null references auth.users(id),
 capability text not null check(capability in ('activate','purchase.draft','purchase.approve','purchase.confirm','receive','allocate','release','pick','inspect','pack','dispatch','collect','delivery')),
 primary key(tenant_id,actor_id,capability)
);
alter table brands_private.rehearsal_action_grants enable row level security;
revoke all on brands_private.rehearsal_action_grants from public,anon,authenticated,service_role;
create function brands_private.rehearsal_require_action(p_request_id uuid,p_action text)
returns void language plpgsql security definer set search_path=pg_catalog as $$
begin
 if auth.uid() is null or p_action is null or not exists(
 select 1 from brands_private.manufacturing_requests r join public.clients c on c.id=r.client_id
 join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active'
 join brands_private.rehearsal_action_grants g on g.tenant_id=t.id and g.actor_id=auth.uid() and g.capability=p_action
 join auth.users a on a.id=g.actor_id and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false)
 join public.users u on u.auth_user_id=a.id and u.is_active is true
 join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t.id and m.status='active'
 join public.tenant_access_roles ar on ar.tenant_id=t.id and ar.role_key=m.tenant_role and ar.is_active
 where r.id=p_request_id
 ) then raise exception 'Explicit manufacturing action authority required' using errcode='42501';end if;
end $$;
revoke all on function brands_private.rehearsal_require_action(uuid,text) from public,anon,authenticated,service_role;
-- Patch review-only RPCs, not existing live OPPS permission helpers.
-- For delegated operations the exact action gate replaces coarse admin/manager checks.
-- For financial actions retain the original inner checks; no finance authority expansion.
create function brands_private.rehearsal_patch_action(p_fn regprocedure,p_action text,p_delegate boolean)
returns void language plpgsql set search_path=pg_catalog as $$
declare d text;n text; anchor text; replacement text;
begin
 d:=pg_get_functiondef(p_fn);
 if p_action='manifest' then
  n:=replace(d,$old$ perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Quality authority required' using errcode='42501';end if;$old$,'');
  n:=replace(n,$old$ and m.tenant_role in ('owner','admin','manager')$old$,'');
 elsif p_action in ('inspect','pack','fulfil') then
  anchor:=case when p_action='fulfil' then ' v_manifest:=brands_private.rehearsal_quality_manifest(p_request_id,p_order_id);' else ' manifest:=brands_private.rehearsal_quality_manifest(p_request_id,p_order_id);' end;
  replacement:=case when p_action='fulfil' then $x$ perform brands_private.rehearsal_require_action(p_request_id,case p_kind when 'collection' then 'collect' when 'dispatch' then 'dispatch' when 'delivery' then 'delivery' else 'invalid' end);$x$ else format(' perform brands_private.rehearsal_require_action(p_request_id,%L);',p_action) end;
  n:=replace(d,anchor,replacement||chr(10)||anchor);
 else
  anchor:=' perform brands_private.require_preparation_reviewer();';
  n:=replace(d,anchor,format(' perform brands_private.rehearsal_require_action(p_request_id,%L);',p_action)||case when p_delegate then '' else chr(10)||anchor end);
  if p_delegate then
   n:=regexp_replace(n,$re$ if coalesce\(public\.current_user_app_role\(\),''\) not in \('admin','manager'\) then raise exception '[^']+' using errcode='42501';end if;$re$,'');
   n:=replace(n,$old$ and m.tenant_role in ('owner','admin','manager')$old$,'');
   if position('current_user_app_role()' in n)>0 or position('require_preparation_reviewer()' in n)>0 then raise exception 'Delegation patch anchor changed %',p_fn;end if;
  end if;
 end if;
 if n=d or (p_action<>'manifest' and position('rehearsal_require_action' in n)=0) or (p_action='manifest' and position('require_preparation_reviewer()' in n)>0) then raise exception 'Action patch anchor changed %',p_fn;end if;
 execute n;
end $$;
revoke all on function brands_private.rehearsal_patch_action(regprocedure,text,boolean) from public,anon,authenticated,service_role;

select brands_private.rehearsal_patch_action('public.rehearse_brands_controlled_activation(uuid,uuid)'::regprocedure,'activate',false);
select brands_private.rehearsal_patch_action('public.rehearse_brands_draft_purchase(uuid,uuid,uuid,jsonb,text)'::regprocedure,'purchase.draft',false);
select brands_private.rehearsal_patch_action('public.rehearse_brands_approve_purchase(uuid,uuid,uuid,numeric,text,text)'::regprocedure,'purchase.approve',false);
select brands_private.rehearsal_patch_action('public.rehearse_brands_confirm_supplier_order(uuid,uuid,uuid,numeric,text,text,date,text)'::regprocedure,'purchase.confirm',false);
select brands_private.rehearsal_patch_action('public.rehearse_brands_receive_goods(uuid,uuid,uuid,text,text,text,jsonb)'::regprocedure,'receive',true);
select brands_private.rehearsal_patch_action('public.rehearse_brands_allocate_received_stock(uuid,uuid,uuid)'::regprocedure,'allocate',false);
select brands_private.rehearsal_patch_action('public.rehearse_brands_release_production(uuid,uuid,uuid,uuid,text)'::regprocedure,'release',false);
select brands_private.rehearsal_patch_action('public.rehearse_brands_pick_stock(uuid,uuid,uuid,text,numeric,text)'::regprocedure,'pick',true);
select brands_private.rehearsal_patch_action('brands_private.rehearsal_quality_manifest(uuid,uuid)'::regprocedure,'manifest',true);
select brands_private.rehearsal_patch_action('public.rehearse_brands_inspect_quality(uuid,uuid,text,text,jsonb)'::regprocedure,'inspect',true);
select brands_private.rehearsal_patch_action('public.rehearse_brands_pack_ready(uuid,uuid,text,text,integer,jsonb)'::regprocedure,'pack',true);
select brands_private.rehearsal_patch_action('public.rehearse_brands_fulfil_order(uuid,uuid,text,text,text,text,text,text,text)'::regprocedure,'fulfil',true);
-- No default grants. Provision explicitly after review. Production release currently reuses allocation replay, so it also requires allocation capability until validation is extracted.
