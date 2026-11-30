-- SEC-01 isolated security change. Requires target schema and rollout approval.
-- No inventory row, reservation or order mutations.
begin;
alter view public.inventory_variant_availability_v set (security_invoker=true);
revoke all on public.inventory_variant_availability_v from anon,public;
commit;
