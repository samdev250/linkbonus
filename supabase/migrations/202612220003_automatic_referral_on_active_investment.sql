-- Ensure every active/activated investment automatically credits the inviter,
-- regardless of whether the investment was created by the member or by an admin.
-- This is deliberately independent of creation RPC call sites.

create or replace function public.credit_referral_on_active_investment()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.status in ('active', 'completed') and new.activated_at is not null then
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

revoke all on function public.credit_referral_on_active_investment() from public, anon, authenticated;

drop trigger if exists credit_referral_on_active_investment on public.investments;
create trigger credit_referral_on_active_investment
after insert or update of status, activated_at on public.investments
for each row
when (new.status in ('active', 'completed') and new.activated_at is not null)
execute function public.credit_referral_on_active_investment();

-- Backfill active investments that were activated before the shared trigger was
-- installed (the commission function is idempotent).
do $$
declare
  v_investment record;
begin
  for v_investment in
    select i.id
    from public.investments i
    where i.status in ('active', 'completed')
      and i.activated_at is not null
  loop
    begin
      perform public.credit_referral_commission(v_investment.id);
    exception when others then
      raise warning 'Referral backfill failed for investment %: %',
        v_investment.id, sqlerrm;
    end;
  end loop;
end;
$$;
