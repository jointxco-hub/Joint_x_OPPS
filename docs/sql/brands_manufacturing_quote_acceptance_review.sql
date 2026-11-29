-- BRANDS-22D3B: signed-in manufacturing quote delivery and response.
-- No public token exposure, no invoice/order writes, canonical revision and event lifecycle.
create function public.get_my_brands_manufacturing_quotes()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare c uuid;t uuid;result jsonb;
begin
 c:=brands_private.verified_workspace_client();select tenant_id into t from public.clients where id=c;
 select coalesce(jsonb_agg(to_jsonb(z) order by z.created_at desc,z.quote_id),'[]'::jsonb) into result
 from (select q.id as quote_id,r.id as request_id,q.created_at,
 (q.status in ('sent','viewed') and q.share_revoked_at is null and (q.share_expires_at is null or q.share_expires_at>=now()) and (nullif(v.snapshot->>'valid_until','') is null or (v.snapshot->>'valid_until')::date>=current_date)) as actionable,
 jsonb_build_object('quote_number',v.snapshot->>'quote_number','revision_number',v.revision_number,'status',q.status,'currency_code',v.snapshot->>'currency_code','valid_until',v.snapshot->>'valid_until','payment_terms',v.snapshot->>'payment_terms','terms',v.snapshot->>'terms','subtotal',v.snapshot->'subtotal','discount_total',v.snapshot->'discount_total','shipping_charge',v.snapshot->'shipping_charge','tax_total',v.snapshot->'tax_total','total',v.snapshot->'total','accepted_at',q.accepted_at,
 'items',coalesce((select jsonb_agg(jsonb_build_object('item_name',i->>'item_name','item_description',i->>'item_description','quantity',i->'quantity','unit',i->>'unit','rate',i->'rate','discount',i->'discount','tax_percentage',i->'tax_percentage','item_total',i->'item_total') order by ord) from jsonb_array_elements(v.snapshot->'items') with ordinality as a(i,ord)),'[]'::jsonb)) as document
 from brands_private.manufacturing_quote_links l join brands_private.manufacturing_requests r on r.id=l.request_id and r.client_id=c
 join public.opps_quotes q on q.id=l.quote_id and q.customer_id=c and q.tenant_id=t and q.status<>'draft'
 join public.opps_quote_revisions v on v.id=coalesce(q.accepted_revision_id,q.published_revision_id) and v.quote_id=q.id and v.tenant_id=t
 where q.published_revision_id is not null
 order by q.created_at desc,q.id limit 100) z;
 return result;
end $$;
create function public.respond_my_brands_manufacturing_quote(p_quote_id uuid,p_expected_revision integer,p_action text,p_ack_name text,p_message text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare c uuid;t uuid;q public.opps_quotes;v public.opps_quote_revisions;e text;name text;msg text;
begin
 c:=brands_private.verified_workspace_client();select tenant_id into t from public.clients where id=c;
 select oq.* into q from public.opps_quotes oq join brands_private.manufacturing_quote_links l on l.quote_id=oq.id join brands_private.manufacturing_requests r on r.id=l.request_id and r.client_id=c
 where oq.id=p_quote_id and oq.customer_id=c and oq.tenant_id=t and oq.published_revision_id is not null and oq.status<>'draft' for update of oq;
 if not found then raise exception 'Quotation unavailable' using errcode='42501';end if;
 select * into v from public.opps_quote_revisions where id=q.published_revision_id and quote_id=q.id and tenant_id=t;
 if not found or v.revision_number is distinct from p_expected_revision then raise exception 'Quotation revision changed; reload' using errcode='40001';end if;
 if p_action is null or p_action not in ('accept','changes') or p_ack_name is null or char_length(btrim(p_ack_name)) not between 1 and 200 or p_message is null or char_length(p_message)>4000 or (p_action='changes' and char_length(btrim(p_message))=0) or (p_action='accept' and btrim(p_message)<>'') then raise exception 'Invalid response' using errcode='22023';end if;
 name:=btrim(p_ack_name);msg:=btrim(p_message);
 -- Exact acceptance replay returns the original outcome; no second event.
 if p_action='accept' and q.accepted_revision_id=v.id and q.accepted_actor_user_id=auth.uid() and q.status in ('accepted','converted') then return jsonb_build_object('status',q.status,'replayed',true);end if;
 if p_action='changes' and q.status='changes_requested' and exists(select 1 from public.opps_quote_events ev where ev.quote_id=q.id and ev.revision_id=v.id and ev.event_type='changes_requested' and ev.actor_user_id=auth.uid() and ev.note=msg) then return jsonb_build_object('status',q.status,'replayed',true);end if;
 if q.status not in ('sent','viewed') or q.share_revoked_at is not null or (q.share_expires_at is not null and q.share_expires_at<now()) or (nullif(v.snapshot->>'valid_until','') is not null and (v.snapshot->>'valid_until')::date<current_date) then raise exception 'Quotation not actionable' using errcode='40001';end if;
 select lower(btrim(email)) into e from auth.users where id=auth.uid();
 if p_action='accept' then
 update public.opps_quotes set status='accepted',accepted_revision_id=v.id,accepted_at=now(),accepted_actor_kind='customer',accepted_actor_user_id=auth.uid(),accepted_ack_name=name,accepted_ack_email=e where id=q.id;
 else update public.opps_quotes set status='changes_requested' where id=q.id;end if;
 insert into public.opps_quote_events(quote_id,tenant_id,revision_id,event_type,actor_kind,actor_user_id,actor_label,actor_email,note,metadata)
 values(q.id,t,v.id,case when p_action='accept' then 'accepted' else 'changes_requested' end,'customer',auth.uid(),name,e,nullif(msg,''),jsonb_build_object('source','verified_accounts','revision_number',v.revision_number));
 return jsonb_build_object('status',case when p_action='accept' then 'accepted' else 'changes_requested' end,'replayed',false);
end $$;
revoke all on function public.get_my_brands_manufacturing_quotes(),public.respond_my_brands_manufacturing_quote(uuid,integer,text,text,text) from public,anon,authenticated;
grant execute on function public.get_my_brands_manufacturing_quotes(),public.respond_my_brands_manufacturing_quote(uuid,integer,text,text,text) to authenticated;
