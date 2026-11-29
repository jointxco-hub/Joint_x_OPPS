-- BRANDS-21A: read-only Joint X staff dashboard, not merchant administration authority.
create function public.admin_get_brands_founding_overview()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare result jsonb;
begin
 -- Deliberately narrower than is_opps_staff(): excludes external OPPS workspace staff.
 if auth.uid() is null or not exists(
 select 1 from auth.users a join public.users u on u.auth_user_id=a.id
 join public.tenant_memberships m on m.auth_user_id=a.id and m.status='active'
 join public.tenants t on t.id=m.tenant_id and t.slug='joint-x' and t.status='active'
 where a.id=auth.uid() and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and u.is_active is true
 ) then raise exception 'Joint X staff access required' using errcode='42501'; end if;
 with rows as (
 select r.id,r.slug,r.plan_code,r.price_cents,r.status,r.source,r.created_at,r.expires_at,
 d.brand_name,d.revision,d.client_id is not null as saved_draft,
 coalesce(jsonb_array_length(d.products),0) as draft_product_count,
 l.tenant_id is not null as tenant_linked,t.status as tenant_status,
 a.environment as payment_environment,a.status as payment_status,
 case when a.status='paid' and a.environment='live' and a.paid_at is not null and a.amount_cents=r.price_cents and exists(
 select 1 from brands_private.founding_payment_notifications n where n.reservation_id=r.id and n.reference=a.reference and n.provider_payment_id=a.provider_payment_id and n.environment='live' and n.payment_status='COMPLETE' and n.amount_cents=a.amount_cents and n.outcome in ('reserved','replayed')
 ) then true else false end as reconciled_live,
 (r.status in ('payment_pending','reserved','active') or (r.status='held' and r.expires_at>now())) as occupies_slot
 from brands_private.founding_reservations r
 join public.clients c on c.id=r.client_id
 join public.tenants jt on jt.id=c.tenant_id and jt.slug='joint-x'
 left join brands_private.workspace_drafts d on d.client_id=r.client_id
 left join brands_private.merchant_tenant_links l on l.reservation_id=r.id
 left join public.tenants t on t.id=l.tenant_id
 left join brands_private.founding_payment_attempts a on a.reservation_id=r.id
 ), plans as (
 select p.code,p.price_cents,p.capacity,p.product_limit,
 count(r.id) filter(where r.occupies_slot) as occupied,
 count(r.id) filter(where r.occupies_slot and r.reconciled_live and r.status in ('reserved','active')) as live_paid
 from brands_private.founding_plans p left join rows r on r.plan_code=p.code group by p.code,p.price_cents,p.capacity,p.product_limit
 )
 select jsonb_build_object('plans',(select jsonb_agg(jsonb_build_object('code',code,'price_cents',price_cents,'capacity',capacity,'product_limit',product_limit,'occupied',occupied,'remaining',greatest(0,capacity-occupied),'live_paid',live_paid) order by price_cents) from plans),
 'capacity_monthly_projection_cents',(select coalesce(sum(price_cents::bigint*capacity),0) from plans),
 'live_paid_reservations',(select count(*) from rows where reconciled_live and status in ('reserved','active')),
 'active_reservations',(select count(*) from rows where status='active'),
 'reconciled_initial_payment_cents',(select coalesce(sum(price_cents),0) from rows where reconciled_live and status in ('reserved','active')),
 'reservation_count',(select count(*) from rows),
 'gates',(select jsonb_build_object('holds_enabled',holds_enabled,'payments_enabled',payments_enabled) from brands_private.founding_gate where singleton),
 'reservations',(select coalesce(jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id),'[]'::jsonb) from (select id,slug,plan_code,status,source,created_at,expires_at,brand_name,revision,saved_draft,draft_product_count,tenant_linked,tenant_status,payment_environment,payment_status,reconciled_live from rows order by created_at desc,id limit 250) q)
 ) into result;
 return result;
end $$;
revoke all on function public.admin_get_brands_founding_overview() from public,anon,authenticated;
grant execute on function public.admin_get_brands_founding_overview() to authenticated;
