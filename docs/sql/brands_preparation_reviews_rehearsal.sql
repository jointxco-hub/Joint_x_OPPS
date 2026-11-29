begin;
-- BRANDS-22D1: explicit merchant submission and feedback; never launch authority.
create table brands_private.preparation_reviews(
 id uuid primary key default gen_random_uuid(), client_id uuid not null references public.clients(id) on delete restrict,
 draft_revision integer not null check(draft_revision>0), snapshot jsonb not null,
 status text not null default 'submitted' check(status in ('submitted','changes_requested','reviewed')),
 feedback text check(char_length(feedback)<=1500), reviewer_auth_id uuid references auth.users(id) on delete set null,
 submitted_at timestamptz not null default now(), reviewed_at timestamptz, unique(client_id,draft_revision));
create unique index brands_one_pending_review on brands_private.preparation_reviews(client_id) where status='submitted';
alter table brands_private.preparation_reviews enable row level security;
revoke all on brands_private.preparation_reviews from public,anon,authenticated,service_role;
create function brands_private.require_preparation_reviewer()
returns void language plpgsql stable security invoker set search_path=pg_catalog as $$
begin
 if auth.uid() is null or not exists(
 select 1 from auth.users a join public.users u on u.auth_user_id=a.id and u.is_active is true
 join public.tenant_memberships m on m.auth_user_id=a.id and m.status='active' and m.tenant_role in ('owner','admin','manager')
 join public.tenants t on t.id=m.tenant_id and t.slug='joint-x' and t.status='active'
 where a.id=auth.uid() and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false)
 ) then raise exception 'Joint X review access required' using errcode='42501';end if;
end $$;
revoke all on function brands_private.require_preparation_reviewer() from public,anon,authenticated,service_role;
create function public.get_my_brands_preparation_review()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare c uuid; result jsonb;
begin
 c:=brands_private.verified_workspace_client();
 select jsonb_build_object('id',r.id,'revision',r.draft_revision,'status',r.status,'feedback',r.feedback,'submitted_at',r.submitted_at,'reviewed_at',r.reviewed_at,'current_revision',d.revision)
 into result from brands_private.preparation_reviews r left join brands_private.workspace_drafts d on d.client_id=c where r.client_id=c order by r.draft_revision desc limit 1;
 return result;
end $$;
create function public.submit_my_brands_preparation_review(p_revision integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare c uuid; d brands_private.workspace_drafts; old brands_private.preparation_reviews;
begin
 c:=brands_private.verified_workspace_client();
 select * into d from brands_private.workspace_drafts where client_id=c for update;
 if not found or d.revision is distinct from p_revision then raise exception 'Save or reload the current draft' using errcode='40001';end if;
 if btrim(d.brand_name)='' or btrim(d.description)='' or d.production_preference='undecided' or jsonb_array_length(d.products)=0 then raise exception 'Complete brand profile and one product' using errcode='22023';end if;
 select * into old from brands_private.preparation_reviews where client_id=c and draft_revision=p_revision;
 if found then return public.get_my_brands_preparation_review();end if;
 if exists(select 1 from brands_private.preparation_reviews where client_id=c and status='submitted') then raise exception 'Existing review pending' using errcode='22023';end if;
 if (select count(*) from brands_private.preparation_reviews where client_id=c)>=20 then raise exception 'Review limit reached; contact Joint X' using errcode='22023';end if;
 insert into brands_private.preparation_reviews(client_id,draft_revision,snapshot) values(c,p_revision,jsonb_build_object('brand_name',d.brand_name,'description',d.description,'plan',d.preview_plan,'production',d.production_preference,'products',d.products,'product_details',d.product_details,'appearance',d.appearance,'palette',d.palette));
 return public.get_my_brands_preparation_review();
end $$;
create function public.admin_list_brands_preparation_reviews()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare result jsonb;
begin
 perform brands_private.require_preparation_reviewer();
 select coalesce(jsonb_agg(to_jsonb(q) order by (q.status='submitted') desc,q.submitted_at desc,q.id),'[]'::jsonb) into result
 from (select r.id,r.draft_revision as revision,r.status,r.snapshot,r.feedback,r.submitted_at,r.reviewed_at,d.revision as current_revision
 from brands_private.preparation_reviews r join public.clients c on c.id=r.client_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active'
 left join brands_private.workspace_drafts d on d.client_id=c.id order by (r.status='submitted') desc,r.submitted_at desc,r.id limit 100) q;
 return result;
end $$;
create function public.admin_finish_brands_preparation_review(p_id uuid,p_status text,p_feedback text)
returns void language plpgsql security definer set search_path=pg_catalog as $$
begin
 perform brands_private.require_preparation_reviewer();
 if p_status is null or p_status not in ('changes_requested','reviewed') or p_feedback is null or char_length(btrim(p_feedback)) not between 1 and 1500 then raise exception 'Feedback required' using errcode='22023';end if;
 update brands_private.preparation_reviews r set status=p_status,feedback=btrim(p_feedback),reviewer_auth_id=auth.uid(),reviewed_at=now()
 where r.id=p_id and r.status='submitted' and exists(select 1 from public.clients c join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' where c.id=r.client_id);
 if not found then raise exception 'Review unavailable or already completed' using errcode='40001';end if;
end $$;
revoke all on function public.get_my_brands_preparation_review(),public.submit_my_brands_preparation_review(integer),public.admin_list_brands_preparation_reviews(),public.admin_finish_brands_preparation_review(uuid,text,text) from public,anon,authenticated;
grant execute on function public.get_my_brands_preparation_review(),public.submit_my_brands_preparation_review(integer),public.admin_list_brands_preparation_reviews(),public.admin_finish_brands_preparation_review(uuid,text,text) to authenticated;

do $fixture$
declare u uuid; u2 uuid; staff uuid;
begin
 select a.id into staff from auth.users a join public.users u on u.auth_user_id=a.id and u.is_active is true join public.tenant_memberships m on m.auth_user_id=a.id and m.status='active' and m.tenant_role in ('owner','admin','manager') join public.tenants t on t.id=m.tenant_id and t.slug='joint-x' and t.status='active' where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) limit 1;
 select cl.xlab_auth_user_id into u from public.clients cl join public.tenants t on t.id=cl.tenant_id and t.slug='joint-x' join auth.users a on a.id=cl.xlab_auth_user_id where cl.portal_enabled and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and not exists(select 1 from public.users x where x.auth_user_id=a.id and x.is_active is true) and not exists(select 1 from brands_private.workspace_drafts d where d.client_id=cl.id) limit 1;
 select cl.xlab_auth_user_id into u2 from public.clients cl join public.tenants t on t.id=cl.tenant_id and t.slug='joint-x' join auth.users a on a.id=cl.xlab_auth_user_id where cl.portal_enabled and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and cl.xlab_auth_user_id<>u limit 1;
 if u is null or u2 is null or staff is null then raise exception 'fixtures';end if;
 perform set_config('brands.fixture.u',u::text,true);perform set_config('brands.fixture.u2',u2::text,true);perform set_config('brands.fixture.staff',staff::text,true);perform set_config('request.jwt.claim.sub',u::text,true);
end $fixture$;
set local role authenticated;
do $merchant$
declare d jsonb; rid uuid; products jsonb:='[{"id":"p1","name":"Review tee","cents":29900}]';
begin
 perform public.save_my_brands_workspace_draft(0,'Review fixture','Story','launch','independent','lilac',products);
 d:=public.submit_my_brands_preparation_review(1);rid:=(d->>'id')::uuid;
 if rid is null or d->>'status'<>'submitted' or public.submit_my_brands_preparation_review(1)->>'id'<>rid::text then raise exception 'submit or replay';end if;
 begin perform public.admin_list_brands_preparation_reviews();raise exception 'merchant list access';exception when insufficient_privilege then null;end;
 begin perform public.admin_finish_brands_preparation_review(rid,'reviewed','test');raise exception 'merchant review access';exception when insufficient_privilege then null;end;
 perform public.save_my_brands_workspace_draft(1,'Changed fixture','Story','launch','independent','lilac',products);
 begin perform public.submit_my_brands_preparation_review(2);raise exception 'pending bypass';exception when invalid_parameter_value then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.fixture.u2'),true);
 if public.get_my_brands_preparation_review() is not null then raise exception 'foreign review';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.fixture.staff'),true);
 d:=public.admin_list_brands_preparation_reviews();
 if not exists(select 1 from jsonb_array_elements(d) x where x->>'id'=rid::text and x->'snapshot'->>'brand_name'='Review fixture' and (x->>'current_revision')::int=2 and not (x->'snapshot' ? 'media_refs')) then raise exception 'snapshot mismatch';end if;
 perform public.admin_finish_brands_preparation_review(rid,'changes_requested','Please revise');
 begin perform public.admin_finish_brands_preparation_review(rid,'reviewed','test');raise exception 'overwrite accepted';exception when serialization_failure then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.fixture.u'),true);
 d:=public.get_my_brands_preparation_review();
 if d->>'feedback'<>'Please revise' or d->>'status'<>'changes_requested' then raise exception 'feedback';end if;
 if public.submit_my_brands_preparation_review(2)->>'status'<>'submitted' then raise exception 'resubmit';end if;
end $merchant$;
reset role;
set local role anon;
do $anon$ begin
 begin perform public.get_my_brands_preparation_review();raise exception 'anon read';exception when insufficient_privilege then null;end;
 begin perform public.admin_list_brands_preparation_reviews();raise exception 'anon list';exception when insufficient_privilege then null;end;
end $anon$;
reset role;
select 'PASS: explicit submission, idempotency, immutable snapshot, private media excluded, staff-only feedback, cross-customer isolation, resubmission and anonymous denial' as result;rollback;