-- Ensure referral commissions are credited automatically when an investment
-- becomes active, including member and admin-assisted investments.
-- Safe to rerun.

create or replace function public.credit_referral_commission(p_investment_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_investment public.investments;
  v_referrer uuid;
  v_amount bigint;
  v_credit_tx uuid;
  v_qualifying_tx uuid;
begin
  select i.*
  into v_investment
  from public.investments i
  where i.id = p_investment_id
    and i.status in ('active', 'completed')
    and i.activated_at is not null
  for update;

  if not found then
    return jsonb_build_object('credited', false, 'reason', 'investment_not_active');
  end if;

  select p.referred_by
  into v_referrer
  from public.profiles p
  where p.id = v_investment.owner_id;

  if v_referrer is null or v_referrer = v_investment.owner_id then
    return jsonb_build_object('credited', false, 'reason', 'no_referrer');
  end if;

  if exists (
    select 1
    from public.referral_commissions c
    where c.invitee_id = v_investment.owner_id
  ) then
    return jsonb_build_object('credited', false, 'reason', 'already_credited');
  end if;

  v_amount := v_investment.principal_minor / 2;
  if v_amount <= 0 then
    return jsonb_build_object('credited', false, 'reason', 'amount_too_small');
  end if;

  insert into public.asset_accounts(owner_id, asset_code)
  values (v_referrer, v_investment.asset_code)
  on conflict (owner_id, asset_code) do nothing;

  select t.id
  into v_qualifying_tx
  from public.ledger_transactions t
  where t.idempotency_key = 'investment:' || p_investment_id::text
  limit 1;

  v_credit_tx := public.post_ledger(
    v_referrer,
    'referral_commission',
    v_investment.asset_code,
    v_amount,
    'Referral commission from ' || v_investment.owner_id::text,
    'referral:' || v_investment.owner_id::text
  );

  insert into public.referral_commissions(
    referrer_id,
    invitee_id,
    qualifying_transaction_id,
    rate_bps,
    amount_minor,
    status,
    credited_at,
    credit_transaction_id,
    source
  ) values (
    v_referrer,
    v_investment.owner_id,
    coalesce(v_qualifying_tx, v_credit_tx),
    5000,
    v_amount,
    'credited',
    now(),
    v_credit_tx,
    'automatic'
  );

  return jsonb_build_object(
    'credited', true,
    'amount_minor', v_amount,
    'referrer_id', v_referrer,
    'credit_transaction_id', v_credit_tx
  );
exception
  when unique_violation then
    return jsonb_build_object('credited', false, 'reason', 'already_credited');
end;
$$;

revoke all on function public.credit_referral_commission(uuid)
  from public, anon, authenticated;
grant execute on function public.credit_referral_commission(uuid) to service_role;

create or replace function public.credit_referral_on_active_investment()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
begin
  if new.status in ('active', 'completed')
     and new.activated_at is not null then
    begin
      v_result := public.credit_referral_commission(new.id);
      if coalesce(v_result->>'credited', 'false') <> 'true'
         and coalesce(v_result->>'reason', '') not in ('already_credited', 'no_referrer') then
        raise warning 'Referral commission was not credited for investment %: %',
          new.id, v_result;
      end if;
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

-- Retry every active/referred investment with no commission.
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
