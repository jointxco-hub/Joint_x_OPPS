\set ON_ERROR_STOP on
begin;
do $db_guard$ begin if current_database() <> 'brands_inv01_concurrency_20261130' then raise exception 'DISPOSABLE RESTORE ONLY: wrong database';end if;end $db_guard$;
do $context$ declare x record;begin select * into strict x from brands_private.inv01_concurrency_context;perform set_config('request.jwt.claim.sub',x.staff,true);perform set_config('inv01.tenant',x.tenant,true);perform set_config('inv01.comp',x.competing_order,true);perform set_config('inv01.snapshot',x.competing_snapshot,true);perform set_config('inv01.line',x.competing_line,true);perform set_config('inv01.variant',x.variant,true);perform set_config('inv01.request',x.request,true);perform set_config('inv01.order',x.customer_order,true);end $context$;
set local role authenticated;
do $finish$ declare rr uuid;d jsonb;begin
 select id into strict rr from public.inventory_variant_reservations where tenant_id=current_setting('inv01.tenant')::uuid and idempotency_key='INV01-CONCURRENT-A' and status='active';
 perform public.inventory_release_reservation(current_setting('inv01.tenant')::uuid,rr,'Disposable concurrency fixture');
 d:=public.rehearse_brands_reserve_blank_stock(current_setting('inv01.request')::uuid,current_setting('inv01.order')::uuid);
 if d->>'all_reserved' is distinct from 'true' or d->>'created_count' is distinct from '2' then raise exception 'Retry failed %',d;end if;
end $finish$;
reset role;
select 'PASS: released competing hold; full customer batch succeeds' as result;
rollback;
