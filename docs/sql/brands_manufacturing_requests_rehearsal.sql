begin;
-- BRANDS-22D2A: manufacturing enquiry intake. No quote, invoice or order writes.
create table brands_private.manufacturing_requests(
 id uuid primary key default gen_random_uuid(),
 client_id uuid not null references public.clients(id) on delete restrict,
 draft_revision integer not null check(draft_revision>0),
 product_key text not null,
 request_key uuid not null,
 quantity integer not null check(quantity between 1 and 10000),
 deadline date,
 notes text not null check(char_length(notes)<=1000),
 snapshot jsonb not null,
 status text not null default 'new' check(status in ('new','reviewing','needs_information','closed')),
 feedback text check(char_length(feedback)<=1500),
 updated_by uuid references auth.users(id) on delete set null,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 unique(client_id,request_key)
);
create index brands_manufacturing_client_idx on brands_private.manufacturing_requests(client_id,created_at desc);
alter table brands_private.manufacturing_requests enable row level security;
revoke all on brands_private.manufacturing_requests from public,anon,authenticated,service_role;
create function public.submit_my_brands_manufacturing_request(p_revision integer,p_product_key text,p_request_key uuid,p_quantity integer,p_deadline date,p_notes text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare c uuid; d brands_private.workspace_drafts; prod jsonb; detail jsonb; prior brands_private.manufacturing_requests; result_id uuid;
begin
 c:=brands_private.verified_workspace_client();
 if p_request_key is null or p_product_key is null or p_product_key !~ '^[a-zA-Z0-9_-]{1,64}$' or p_quantity is null or p_quantity not between 1 and 10000 or p_notes is null or char_length(p_notes)>1000 or (p_deadline is not null and (p_deadline<current_date or p_deadline>current_date+730)) then raise exception 'Invalid manufacturing enquiry' using errcode='22023';end if;
 perform pg_advisory_xact_lock(hashtextextended('brands_manufacturing:'||c::text,0));
 select * into prior from brands_private.manufacturing_requests where client_id=c and request_key=p_request_key;
 if found then
 if prior.draft_revision is distinct from p_revision or prior.product_key is distinct from p_product_key or prior.quantity is distinct from p_quantity or prior.deadline is distinct from p_deadline or prior.notes is distinct from btrim(p_notes) then raise exception 'Request key already used' using errcode='22023';end if;
 return jsonb_build_object('id',prior.id,'status',prior.status);
 end if;
 select * into d from brands_private.workspace_drafts where client_id=c for update;
 if not found or d.revision is distinct from p_revision then raise exception 'Save or reload current draft' using errcode='40001';end if;
 select value into prod from jsonb_array_elements(d.products) where value->>'id'=p_product_key;
 detail:=d.product_details->p_product_key;
 if prod is null or detail->>'source' is distinct from 'jointx' or jsonb_typeof(detail->'manufacturing') is distinct from 'object' then raise exception 'Joint X product configuration required' using errcode='22023';end if;
 if (select count(*) from brands_private.manufacturing_requests where client_id=c and status<>'closed')>=10 or (select count(*) from brands_private.manufacturing_requests where client_id=c and created_at>now()-interval '24 hours')>=20 then raise exception 'Enquiry limit reached; contact Joint X' using errcode='22023';end if;
 insert into brands_private.manufacturing_requests(client_id,draft_revision,product_key,request_key,quantity,deadline,notes,snapshot)
 values(c,p_revision,p_product_key,p_request_key,p_quantity,p_deadline,btrim(p_notes),jsonb_build_object('brand_name',d.brand_name,'product_name',prod->>'name','sku',detail->>'sku','description',detail->>'description','variants',coalesce((select jsonb_agg(jsonb_build_object('id',v->>'id','size',v->>'size','colour',v->>'colour','sku',v->>'sku')) from jsonb_array_elements(detail->'variants') v),'[]'::jsonb),'manufacturing',(detail->'manufacturing')-'estimatedUnitCost'))
 returning id into result_id;
 return jsonb_build_object('id',result_id,'status','new');
end $$;
create function public.get_my_brands_manufacturing_requests()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare c uuid; result jsonb;
begin
 c:=brands_private.verified_workspace_client();
 select coalesce(jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id),'[]'::jsonb) into result from
 (select id,draft_revision,quantity,deadline,notes,snapshot,status,feedback,created_at,updated_at from brands_private.manufacturing_requests where client_id=c order by created_at desc,id limit 100) q;
 return result;
end $$;
create function public.admin_list_brands_manufacturing_requests()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare result jsonb;
begin
 perform brands_private.require_preparation_reviewer();
 select coalesce(jsonb_agg(to_jsonb(q) order by (q.status='closed'),q.created_at desc,q.id),'[]'::jsonb) into result from
 (select r.id,r.client_id,r.draft_revision,r.quantity,r.deadline,r.notes,r.snapshot,r.status,r.feedback,r.created_at,r.updated_at from brands_private.manufacturing_requests r join public.clients c on c.id=r.client_id join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' order by (r.status='closed'),r.created_at desc,r.id limit 100) q;
 return result;
end $$;
create function public.admin_update_brands_manufacturing_request(p_id uuid,p_expected_updated_at timestamptz,p_status text,p_feedback text)
returns void language plpgsql security definer set search_path=pg_catalog as $$
begin
 perform brands_private.require_preparation_reviewer();
 if p_status is null or p_status not in ('reviewing','needs_information','closed') or p_feedback is null or char_length(btrim(p_feedback)) not between 1 and 1500 then raise exception 'Feedback required' using errcode='22023';end if;
 update brands_private.manufacturing_requests r set status=p_status,feedback=btrim(p_feedback),updated_by=auth.uid(),updated_at=clock_timestamp()
 where r.id=p_id and r.updated_at=p_expected_updated_at and r.status<>'closed' and exists(select 1 from public.clients c join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' where c.id=r.client_id);
 if not found then raise exception 'Request changed or closed' using errcode='40001';end if;
end $$;
revoke all on function public.submit_my_brands_manufacturing_request(integer,text,uuid,integer,date,text),public.get_my_brands_manufacturing_requests(),public.admin_list_brands_manufacturing_requests(),public.admin_update_brands_manufacturing_request(uuid,timestamptz,text,text) from public,anon,authenticated;
grant execute on function public.submit_my_brands_manufacturing_request(integer,text,uuid,integer,date,text),public.get_my_brands_manufacturing_requests(),public.admin_list_brands_manufacturing_requests(),public.admin_update_brands_manufacturing_request(uuid,timestamptz,text,text) to authenticated;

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
do $test$
declare d jsonb; rid uuid; k uuid:=gen_random_uuid(); stamp timestamptz; products jsonb:='[{"id":"p1","name":"Test tee","cents":29900}]'; details jsonb:='{"p1":{"description":"Test","sku":"TEST","source":"jointx","availability":"preorder","variants":[{"id":"v1","size":"M","colour":"Black","sku":"TEST-M","cents":31900,"stock":null}],"manufacturing":{"blankId":"","printIds":[],"addonIds":[],"artworkStatus":"ready","notes":"Front","estimatedUnitCost":"150.00"}}}';
begin
 perform public.save_my_brands_workspace_draft_v2(0,'Fixture','Story','launch','jointx','lilac',products,details,'{"layout":"auto","heroTitle":""}');
 begin perform public.submit_my_brands_manufacturing_request(0,'p1',k,10,null,'');raise exception 'stale accepted';exception when serialization_failure then null;end;
 begin perform public.submit_my_brands_manufacturing_request(1,'wrong',k,10,null,'');raise exception 'unknown product accepted';exception when invalid_parameter_value then null;end;
 begin perform public.submit_my_brands_manufacturing_request(1,'p1',k,0,null,'');raise exception 'quantity accepted';exception when invalid_parameter_value then null;end;
 d:=public.submit_my_brands_manufacturing_request(1,'p1',k,10,null,'Sample run');rid:=(d->>'id')::uuid;
 if rid is null or public.submit_my_brands_manufacturing_request(1,'p1',k,10,null,'Sample run')->>'id'<>rid::text then raise exception 'idempotency';end if;
 begin perform public.submit_my_brands_manufacturing_request(1,'p1',k,11,null,'Sample run');raise exception 'reused key accepted';exception when invalid_parameter_value then null;end;
 d:=public.get_my_brands_manufacturing_requests();
 if jsonb_array_length(d)<>1 or d->0->'snapshot'->'manufacturing' ? 'estimatedUnitCost' or d->0->'snapshot'->'variants'->0 ? 'cents' then raise exception 'snapshot';end if;
 begin perform public.admin_list_brands_manufacturing_requests();raise exception 'merchant list';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.fixture.u2'),true);
 if public.get_my_brands_manufacturing_requests()<>'[]'::jsonb then raise exception 'foreign access';end if;
 perform set_config('request.jwt.claim.sub',current_setting('brands.fixture.staff'),true);
 select (x->>'updated_at')::timestamptz into stamp from jsonb_array_elements(public.admin_list_brands_manufacturing_requests()) x where x->>'id'=rid::text;
 if stamp is null then raise exception 'staff list';end if;
 perform public.admin_update_brands_manufacturing_request(rid,stamp,'needs_information','Please specify size split');
 begin perform public.admin_update_brands_manufacturing_request(rid,stamp,'closed','Done');raise exception 'stale review accepted';exception when serialization_failure then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.fixture.u'),true);
 if public.get_my_brands_manufacturing_requests()->0->>'feedback'<>'Please specify size split' then raise exception 'feedback';end if;
end $test$;
reset role;
set local role anon;
do $anon$ begin
 begin perform public.get_my_brands_manufacturing_requests();raise exception 'anon read';exception when insufficient_privilege then null;end;
 begin perform public.admin_list_brands_manufacturing_requests();raise exception 'anon list';exception when insufficient_privilege then null;end;
end $anon$;
reset role;
select 'PASS: owned saved configuration, quantity validation, stale rejection, idempotency, no price authority, tenant customer isolation, staff feedback, anonymous denial' as result;rollback;