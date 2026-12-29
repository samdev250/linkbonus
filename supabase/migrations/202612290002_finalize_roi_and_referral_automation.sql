-- Final repair for automatic ROI and referral commissions.
-- This migration is safe to rerun.

create extension if not exists pg_cron with schema pg_catalog;

-- Make every active investment use the plan's ROI settings and a valid next
-- credit time. This covers both member and admin-assisted investments.
update public.investments i
set
  roi_rate_bps = coalesce(nullif(i.roi_rate_bps, 0), p.roi_rate_bps, 0),
  roi_interval_hours = coalesce(nullif(i.roi_interval_hours, 0), p.roi_interval_hours, 24),
  activated_at = coalesce(i.activated_at, i.created_at, now()),
  last_roi_at = coalesce(i.last_roi_at, i.activated_at, i.created_at, now()),
  next_roi_at = coalesce(
    i.next_roi_at,
    coalesce(i.activated_at, i.created_at, now())
      + make_interval(
          hours => coalesce(nullif(i.roi_interval_hours, 0), p.roi_interval_hours, 24)
        )
  ),
  updated_at = now()
from public.investment_plans p
where i.plan_id = p.id
  and i.status = 'active'
  and (
    i.roi_rate_bps is null
    or i.roi_rate_bps = 0
    or i.roi_interval_hours is null
    or i.roi_interval_hours = 0
    or i.activated_at is null
    or i.last_roi_at is null
    or i.next_roi_at is null
  );

-- Provision local-currency accounts for existing profiles. Referral and ROI
-- credits cannot post without the invitee/referrer asset account.
insert into public.asset_accounts(owner_id, asset_code)
select p.id, public.currency_for_country(p.country)
from public.profiles p
where nullif(btrim(coalesce(p.country, '')), '') is not null
on conflict (owner_id, asset_code) do nothing;

-- Keep referral automation independent of the investment creation RPC.
create or replace function public.credit_referral_on_active_investment()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status in ('active', 'completed')
     and new.activated_at is not null then
    begin
      perform public.credit_referral_commission(new.id);
    exception when others then
      raise warning 'Automatic referral commission failed for investment %: %',
        new.id, sqlerrm;
    end;
  end if;
  return new;
end;
$$;

revoke all on function public.credit_referral_on_active_investment()
  from public, anon, authenticated;

drop trigger if exists credit_referral_on_active_investment on public.investments;
create trigger credit_referral_on_active_investment
after insert or update of status, activated_at on public.investments
for each row
when (
  new.status in ('active', 'completed')
  and new.activated_at is not null
)
execute function public.credit_referral_on_active_investment();

-- Retry commissions for every active/referred investment that was not
-- credited previously. The commission function is idempotent.
do $$
declare
  v_investment record;
begin
  for v_investment in
    select i.id
    from public.investments i
    join public.profiles p on p.id = i.owner_id
    where i.status in ('active', 'completed')
      and i.activated_at is not null
      and p.referred_by is not null
      and not exists (
        select 1
        from public.referral_commissions c
        where c.invitee_id = i.owner_id
      )
  loop
    begin
      perform public.credit_referral_commission(v_investment.id);
    exception when others then
      raise warning 'Referral repair failed for investment %: %',
        v_investment.id, sqlerrm;
    end;
  end loop;
end;
$$;

-- Remove stale duplicate jobs and ensure one live minute-by-minute processor.
do $$
declare
  v_job_id bigint;
begin
  if to_regprocedure('public.process_due_roi(integer)') is null then
    raise exception 'public.process_due_roi(integer) is missing. Run the base migrations first.';
  end if;

  for v_job_id in
    select jobid
    from cron.job
    where jobname = 'linkbonus-process-due-roi'
  loop
    perform cron.unschedule(v_job_id);
  end loop;

  perform cron.schedule(
    'linkbonus-process-due-roi',
    '* * * * *',
    'select public.process_due_roi(100);'
  );
end;
$$;

-- Process anything already due immediately.
select public.process_due_roi(1000);
