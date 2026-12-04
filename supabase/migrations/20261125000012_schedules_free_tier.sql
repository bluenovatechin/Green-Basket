-- Free-tier pg_cron optimization:
-- Skip Edge Function HTTP invocations when there is no pending work,
-- saving ~65,000+ idle invocations/month on Supabase Free Tier.

create or replace function public.run_email_worker_if_needed()
returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (
    select 1 from public.email_outbox
    where status = 'pending' and next_attempt_at <= now()
  ) then
    perform public.call_edge_function('email-worker');
  end if;
end $$;
revoke execute on function public.run_email_worker_if_needed() from public, anon, authenticated;

create or replace function public.run_payments_reconcile_if_needed()
returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.payments where status = 'pending')
     or exists (select 1 from public.refunds where status in ('pending', 'processing')) then
    perform public.call_edge_function('payments-reconcile');
  end if;
end $$;
revoke execute on function public.run_payments_reconcile_if_needed() from public, anon, authenticated;

select cron.schedule('email-worker', '* * * * *', $$select public.run_email_worker_if_needed()$$);
select cron.schedule('payments-reconcile', '*/2 * * * *', $$select public.run_payments_reconcile_if_needed()$$);
