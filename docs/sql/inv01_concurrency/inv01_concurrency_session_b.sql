\set ON_ERROR_STOP on
begin;
do $db_guard$ begin if current_database() <> 'brands_inv01_concurrency_20261130' then raise exception 'DISPOSABLE RESTORE ONLY: wrong database';end if;end $db_guard$;
do $context$ declare x record;begin select * into strict x from brands_private.inv01_concurrency_context;perform set_config('request.jwt.claim.sub',x.staff,true);perform set_config('inv01.tenant',x.tenant,true);perform set_config('inv01.comp',x.competing_order,true);perform set_config('inv01.snapshot',x.competing_snapshot,true);perform set_config('inv01.line',x.competing_line,true);perform set_config('inv01.variant',x.variant,true);perform set_config('inv01.request',x.request,true);perform set_config('inv01.order',x.customer_order,true);end $context$;
set local application_name='brands-inv01-B';
set local lock_timeout='35s';
do $wait$ declare seen boolean:=false;begin
 for i in 1..150 loop
  perform pg_stat_clear_snapshot();
  if exists(select 1 from pg_stat_activity a where a.application_name='brands-inv01-A-ready' and a.pid<>pg_backend_pid()) then seen:=true;exit;end if;
  perform pg_sleep(0.2);
 end loop;
 if not seen then raise exception 'Independent A session missing';end if;
end $wait$;
set local role authenticated;
do $contest$ begin
 begin perform public.rehearse_brands_reserve_blank_stock(current_setting('inv01.request')::uuid,current_setting('inv01.order')::uuid);raise exception 'Competing reservation overbooked';exception when check_violation then if sqlerrm<>'STOCK_REVIEW_REQUIRED' then raise;end if;end;
 if exists(select 1 from public.inventory_variant_reservations where order_id=current_setting('inv01.order')::uuid) then raise exception 'Failed batch left partial reservations';end if;
 if not exists(select 1 from public.inventory_variant_reservations where order_id=current_setting('inv01.comp')::uuid and idempotency_key='INV01-CONCURRENT-A' and quantity=1 and status='active') then raise exception 'Committed A reservation not visible';end if;
end $contest$;
reset role;
select 'PASS B: competing batch rejected after A commit; no partial reservations' as result;
commit;
