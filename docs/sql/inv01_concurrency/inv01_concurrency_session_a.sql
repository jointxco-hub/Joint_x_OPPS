\set ON_ERROR_STOP on
begin;
do $db_guard$ begin if current_database() <> 'brands_inv01_concurrency_20261130' then raise exception 'DISPOSABLE RESTORE ONLY: wrong database';end if;end $db_guard$;
do $context$ declare x record;begin select * into strict x from brands_private.inv01_concurrency_context;perform set_config('request.jwt.claim.sub',x.staff,true);perform set_config('inv01.tenant',x.tenant,true);perform set_config('inv01.comp',x.competing_order,true);perform set_config('inv01.snapshot',x.competing_snapshot,true);perform set_config('inv01.line',x.competing_line,true);perform set_config('inv01.variant',x.variant,true);perform set_config('inv01.request',x.request,true);perform set_config('inv01.order',x.customer_order,true);end $context$;
set local role authenticated;
select public.inventory_reserve_variant(current_setting('inv01.tenant')::uuid,current_setting('inv01.comp')::uuid,current_setting('inv01.line'),current_setting('inv01.snapshot')::uuid,current_setting('inv01.variant')::uuid,1,'INV01-CONCURRENT-A');
reset role;
set local application_name='brands-inv01-A-ready';
do $wait$ declare seen boolean:=false;begin
 for i in 1..150 loop
  perform pg_stat_clear_snapshot();
  if exists(select 1 from pg_stat_activity a where a.application_name='brands-inv01-B' and pg_backend_pid()=any(pg_blocking_pids(a.pid))) then seen:=true;exit;end if;
  perform pg_sleep(0.2);
 end loop;
 if not seen then raise exception 'No actual competing session blocked; abort test';end if;
 raise notice 'PASS A observed B blocked on A before commit';
end $wait$;
commit;
