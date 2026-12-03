-- Admin actions must mirror member actions:
--   * admin-created investments debit the member wallet by default,
--   * admin-created investments earn plan ROI and trigger referral credit,
--   * finance admins can set a member's referral balance (ledger backed),
--   * manual invested-total targets are ledger backed so principal is never
--     counted twice (available balance + portfolio),
--   * due ROI is scheduled to run every minute when pg_cron is available.

-- The old trigger credited referrals before the investment ledger entry existed.
-- admin_create_investment now posts the wallet debit first and then credits the
-- referral explicitly, so the investment transaction becomes the qualifying one.
drop trigger if exists admin_created_investment_referral on public.investments;
drop function if exists public.admin_created_investment_referral();

-- ---------------------------------------------------------------------------
-- Referral balance adjustments
-- ---------------------------------------------------------------------------
create table if not exists public.admin_referral_adjustments (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id) on delete restrict,
  asset_code text not null references public.supported_currencies(code),
  delta_minor bigint not null,
  target_minor bigint not null check (target_minor >= 0),
  request_id uuid not null unique,
  actor_id uuid not null references public.profiles(id) on delete restrict,
  reason text not null,
  transaction_id uuid references public.ledger_transactions(id) on delete restrict,
  created_at timestamptz not null default now()
);

alter table public.admin_referral_adjustments enable row level security;
drop policy if exists "users and admins can read referral adjustments" on public.admin_referral_adjustments;
create policy "users and admins can read referral adjustments"
  on public.admin_referral_adjustments for select to authenticated
  using (owner_id = auth.uid() or public.is_admin());
revoke all on public.admin_referral_adjustments from public, anon, authenticated;
grant select on public.admin_referral_adjustments to authenticated;

create or replace function public.admin_set_referral_balance(
  p_user_id uuid,
  p_target_minor bigint,
  p_asset_code text,
  p_reason text,
  p_request_id uuid
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_existing public.admin_referral_adjustments;
  v_profile public.profiles;
  v_commissions bigint;
  v_adjustments bigint;
  v_before bigint;
  v_delta bigint;
  v_transaction_id uuid;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_kind text;
begin
  if not public.has_admin_role(array['super_admin','finance']) then
    raise exception 'Finance administrator access required';
  end if;
  if p_user_id is null or p_request_id is null then
    raise exception 'Invalid referral balance update request';
  end if;
  if p_target_minor is null or p_target_minor < 0 then
    raise exception 'Referral balance must be zero or greater';
  end if;
  if p_asset_code is null or not exists (
    select 1 from public.supported_currencies c where c.code = p_asset_code
  ) then
    raise exception 'Unsupported account currency';
  end if;
  if v_reason is null or length(v_reason) > 500 then
    raise exception 'A reason of up to 500 characters is required';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('admin-referral-balance:' || p_request_id::text, 0));
  select * into v_existing
  from public.admin_referral_adjustments
  where request_id = p_request_id
  for update;
  if found then
    if v_existing.actor_id <> auth.uid()
      or v_existing.owner_id <> p_user_id
      or v_existing.asset_code <> p_asset_code
      or v_existing.target_minor <> p_target_minor
      or v_existing.reason <> v_reason then
      raise exception 'Referral balance request key was already used for a different update';
    end if;
    return jsonb_build_object(
      'user_id', p_user_id,
      'asset_code', p_asset_code,
      'before_minor', (v_existing.target_minor - v_existing.delta_minor)::text,
      'target_minor', v_existing.target_minor::text,
      'delta_minor', v_existing.delta_minor::text,
      'transaction_id', v_existing.transaction_id
    );
  end if;

  select * into v_profile
  from public.profiles
  where id = p_user_id
  for update;
  if not found then
    raise exception 'User not found';
  end if;
  if public.currency_for_country(v_profile.country) <> p_asset_code then
    raise exception 'Referral balance must use the user''s account currency';
  end if;

  select coalesce(sum(c.amount_minor), 0) into v_commissions
  from public.referral_commissions c
  join public.ledger_transactions t on t.id = c.qualifying_transaction_id
  where c.referrer_id = p_user_id
    and c.status = 'credited'
    and t.asset_code = p_asset_code;

  select coalesce(sum(a.delta_minor), 0) into v_adjustments
  from public.admin_referral_adjustments a
  where a.owner_id = p_user_id
    and a.asset_code = p_asset_code;

  v_before := v_commissions + v_adjustments;
  v_delta := p_target_minor - v_before;

  if v_delta <> 0 then
    v_kind := case when v_delta > 0 then 'referral_commission' else 'wallet_debit' end;
    v_transaction_id := public.post_ledger(
      p_user_id,
      v_kind,
      p_asset_code,
      v_delta,
      'Administrative referral balance adjustment',
      'admin-referral-balance:' || p_request_id::text
    );
  end if;

  insert into public.admin_referral_adjustments(
    owner_id, asset_code, delta_minor, target_minor, request_id, actor_id, reason, transaction_id
  ) values (
    p_user_id, p_asset_code, v_delta, p_target_minor, p_request_id, auth.uid(), v_reason, v_transaction_id
  ) returning * into v_existing;

  insert into public.audit_log(actor_id, action, entity_type, entity_id, details)
  values (
    auth.uid(),
    'admin_referral_balance_updated',
    'profile',
    p_user_id,
    jsonb_build_object(
      'asset_code', p_asset_code,
      'referral_before_minor', v_before,
      'referral_target_minor', p_target_minor,
      'adjustment_delta_minor', v_delta,
      'transaction_id', v_transaction_id,
      'request_id', p_request_id,
      'reason', v_reason
    )
  );

  return jsonb_build_object(
    'user_id', p_user_id,
    'asset_code', p_asset_code,
    'before_minor', v_before::text,
    'target_minor', p_target_minor::text,
    'delta_minor', v_delta::text,
    'transaction_id', v_transaction_id
  );
end;
$$;

revoke all on function public.admin_set_referral_balance(uuid,bigint,text,text,uuid) from public, anon;
grant execute on function public.admin_set_referral_balance(uuid,bigint,text,text,uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Admin-created investments now debit the wallet by default and credit the
-- referral commission after the wallet funding entry has been posted.
-- ---------------------------------------------------------------------------
drop function if exists public.admin_create_investment(uuid, uuid, bigint, uuid);

create or replace function public.admin_create_investment(
  p_user_id uuid,
  p_plan_id uuid,
  p_principal_minor bigint,
  p_request_id uuid,
  p_funding_method text default 'wallet_debit'
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_profile public.profiles;
  v_plan public.investment_plans;
  v_existing public.investments;
  v_investment_id uuid;
  v_transaction_id uuid;
  v_now timestamptz := now();
  v_funding text := lower(btrim(coalesce(p_funding_method, 'wallet_debit')));
  v_referral jsonb;
begin
  if not public.has_admin_role(array['super_admin','finance']) then
    raise exception 'Finance administrator access required';
  end if;
  if p_user_id is null or p_plan_id is null or p_request_id is null then
    raise exception 'Invalid admin investment request';
  end if;
  if p_principal_minor is null or p_principal_minor <= 0 then
    raise exception 'Investment amount must be greater than zero';
  end if;
  if v_funding not in ('wallet_debit', 'no_wallet_debit') then
    raise exception 'Unsupported investment funding method';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('admin-investment:' || p_request_id::text, 0));
  select * into v_existing
  from public.investments
  where admin_request_id = p_request_id
  for update;
  if found then
    if v_existing.created_by is distinct from auth.uid()
      or v_existing.owner_id is distinct from p_user_id
      or v_existing.plan_id is distinct from p_plan_id
      or v_existing.principal_minor is distinct from p_principal_minor
      or v_existing.admin_funding_method is distinct from v_funding then
      raise exception 'Investment request key was already used for a different request';
    end if;
    select t.id into v_transaction_id
    from public.ledger_transactions t
    where t.idempotency_key = 'investment:' || v_existing.id::text;
    v_referral := public.credit_referral_commission(v_existing.id);
    return jsonb_build_object(
      'investment_id', v_existing.id,
      'principal_minor', v_existing.principal_minor,
      'asset_code', v_existing.asset_code,
      'status', v_existing.status,
      'creation_source', v_existing.creation_source,
      'funding_method', v_existing.admin_funding_method,
      'wallet_debited', v_existing.admin_funding_method = 'wallet_debit',
      'transaction_id', v_transaction_id,
      'referral', v_referral
    );
  end if;

  select * into v_profile
  from public.profiles
  where id = p_user_id
  for update;
  if not found then
    raise exception 'User not found';
  end if;

  select * into v_plan
  from public.investment_plans
  where id = p_plan_id and active = true
  for share;
  if not found then
    raise exception 'Plan is not available';
  end if;
  if v_plan.country_code is not null
    and v_plan.country_code <> upper(btrim(coalesce(v_profile.country, ''))) then
    raise exception 'Plan is not available for this user''s country';
  end if;

  insert into public.investments (
    owner_id, plan_id, principal_minor, asset_code, status, roi_rate_bps,
    roi_interval_hours, activated_at, last_roi_at, next_roi_at, updated_at,
    creation_source, created_by, admin_request_id, admin_funding_method
  ) values (
    p_user_id, p_plan_id, p_principal_minor, v_plan.settlement_asset_code, 'active',
    v_plan.roi_rate_bps, v_plan.roi_interval_hours, v_now, v_now,
    v_now + make_interval(hours => v_plan.roi_interval_hours), v_now,
    'admin', auth.uid(), p_request_id, v_funding
  ) returning id into v_investment_id;

  if v_funding = 'wallet_debit' then
    v_transaction_id := public.post_ledger(
      p_user_id,
      'investment',
      v_plan.settlement_asset_code,
      -p_principal_minor,
      'Admin-created investment in ' || v_plan.name,
      'investment:' || v_investment_id::text
    );
  end if;

  v_referral := public.credit_referral_commission(v_investment_id);

  insert into public.audit_log(actor_id, action, entity_type, entity_id, details)
  values (
    auth.uid(),
    'admin_investment_created',
    'investment',
    v_investment_id,
    jsonb_build_object(
      'user_id', p_user_id,
      'plan_id', p_plan_id,
      'principal_minor', p_principal_minor,
      'asset_code', v_plan.settlement_asset_code,
      'transaction_id', v_transaction_id,
      'creation_source', 'admin',
      'funding_method', v_funding,
      'wallet_debited', v_funding = 'wallet_debit',
      'referral', v_referral
    )
  );

  return jsonb_build_object(
    'investment_id', v_investment_id,
    'principal_minor', p_principal_minor,
    'asset_code', v_plan.settlement_asset_code,
    'status', 'active',
    'creation_source', 'admin',
    'funding_method', v_funding,
    'wallet_debited', v_funding = 'wallet_debit',
    'transaction_id', v_transaction_id,
    'referral', v_referral
  );
end;
$$;

revoke all on function public.admin_create_investment(uuid, uuid, bigint, uuid, text) from public, anon;
grant execute on function public.admin_create_investment(uuid, uuid, bigint, uuid, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Invested-total targets are now ledger backed. Increasing the target moves
-- money out of the available wallet, so principal is never shown twice.
-- ---------------------------------------------------------------------------
alter table public.admin_invested_adjustments
  add column if not exists transaction_id uuid references public.ledger_transactions(id) on delete restrict;

create or replace function public.admin_set_user_invested_total(
  p_user_id uuid,
  p_target_minor bigint,
  p_asset_code text,
  p_request_id uuid
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_profile public.profiles;
  v_existing public.admin_invested_adjustments;
  v_invested_before bigint;
  v_delta bigint;
  v_wallet_adjustment bigint := 0;
  v_transaction_id uuid;
begin
  if not public.has_admin_role(array['super_admin','finance']) then
    raise exception 'Finance administrator access required';
  end if;
  if p_user_id is null or p_request_id is null then
    raise exception 'Invalid invested total update request';
  end if;
  if p_target_minor is null or p_target_minor < 0 then
    raise exception 'Invested total must be zero or greater';
  end if;
  if p_asset_code is null or not exists (
    select 1 from public.supported_currencies c where c.code = p_asset_code
  ) then
    raise exception 'Unsupported account currency';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('admin-invested-total:' || p_request_id::text, 0));
  select * into v_existing
  from public.admin_invested_adjustments
  where request_id = p_request_id
  for update;
  if found then
    if v_existing.actor_id <> auth.uid()
      or v_existing.owner_id <> p_user_id
      or v_existing.asset_code <> p_asset_code
      or v_existing.target_minor <> p_target_minor then
      raise exception 'Invested total request key was already used for a different update';
    end if;
    return jsonb_build_object(
      'user_id', p_user_id,
      'asset_code', p_asset_code,
      'invested_before_minor', (v_existing.target_minor - v_existing.delta_minor)::text,
      'target_minor', v_existing.target_minor::text,
      'delta_minor', v_existing.delta_minor::text,
      'wallet_adjustment_minor', (-v_existing.delta_minor)::text,
      'transaction_id', v_existing.transaction_id
    );
  end if;

  select * into v_profile
  from public.profiles
  where id = p_user_id
  for update;
  if not found then
    raise exception 'User not found';
  end if;
  if public.currency_for_country(v_profile.country) <> p_asset_code then
    raise exception 'Invested total must use the user''s account currency';
  end if;

  select
    coalesce((
      select sum(i.principal_minor)
      from public.investments i
      where i.owner_id = p_user_id
        and i.asset_code = p_asset_code
        and i.status = 'active'
    ), 0)
    + coalesce((
      select sum(a.delta_minor)
      from public.admin_invested_adjustments a
      where a.owner_id = p_user_id
        and a.asset_code = p_asset_code
        and a.transaction_id is not null
    ), 0)
  into v_invested_before;

  v_delta := p_target_minor - v_invested_before;

  if v_delta > 0 then
    v_wallet_adjustment := -v_delta;
    v_transaction_id := public.post_ledger(
      p_user_id,
      'wallet_debit',
      p_asset_code,
      v_wallet_adjustment,
      'Admin invested total increase',
      'admin-invested-total:' || p_request_id::text
    );
  elsif v_delta < 0 then
    v_wallet_adjustment := -v_delta;
    v_transaction_id := public.post_ledger(
      p_user_id,
      'wallet_credit',
      p_asset_code,
      v_wallet_adjustment,
      'Admin invested total decrease',
      'admin-invested-total:' || p_request_id::text
    );
  end if;

  insert into public.admin_invested_adjustments(
    owner_id, asset_code, delta_minor, target_minor, request_id, actor_id, transaction_id
  ) values (
    p_user_id, p_asset_code, v_delta, p_target_minor, p_request_id, auth.uid(), v_transaction_id
  );

  insert into public.audit_log(actor_id, action, entity_type, entity_id, details)
  values (
    auth.uid(),
    'admin_invested_total_updated',
    'profile',
    p_user_id,
    jsonb_build_object(
      'asset_code', p_asset_code,
      'invested_before_minor', v_invested_before,
      'invested_target_minor', p_target_minor,
      'adjustment_delta_minor', v_delta,
      'wallet_adjustment_minor', v_wallet_adjustment,
      'transaction_id', v_transaction_id,
      'request_id', p_request_id
    )
  );

  return jsonb_build_object(
    'user_id', p_user_id,
    'asset_code', p_asset_code,
    'invested_before_minor', v_invested_before::text,
    'target_minor', p_target_minor::text,
    'delta_minor', v_delta::text,
    'wallet_adjustment_minor', v_wallet_adjustment::text,
    'transaction_id', v_transaction_id
  );
end;
$$;

revoke all on function public.admin_set_user_invested_total(uuid,bigint,text,uuid) from public, anon;
grant execute on function public.admin_set_user_invested_total(uuid,bigint,text,uuid) to authenticated;

-- Keep this helper consistent with the ledger-backed totals above so any
-- remaining caller cannot re-introduce the legacy double count.
create or replace function public.admin_user_invested_adjustment_totals(p_user_ids uuid[])
returns table(owner_id uuid, asset_code text, delta_minor bigint)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_admin() then
    raise exception 'Administrator access required';
  end if;
  return query
  select a.owner_id, a.asset_code, sum(a.delta_minor)::bigint
  from public.admin_invested_adjustments a
  where a.owner_id = any(coalesce(p_user_ids, array[]::uuid[]))
    and a.transaction_id is not null
  group by a.owner_id, a.asset_code;
end;
$$;

revoke all on function public.admin_user_invested_adjustment_totals(uuid[]) from public, anon;
grant execute on function public.admin_user_invested_adjustment_totals(uuid[]) to authenticated;

-- ---------------------------------------------------------------------------
-- Admin user list: include ledger-backed invested and referral adjustments.
-- ---------------------------------------------------------------------------
create or replace function public.admin_list_users(
  p_search text default '',
  p_status text default 'All users',
  p_limit integer default 50,
  p_offset integer default 0
)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_total integer;
  v_rows jsonb;
begin
  if not public.is_admin() then
    raise exception 'Administrator access required';
  end if;

  select count(*) into v_total
  from public.profiles p
  join auth.users u on u.id = p.id
  where (coalesce(p_search, '') = ''
      or p.full_name ilike '%' || p_search || '%'
      or u.email ilike '%' || p_search || '%'
      or p.id::text = p_search)
    and (coalesce(p_status, 'All users') in ('All users', '')
      or lower(p.status::text) = lower(p_status)
      or (p_status = 'Verified' and p.verification_status = 'verified')
      or (p_status = 'Pending verification' and p.verification_status <> 'verified'));

  select jsonb_agg(jsonb_build_object(
    'id', p.id,
    'name', coalesce(nullif(p.full_name, ''), split_part(p.email, '@', 1), 'Member'),
    'email', p.email,
    'country', p.country,
    'phone', p.phone,
    'status', p.status,
    'verification_status', p.verification_status,
    'referral_code', p.referral_code,
    'role', p.role,
    'created_at', p.created_at,
    'balance_asset_code', amounts.asset_code,
    'balance_minor', amounts.balance_minor::text,
    'invested_minor', amounts.invested_minor::text,
    'bonus_minor', amounts.bonus_minor::text,
    'referral_minor', amounts.referral_minor::text,
    'portfolio_minor', (amounts.balance_minor + amounts.invested_minor)::text
  ) order by p.created_at desc) into v_rows
  from (
    select p.id, p.full_name, p.country, p.phone, p.status, p.verification_status,
           p.referral_code, p.created_at, u.email, ar.role
    from public.profiles p
    join auth.users u on u.id = p.id
    left join public.admin_roles ar on ar.user_id = p.id
    where (coalesce(p_search, '') = ''
        or p.full_name ilike '%' || p_search || '%'
        or u.email ilike '%' || p_search || '%'
        or p.id::text = p_search)
      and (coalesce(p_status, 'All users') in ('All users', '')
        or lower(p.status::text) = lower(p_status)
        or (p_status = 'Verified' and p.verification_status = 'verified')
        or (p_status = 'Pending verification' and p.verification_status <> 'verified'))
    order by p.created_at desc
    limit greatest(1, least(coalesce(p_limit, 50), 200))
    offset greatest(0, coalesce(p_offset, 0))
  ) p
  cross join lateral (
    select public.currency_for_country(p.country) as asset_code
  ) preferred
  cross join lateral (
    select
      preferred.asset_code,
      coalesce((
        select sum(le.amount_minor)
        from public.asset_accounts aa
        join public.ledger_entries le on le.account_id = aa.id
        where aa.owner_id = p.id and aa.asset_code = preferred.asset_code
      ), 0) as balance_minor,
      coalesce((
        select sum(i.principal_minor)
        from public.investments i
        where i.owner_id = p.id
          and i.asset_code = preferred.asset_code
          and i.status = 'active'
      ), 0)
      + coalesce((
        select sum(a.delta_minor)
        from public.admin_invested_adjustments a
        where a.owner_id = p.id
          and a.asset_code = preferred.asset_code
          and a.transaction_id is not null
      ), 0) as invested_minor,
      coalesce((
        select sum(le.amount_minor)
        from public.asset_accounts aa
        join public.ledger_entries le on le.account_id = aa.id
        join public.ledger_transactions t on t.id = le.transaction_id
        where aa.owner_id = p.id
          and aa.asset_code = preferred.asset_code
          and t.status = 'completed'
          and t.kind::text in ('bonus_credit','bonus_debit')
      ), 0) as bonus_minor,
      coalesce((
        select sum(c.amount_minor)
        from public.referral_commissions c
        join public.ledger_transactions t on t.id = c.qualifying_transaction_id
        where c.referrer_id = p.id
          and c.status = 'credited'
          and t.asset_code = preferred.asset_code
      ), 0)
      + coalesce((
        select sum(a.delta_minor)
        from public.admin_referral_adjustments a
        where a.owner_id = p.id
          and a.asset_code = preferred.asset_code
          and a.transaction_id is not null
      ), 0) as referral_minor
  ) amounts;

  return jsonb_build_object('total', v_total, 'rows', coalesce(v_rows, '[]'::jsonb));
end;
$$;

revoke all on function public.admin_list_users(text,text,integer,integer) from public;
grant execute on function public.admin_list_users(text,text,integer,integer) to authenticated;

-- ---------------------------------------------------------------------------
-- Member referral summary: include admin referral balance adjustments.
-- ---------------------------------------------------------------------------
create or replace function public.member_referral_summary()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'direct_referrals', (
      select count(*) from public.profiles p where p.referred_by = auth.uid()
    ),
    'qualifying_referrals', (
      select count(*) from public.referral_commissions c
      where c.referrer_id = auth.uid() and c.status in ('credited','pending')
    ),
    'credited_minor', coalesce((
      select sum(c.amount_minor)
      from public.referral_commissions c
      join public.ledger_transactions t on t.id = c.qualifying_transaction_id
      where c.referrer_id = auth.uid() and c.status = 'credited'
        and t.asset_code = public.currency_for_country((
          select p.country from public.profiles p where p.id = auth.uid()
        ))
    ), 0) + coalesce((
      select sum(a.delta_minor)
      from public.admin_referral_adjustments a
      where a.owner_id = auth.uid()
        and a.asset_code = public.currency_for_country((
          select p.country from public.profiles p where p.id = auth.uid()
        ))
    ), 0),
    'adjustment_minor', coalesce((
      select sum(a.delta_minor)
      from public.admin_referral_adjustments a
      where a.owner_id = auth.uid()
        and a.asset_code = public.currency_for_country((
          select p.country from public.profiles p where p.id = auth.uid()
        ))
    ), 0),
    'pending_minor', coalesce((
      select sum(c.amount_minor)
      from public.referral_commissions c
      join public.ledger_transactions t on t.id = c.qualifying_transaction_id
      where c.referrer_id = auth.uid() and c.status = 'pending'
        and t.asset_code = public.currency_for_country((
          select p.country from public.profiles p where p.id = auth.uid()
        ))
    ), 0),
    'credited_by_asset', coalesce((
      select jsonb_object_agg(totals.asset_code, totals.amount_minor::text)
      from (
        select parts.asset_code, sum(parts.amount_minor) as amount_minor
        from (
          select t.asset_code, c.amount_minor
          from public.referral_commissions c
          join public.ledger_transactions t on t.id = c.qualifying_transaction_id
          where c.referrer_id = auth.uid() and c.status = 'credited'
          union all
          select a.asset_code, a.delta_minor
          from public.admin_referral_adjustments a
          where a.owner_id = auth.uid()
        ) parts
        group by parts.asset_code
      ) totals
    ), '{}'::jsonb),
    'pending_by_asset', coalesce((
      select jsonb_object_agg(totals.asset_code, totals.amount_minor::text)
      from (
        select t.asset_code, sum(c.amount_minor) as amount_minor
        from public.referral_commissions c
        join public.ledger_transactions t on t.id = c.qualifying_transaction_id
        where c.referrer_id = auth.uid() and c.status = 'pending'
        group by t.asset_code
      ) totals
    ), '{}'::jsonb),
    'commission_rows', coalesce((
      select jsonb_agg(activity.entry order by activity.created_at desc)
      from (
        select jsonb_build_object(
          'id', c.id,
          'amount_minor', c.amount_minor::text,
          'asset_code', t.asset_code,
          'status', c.status,
          'source', c.source,
          'created_at', c.created_at
        ) as entry, c.created_at
        from public.referral_commissions c
        join public.ledger_transactions t on t.id = c.qualifying_transaction_id
        where c.referrer_id = auth.uid()
        union all
        select jsonb_build_object(
          'id', a.id,
          'amount_minor', a.delta_minor::text,
          'asset_code', a.asset_code,
          'status', 'credited',
          'source', 'admin_adjustment',
          'created_at', a.created_at
        ) as entry, a.created_at
        from public.admin_referral_adjustments a
        where a.owner_id = auth.uid()
          and a.delta_minor <> 0
      ) activity
    ), '[]'::jsonb)
  );
$$;

revoke all on function public.member_referral_summary() from public;
grant execute on function public.member_referral_summary() to authenticated;

-- ---------------------------------------------------------------------------
-- Keep automatic ROI running every minute. The DO block tolerates projects
-- where pg_cron is not enabled instead of failing the migration.
-- ---------------------------------------------------------------------------
create extension if not exists pg_cron with schema pg_catalog;

do $$
declare
  v_job_id bigint;
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    begin
      for v_job_id in
        select jobid from cron.job where jobname = 'linkbonus-process-due-roi'
      loop
        perform cron.unschedule(v_job_id);
      end loop;
      perform cron.schedule(
        'linkbonus-process-due-roi',
        '* * * * *',
        'select public.process_due_roi(100);'
      );
    exception when others then
      raise notice 'Could not schedule automatic ROI: %', sqlerrm;
    end;
  end if;
end;
$$;
