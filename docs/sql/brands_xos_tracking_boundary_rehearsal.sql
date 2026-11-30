begin;
do $setup$
declare tenant_a_id uuid;tenant_b_id uuid;tenant_a_user_id uuid:='00000000-0000-4000-8000-000000000781';tenant_b_user_id uuid:='00000000-0000-4000-8000-000000000782';outsider_user_id uuid:='00000000-0000-4000-8000-000000000783';
begin
  insert into auth.users (id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  values
    (tenant_a_user_id, 'authenticated', 'authenticated', 'xos-ui07-a@example.test', now(), '{}'::jsonb, '{}'::jsonb, now(), now()),
    (tenant_b_user_id, 'authenticated', 'authenticated', 'xos-ui07-b@example.test', now(), '{}'::jsonb, '{}'::jsonb, now(), now()),
    (outsider_user_id, 'authenticated', 'authenticated', 'xos-ui07-outsider@example.test', now(), '{}'::jsonb, '{}'::jsonb, now(), now());

  insert into public.users (auth_user_id, user_email, full_name, role, department, is_active)
  values
    (tenant_a_user_id, 'xos-ui07-a@example.test', 'XOS 4C Tenant A', 'user', 'operations', true),
    (tenant_b_user_id, 'xos-ui07-b@example.test', 'XOS 4C Tenant B', 'user', 'operations', true),
    (outsider_user_id, 'xos-ui07-outsider@example.test', 'XOS 4C Outsider', 'user', 'operations', true);

  insert into public.tenants (slug, name, status)
  values
    ('xos-ui07-a', 'XOS 4C Tenant A', 'active'),
    ('xos-ui07-b', 'XOS 4C Tenant B', 'active');

  select id into tenant_a_id from public.tenants where slug = 'xos-ui07-a';
  select id into tenant_b_id from public.tenants where slug = 'xos-ui07-b';

  insert into public.tenant_memberships (tenant_id, auth_user_id, tenant_role, status)
  values
    (tenant_a_id, tenant_a_user_id, 'member', 'active'),
    (tenant_b_id, tenant_b_user_id, 'member', 'active');

  insert into public.tenant_domains (tenant_id, hostname, surface, status, is_primary, verified_at)
  values
    (tenant_a_id, 'xos-ui07-a.xos.jointx.co.za', 'xos_admin', 'active', true, now()),
    (tenant_b_id, 'xos-ui07-b.xos.jointx.co.za', 'xos_admin', 'active', true, now());

  insert into public.orders (
    tenant_id,
    client_name,
    client_email,
    order_number,
    status,
    pipeline_stage,
    production_method,
    production_detail_stage,
    production_client_update,
    production_internal_note,
    production_hold_reason,
    products,
    total_amount,
    due_date,
    tracking_number,
    file_urls,
    invoice_files,
    source
  )
  values
    (
      tenant_a_id,
      'XOS 4C Client A',
      'xos-ui07-client@example.test',
      'XOSUI07-A-ORDER-1',
      'confirmed',
      'artwork_check',
      'dtf',
      'artwork_check',
      'Tenant A safe client update.',
      'Tenant A hidden internal note',
      'Tenant A hidden hold reason',
      jsonb_build_array(jsonb_build_object('name', 'Tenant A demo item', 'quantity', 3)),
      1000,
      current_date + 5,
      'XOSUI07-A-TRACK',
      array['private-upload://uploads/' || tenant_a_id::text || '/xos-ui07/a.pdf'],
      jsonb_build_array(jsonb_build_object('url', 'private-upload://uploads/' || tenant_a_id::text || '/xos-ui07/invoice.pdf')),
      'opps'
    ),
    (
      tenant_a_id,
      'XOS 4C Client A',
      'xos-ui07-client@example.test',
      'XOSUI07-A-ORDER-2',
      'in_production',
      'pressing',
      'mixed',
      'pressing',
      'Tenant A second safe update.',
      'Tenant A second hidden internal note',
      'Tenant A second hidden hold reason',
      jsonb_build_array(jsonb_build_object('name', 'Tenant A second item', 'quantity', 4)),
      2000,
      current_date + 7,
      null,
      array[]::text[],
      '[]'::jsonb,
      'opps'
    ),
    (
      tenant_b_id,
      'XOS 4C Client B',
      'xos-ui07-client@example.test',
      'XOSUI07-B-ORDER-1',
      'ready',
      'packing',
      'embroidery',
      'packing',
      'Tenant B safe update.',
      'Tenant B hidden internal note',
      'Tenant B hidden hold reason',
      jsonb_build_array(jsonb_build_object('name', 'Tenant B demo item', 'quantity', 2)),
      3000,
      current_date + 3,
      'XOSUI07-B-TRACK',
      array['private-upload://uploads/' || tenant_b_id::text || '/xos-ui07/b.pdf'],
      '[]'::jsonb,
      'opps'
    );


end $setup$;
set local role authenticated;
do $test$
declare r jsonb;d jsonb;denied boolean;host_a text:='xos-ui07-a.xos.jointx.co.za';host_b text:='xos-ui07-b.xos.jointx.co.za';
begin
 perform set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000781',true);
 r:=public.get_xos_orders_for_host(host_a,50);
 if jsonb_array_length(r)<>2 or exists(select 1 from jsonb_array_elements(r)x where x->>'order_number' not like 'XOSUI07-A-%') then raise exception 'Tenant list mismatch';end if;
 d:=public.get_xos_order_detail_for_host(host_a,'XOSUI07-A-ORDER-1');
 if d->>'order_number'<>'XOSUI07-A-ORDER-1' or d->>'tracking_reference'<>'XOSUI07-A-TRACK' or jsonb_array_length(d->'items')<>1 then raise exception 'Own detail mismatch';end if;
 if (r::text||d::text) ~* 'private-upload://|hidden internal note|hidden hold reason|supplier|profit|margin|production_internal_note|production_hold_reason|client_email|invoice_files|file_urls' then raise exception 'Private fields exposed';end if;
 denied:=false;begin perform public.get_xos_order_detail_for_host(host_a,'XOSUI07-B-ORDER-1');exception when others then denied:=true;end;if not denied then raise exception 'Cross tenant order allowed';end if;
 denied:=false;begin perform public.get_xos_orders_for_host(host_b,50);exception when others then denied:=true;end;if not denied then raise exception 'Cross tenant host allowed';end if;
 denied:=false;begin perform public.get_xos_order_detail_for_host(host_b,'XOSUI07-B-ORDER-1');exception when others then denied:=true;end;if not denied then raise exception 'Cross tenant host detail allowed';end if;
 denied:=false;begin perform public.get_xos_orders_for_host(host_a||'?tenant_slug=xos-ui07-b',50);exception when others then denied:=true;end;if not denied then raise exception 'Malformed host allowed';end if;
 perform set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000782',true);
 r:=public.get_xos_orders_for_host(host_b,50);
 if jsonb_array_length(r)<>1 or r->0->>'order_number'<>'XOSUI07-B-ORDER-1' then raise exception 'Second tenant list mismatch';end if;
 perform set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000783',true);
 denied:=false;begin perform public.get_xos_orders_for_host(host_a,50);exception when others then denied:=true;end;if not denied then raise exception 'Outsider allowed';end if;
 if has_function_privilege('anon','public.get_xos_orders_for_host(text,integer)','EXECUTE') or has_function_privilege('anon','public.get_xos_order_detail_for_host(text,text)','EXECUTE') then raise exception 'Anonymous execute granted';end if;
end $test$;
reset role;
select 'PASS: existing XOS list and detail host isolation, cross-tenant order denial and anonymous grants' result;
rollback;