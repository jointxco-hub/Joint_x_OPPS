begin;
-- BRANDS-22D3D4E1: append-only payment evidence reviews. No settlement mutation.
create table brands_private.invoice_payment_evidence_reviews(
 payment_id uuid not null references public.invoice_payments(id) on delete restrict,
 revision integer not null check(revision>0),
 invoice_id uuid not null references public.opps_invoices(id) on delete restrict,
 tenant_id uuid not null references public.tenants(id) on delete restrict,
 ledger_snapshot jsonb not null,
 assessment text not null check(assessment in ('manual_evidence_reviewed','provider_review_required','sandbox','disputed','refunded','unverified')),
 evidence_reference text not null check(char_length(evidence_reference) between 8 and 160),
 note text not null check(char_length(note) between 10 and 1000),
 reviewed_by uuid not null references auth.users(id) on delete restrict,
 reviewed_at timestamptz not null default now(),
 primary key(payment_id,revision)
);
alter table brands_private.invoice_payment_evidence_reviews enable row level security;
revoke all on brands_private.invoice_payment_evidence_reviews from public,anon,authenticated,service_role;
create function public.admin_get_brands_payment_evidence(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare base jsonb; inv uuid; t uuid; rows jsonb; complete boolean; blocked boolean;
begin
 base:=public.admin_get_brands_order_payment_projection(p_request_id);
 inv:=(base->>'invoice_id')::uuid;
 select tenant_id into t from public.opps_invoices where id=inv;
 select coalesce(jsonb_agg(jsonb_build_object('payment_id',p.id,'amount',p.amount,'method',p.method,'source',p.source,'reference',p.reference,'paid_at',p.paid_at,'revision',coalesce(e.revision,0),'assessment',case when e.revision is null then 'unverified' when e.ledger_snapshot is distinct from to_jsonb(p) then 'stale_review' else e.assessment end,'can_review_manual',p.source='manual' and p.method in ('eft','cash') and p.created_by is not null and p.created_by<>auth.uid() and p.reference is not null and p.xlab_payment_id is null and p.qs_payment_id is null,'evidence_reference',e.evidence_reference,'note',e.note,'reviewed_at',e.reviewed_at) order by p.paid_at,p.id),'[]'::jsonb),
 coalesce(bool_and(coalesce(e.assessment='manual_evidence_reviewed' and e.ledger_snapshot=to_jsonb(p),false)),false),
 coalesce(bool_or(e.assessment in ('sandbox','disputed','refunded')),false)
 into rows,complete,blocked from public.invoice_payments p
 left join lateral(select * from brands_private.invoice_payment_evidence_reviews z where z.payment_id=p.id and z.invoice_id=inv and z.tenant_id=t order by z.revision desc limit 1) e on true
 where p.invoice_id=inv and p.tenant_id=t;
 -- A staff review is not provider-confirmed live settlement or release permission.
 return jsonb_build_object('invoice_id',inv,'ledger_state',base->>'ledger_state','payments',rows,'manual_review_complete',coalesce(complete,false) and base->>'ledger_state'='settled_recorded','adverse_evidence',blocked,'provider_live_verified',false,'release_enabled',false);
end $$;
create function public.admin_review_brands_payment_evidence(p_request_id uuid,p_payment_id uuid,p_expected_revision integer,p_assessment text,p_evidence_reference text,p_note text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare base jsonb; inv public.opps_invoices; p public.invoice_payments; n int; old brands_private.invoice_payment_evidence_reviews; ref text:=btrim(p_evidence_reference); note_text text:=btrim(p_note);
begin
 base:=public.admin_get_brands_order_payment_projection(p_request_id);
 select * into inv from public.opps_invoices where id=(base->>'invoice_id')::uuid for update;
 if not found or inv.status in ('draft','void') then raise exception 'Issued invoice required' using errcode='42501';end if;
 select * into p from public.invoice_payments where id=p_payment_id and invoice_id=inv.id and tenant_id=inv.tenant_id for update;
 if not found then raise exception 'Payment unavailable' using errcode='42501';end if;
 if p_assessment is null or p_assessment not in ('manual_evidence_reviewed','provider_review_required','sandbox','disputed','refunded','unverified') or ref is null or char_length(ref) not between 8 and 160 or note_text is null or char_length(note_text) not between 10 and 1000 then raise exception 'Evidence reference and explanation required' using errcode='22023';end if;
 if p_assessment='manual_evidence_reviewed' and (p.source is distinct from 'manual' or coalesce(p.method,'') not in ('eft','cash') or p.created_by is null or p.created_by=auth.uid() or nullif(btrim(p.reference),'') is null or p.xlab_payment_id is not null or p.qs_payment_id is not null or p.amount<=0) then raise exception 'Independent EFT/cash reviewer and ledger reference required' using errcode='42501';end if;
 select * into old from brands_private.invoice_payment_evidence_reviews where payment_id=p.id order by revision desc limit 1;
 n:=coalesce(old.revision,0);
 if n is distinct from p_expected_revision then raise exception 'Evidence revision changed; reload' using errcode='40001';end if;
 -- Adverse findings are sticky: reversal needs a separate approved remediation path.
 if old.assessment in ('sandbox','disputed','refunded') and p_assessment not in ('sandbox','disputed','refunded') then raise exception 'Adverse evidence requires separate reconciliation' using errcode='42501';end if;
 if n>=100 then raise exception 'Review limit reached' using errcode='22023';end if;
 insert into brands_private.invoice_payment_evidence_reviews(payment_id,revision,invoice_id,tenant_id,ledger_snapshot,assessment,evidence_reference,note,reviewed_by)
 values(p.id,n+1,inv.id,inv.tenant_id,to_jsonb(p),p_assessment,ref,note_text,auth.uid());
 return public.admin_get_brands_payment_evidence(p_request_id);
end $$;
revoke all on function public.admin_get_brands_payment_evidence(uuid),public.admin_review_brands_payment_evidence(uuid,uuid,integer,text,text,text) from public,anon,authenticated,service_role;
grant execute on function public.admin_get_brands_payment_evidence(uuid),public.admin_review_brands_payment_evidence(uuid,uuid,integer,text,text,text) to authenticated;

do $fixture$
declare u uuid; c uuid; t uuid; staff uuid; rid uuid; stamp timestamptz;
begin
 select cl.xlab_auth_user_id,cl.id,cl.tenant_id into u,c,t from public.clients cl join public.tenants jt on jt.id=cl.tenant_id and jt.slug='joint-x' join auth.users a on a.id=cl.xlab_auth_user_id where cl.portal_enabled and a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and not exists(select 1 from public.users x where x.auth_user_id=a.id and x.is_active is true) limit 1;
 select a.id into staff from auth.users a join public.users x on x.auth_user_id=a.id and x.is_active and x.role in ('admin','manager','finance_admin','finance') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) limit 1;
 if u is null or staff is null then raise exception 'fixtures unavailable';end if;
 insert into brands_private.manufacturing_requests(client_id,product_key,request_key,quantity,notes,snapshot,status,source_kind) values(c,'custom',gen_random_uuid(),10,'fixture',jsonb_build_object('product_name','Quote rehearsal','source_kind','custom'),'reviewing','custom') returning id,updated_at into rid,stamp;
 perform set_config('brands.test.customer',u::text,true);perform set_config('brands.test.rid',rid::text,true);perform set_config('brands.test.stamp',stamp::text,true);perform set_config('brands.test.staff',staff::text,true);perform set_config('request.jwt.claim.sub',u::text,true);
end $fixture$;



do $second$
declare staff uuid;t uuid;
begin
 select c.tenant_id into t from public.clients c join brands_private.manufacturing_requests r on r.client_id=c.id where r.id=current_setting('brands.test.rid')::uuid;
 select a.id into staff from auth.users a join public.users u on u.auth_user_id=a.id and u.is_active and u.role in ('admin','manager','finance_admin','finance') join public.tenant_memberships m on m.auth_user_id=a.id and m.tenant_id=t and m.status='active' and m.tenant_role in ('owner','admin','manager') where a.email_confirmed_at is not null and not coalesce(a.is_anonymous,false) and a.id<>current_setting('brands.test.staff')::uuid limit 1;
 if staff is null then raise exception 'Second reviewer unavailable';end if;
 perform set_config('brands.test.second',staff::text,true);
end $second$;
set local role authenticated;
do $test$
declare rid uuid:=current_setting('brands.test.rid')::uuid; stamp timestamptz:=current_setting('brands.test.stamp')::timestamptz; q uuid; i uuid; rev uuid; d jsonb; a uuid; b uuid; k text:=gen_random_uuid()::text;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_create_brands_manufacturing_quote(rid,stamp,12000,0,0,0,0,current_date+14,'Fixture');q:=(d->>'quote_id')::uuid;
 d:=public.mark_quote_sent(q);rev:=(d->>'published_revision_id')::uuid;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 perform public.respond_my_brands_manufacturing_quote(q,1,'accept','Fixture','');
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.staff'),true);
 d:=public.admin_create_brands_manufacturing_invoice(rid,rev);i:=(d->>'invoice_id')::uuid;
 perform public.issue_invoice(i,now()+interval '14 days');
 d:=public.record_manual_invoice_payment(i,500,'FIXTURE-EFT-'||k,now(),'eft','Rollback only',k);a:=(d->>'payment_id')::uuid;
 d:=public.record_manual_invoice_payment(i,700,'FIXTURE-CASH-'||k,now(),'cash','Rollback only',k||'-b');b:=(d->>'payment_id')::uuid;
 begin perform public.admin_review_brands_payment_evidence(rid,a,0,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');raise exception 'self review accepted';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.customer'),true);
 begin perform public.admin_get_brands_payment_evidence(rid);raise exception 'customer read';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 begin perform public.admin_review_brands_payment_evidence(rid,gen_random_uuid(),0,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');raise exception 'foreign id accepted';exception when insufficient_privilege then null;end;
 d:=public.admin_review_brands_payment_evidence(rid,a,0,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');
 if d->>'manual_review_complete'<>'false' then raise exception 'unreviewed payment ignored';end if;
 begin perform public.admin_review_brands_payment_evidence(rid,a,0,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');raise exception 'stale accepted';exception when serialization_failure then null;end;
 d:=public.admin_review_brands_payment_evidence(rid,b,0,'manual_evidence_reviewed','Fixture cash receipt','Independent check fixture');
 if d->>'manual_review_complete'<>'true' or d->>'provider_live_verified'<>'false' or d->>'release_enabled'<>'false' then raise exception 'review status %',d;end if;
 d:=public.admin_review_brands_payment_evidence(rid,a,1,'disputed','Fixture dispute notice','Rollback adverse evidence');
 if d->>'manual_review_complete'<>'false' or d->>'adverse_evidence'<>'true' then raise exception 'adverse state %',d;end if;
 begin perform public.admin_review_brands_payment_evidence(rid,a,2,'manual_evidence_reviewed','Fixture bank entry','Independent check fixture');raise exception 'adverse cleared';exception when insufficient_privilege then null;end;
 perform set_config('brands.test.payment_b',b::text,true);perform set_config('brands.test.invoice_id',i::text,true);
end $test$;
reset role;
do $assert$ begin
 if (select count(*) from public.invoice_payments where invoice_id=current_setting('brands.test.invoice_id')::uuid)<>2 or (select sum(amount) from public.invoice_payments where invoice_id=current_setting('brands.test.invoice_id')::uuid)<>1200 then raise exception 'ledger changed';end if;
 update public.invoice_payments set metadata=coalesce(metadata,'{}'::jsonb)||'{"fixture_changed":true}'::jsonb where id=current_setting('brands.test.payment_b')::uuid;
end $assert$;
set local role authenticated;
do $stale$ declare d jsonb; begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.second'),true);
 d:=public.admin_get_brands_payment_evidence(current_setting('brands.test.rid')::uuid);
 if not exists(select 1 from jsonb_array_elements(d->'payments') x where x->>'payment_id'=current_setting('brands.test.payment_b') and x->>'assessment'='stale_review') then raise exception 'changed ledger not detected';end if;
end $stale$;
reset role;
set local role anon;
do $anon$ begin begin perform public.admin_get_brands_payment_evidence(null);raise exception 'anon access';exception when insufficient_privilege then null;end;end $anon$;
reset role;
select 'PASS: independent manual review, unreviewed rows block completeness, adverse evidence sticky, ledger change invalidation, no new payments or release' result;rollback;