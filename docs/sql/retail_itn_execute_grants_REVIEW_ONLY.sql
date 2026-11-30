begin;
-- REVIEW ONLY: existing payment ingress must be callable only by trusted server.
-- Do not apply to production without dependency and deployment review.
revoke execute on function public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb), public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb,text) from public,anon,authenticated;
grant execute on function public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb), public.record_xlab_payfast_itn(uuid,text,text,text,numeric,jsonb,text) to service_role;

set local role anon;
do $$ begin
 begin perform public.record_xlab_payfast_itn(null,'fixture','COMPLETE','fixture',1,'{}');raise exception 'anon legacy allowed';exception when insufficient_privilege then null;end;
 begin perform public.record_xlab_payfast_itn(null,'fixture','COMPLETE','fixture',1,'{}','sandbox');raise exception 'anon environment allowed';exception when insufficient_privilege then null;end;
end $$;
reset role;
set local role authenticated;
do $$ begin
 begin perform public.record_xlab_payfast_itn(null,'fixture','COMPLETE','fixture',1,'{}');raise exception 'customer legacy allowed';exception when insufficient_privilege then null;end;
 begin perform public.record_xlab_payfast_itn(null,'fixture','COMPLETE','fixture',1,'{}','sandbox');raise exception 'customer environment allowed';exception when insufficient_privilege then null;end;
end $$;
reset role;
set local role service_role;
do $$ begin
 if public.record_xlab_payfast_itn(gen_random_uuid(),'fixture','COMPLETE','fixture',1,'{}')->>'outcome' is distinct from 'unknown_order' then raise exception 'service legacy';end if;
 if public.record_xlab_payfast_itn(gen_random_uuid(),'fixture','COMPLETE','fixture',1,'{}','sandbox')->>'outcome' is distinct from 'unknown_order' then raise exception 'service environment';end if;
end $$;
reset role;
select 'PASS: both anonymous and authenticated callback overloads denied; trusted service role retained; no payment writes' result;
rollback;