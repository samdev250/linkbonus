create or replace function public.admin_created_investment_referral()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.credit_referral_commission(new.id);
  return new;
end;
$$;

revoke all on function public.admin_created_investment_referral() from public, anon, authenticated;

create trigger admin_created_investment_referral
after insert on public.investments
for each row
when (new.creation_source = 'admin' and new.status = 'active')
execute function public.admin_created_investment_referral();

create or replace function public.accept_invitation(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_invitation public.invitations;
  v_invitee public.profiles;
  v_email text;
  v_investment_id uuid;
  v_commission jsonb;
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;
  select lower(u.email) into v_email
  from auth.users u
  where u.id = auth.uid();
  select * into v_invitation
  from public.invitations i
  where i.token = p_token
  for update;
  if not found then
    raise exception 'Invitation not found';
  end if;
  if v_invitation.inviter_id = auth.uid() then
    raise exception 'You cannot accept your own invitation';
  end if;
  if v_invitation.status = 'accepted'
    and v_invitation.invitee_id is distinct from auth.uid() then
    raise exception 'Invitation was already accepted by another account';
  end if;
  if v_invitation.status not in ('pending','accepted') then
    raise exception 'Invitation is no longer active';
  end if;
  if v_email is null or lower(v_invitation.email) <> v_email then
    raise exception 'This invitation was sent to a different email address';
  end if;

  select * into v_invitee
  from public.profiles p
  where p.id = auth.uid()
  for update;
  if not found then
    raise exception 'Member profile not found';
  end if;
  if v_invitee.referred_by is not null
    and v_invitee.referred_by <> v_invitation.inviter_id then
    raise exception 'This account is already linked to a different referrer';
  end if;
  if v_invitee.referred_by is null then
    update public.profiles
    set referred_by = v_invitation.inviter_id, updated_at = now()
    where id = auth.uid();
  end if;
  if v_invitation.status = 'pending' then
    update public.invitations
    set status = 'accepted', invitee_id = auth.uid(), accepted_at = now()
    where id = v_invitation.id;
  end if;

  select i.id into v_investment_id
  from public.investments i
  where i.owner_id = auth.uid()
    and i.activated_at is not null
    and i.status in ('active','completed')
  order by i.activated_at, i.created_at
  limit 1;
  if v_investment_id is not null then
    v_commission := public.credit_referral_commission(v_investment_id);
  end if;

  return jsonb_build_object(
    'status', 'accepted',
    'already_accepted', v_invitation.status = 'accepted',
    'commission', v_commission
  );
end;
$$;

revoke all on function public.accept_invitation(text) from public;
grant execute on function public.accept_invitation(text) to authenticated;

create or replace function public.admin_list_referral_candidates(
  p_search text default '',
  p_limit integer default 100
)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_rows jsonb;
begin
  if not public.is_admin() then
    raise exception 'Administrator access required';
  end if;

  select jsonb_agg(jsonb_build_object(
    'invitee_id', candidates.id,
    'invitee_name', coalesce(nullif(candidates.full_name, ''), split_part(candidates.email, '@', 1), 'Member'),
    'invitee_email', candidates.email,
    'has_referrer', candidates.referred_by is not null,
    'referrer_name', coalesce(nullif(referrer.full_name, ''), split_part(referrer_user.email, '@', 1)),
    'asset_code', candidates.asset_code
  ) order by candidates.created_at desc) into v_rows
  from (
    select p.id, p.full_name, p.referred_by, p.created_at, u.email, qualifying.asset_code
    from public.profiles p
    join auth.users u on u.id = p.id
    cross join lateral (
      select i.asset_code
      from public.investments i
      where i.owner_id = p.id
        and i.activated_at is not null
        and i.status in ('active','completed')
      order by i.activated_at, i.created_at
      limit 1
    ) qualifying
    where not exists (
      select 1 from public.referral_commissions c where c.invitee_id = p.id
    )
      and (
        coalesce(p_search, '') = ''
        or p.full_name ilike '%' || p_search || '%'
        or u.email ilike '%' || p_search || '%'
        or p.id::text = p_search
      )
    order by p.created_at desc
    limit greatest(1, least(coalesce(p_limit, 100), 200))
  ) candidates
  left join public.profiles referrer on referrer.id = candidates.referred_by
  left join auth.users referrer_user on referrer_user.id = candidates.referred_by;
  return jsonb_build_object('rows', coalesce(v_rows, '[]'::jsonb));
end;
$$;

revoke all on function public.admin_list_referral_candidates(text,integer) from public;
grant execute on function public.admin_list_referral_candidates(text,integer) to authenticated;

create or replace function public.admin_grant_referral_commission(
  p_invitee_id uuid,
  p_amount_minor bigint,
  p_referral_code text,
  p_reason text,
  p_request_id uuid
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_existing public.referral_commissions;
  v_invitee public.profiles;
  v_referrer public.profiles;
  v_investment public.investments;
  v_qualifying_tx uuid;
  v_credit_tx uuid;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if not public.has_admin_role(array['super_admin','finance']) then
    raise exception 'Finance administrator access required';
  end if;
  if p_invitee_id is null or p_request_id is null then
    raise exception 'Invalid manual referral commission request';
  end if;
  if p_amount_minor is null or p_amount_minor <= 0 then
    raise exception 'Commission amount must be greater than zero';
  end if;
  if v_reason is null or length(v_reason) > 500 then
    raise exception 'A reason of up to 500 characters is required';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('admin-referral:' || p_request_id::text, 0));
  select * into v_existing
  from public.referral_commissions c
  where c.admin_request_id = p_request_id
  for update;
  if found then
    if v_existing.admin_actor_id <> auth.uid()
      or v_existing.invitee_id <> p_invitee_id
      or v_existing.amount_minor <> p_amount_minor
      or v_existing.admin_reason <> v_reason then
      raise exception 'Manual commission request key was already used for a different payout';
    end if;
    return jsonb_build_object(
      'commission_id', v_existing.id,
      'referrer_id', v_existing.referrer_id,
      'invitee_id', v_existing.invitee_id,
      'amount_minor', v_existing.amount_minor,
      'asset_code', (
        select t.asset_code from public.ledger_transactions t
        where t.id = v_existing.qualifying_transaction_id
      ),
      'status', v_existing.status,
      'source', v_existing.source
    );
  end if;

  select * into v_invitee
  from public.profiles p
  where p.id = p_invitee_id
  for update;
  if not found then
    raise exception 'Invitee not found';
  end if;
  if exists (
    select 1 from public.referral_commissions c where c.invitee_id = p_invitee_id
  ) then
    raise exception 'A referral commission has already been recorded for this invitee';
  end if;

  if v_invitee.referred_by is null then
    if nullif(btrim(coalesce(p_referral_code, '')), '') is null then
      raise exception 'Enter the referrer''s referral code because this invitee is not linked to a referrer';
    end if;
    select * into v_referrer
    from public.profiles p
    where p.referral_code = upper(btrim(p_referral_code))
    for share;
    if not found then
      raise exception 'Referrer referral code was not found';
    end if;
    if v_referrer.id = p_invitee_id then
      raise exception 'An invitee cannot be their own referrer';
    end if;
    update public.profiles
    set referred_by = v_referrer.id, updated_at = now()
    where id = p_invitee_id;
  else
    select * into v_referrer
    from public.profiles p
    where p.id = v_invitee.referred_by;
    if nullif(btrim(coalesce(p_referral_code, '')), '') is not null
      and v_referrer.referral_code <> upper(btrim(p_referral_code)) then
      raise exception 'The referral code does not match the invitee''s existing referrer';
    end if;
  end if;

  select * into v_investment
  from public.investments i
  where i.owner_id = p_invitee_id
    and i.activated_at is not null
    and i.status in ('active','completed')
  order by i.activated_at, i.created_at
  limit 1;
  if not found then
    raise exception 'The invitee has no activated investment eligible for referral commission';
  end if;
  select t.id into v_qualifying_tx
  from public.ledger_transactions t
  where t.idempotency_key = 'investment:' || v_investment.id::text
  limit 1;

  v_credit_tx := public.post_ledger(
    v_referrer.id,
    'referral_commission',
    v_investment.asset_code,
    p_amount_minor,
    'Manual referral commission for ' || p_invitee_id::text,
    'admin-referral:' || p_request_id::text
  );
  insert into public.referral_commissions(
    referrer_id, invitee_id, qualifying_transaction_id, rate_bps, amount_minor,
    status, credited_at, source, credit_transaction_id, admin_request_id,
    admin_actor_id, admin_reason
  ) values (
    v_referrer.id, p_invitee_id, coalesce(v_qualifying_tx, v_credit_tx), 0, p_amount_minor,
    'credited', now(), 'admin_manual', v_credit_tx, p_request_id,
    auth.uid(), v_reason
  ) returning * into v_existing;

  insert into public.audit_log(actor_id, action, entity_type, entity_id, details)
  values (
    auth.uid(),
    'admin_referral_commission_granted',
    'referral_commission',
    v_existing.id,
    jsonb_build_object(
      'referrer_id', v_referrer.id,
      'invitee_id', p_invitee_id,
      'amount_minor', p_amount_minor,
      'asset_code', v_investment.asset_code,
      'qualifying_investment_id', v_investment.id,
      'qualifying_transaction_id', coalesce(v_qualifying_tx, v_credit_tx),
      'credit_transaction_id', v_credit_tx,
      'source', 'admin_manual',
      'request_id', p_request_id,
      'attribution_repaired', v_invitee.referred_by is null,
      'reason', v_reason
    )
  );

  return jsonb_build_object(
    'commission_id', v_existing.id,
    'referrer_id', v_referrer.id,
    'invitee_id', p_invitee_id,
    'amount_minor', p_amount_minor,
    'asset_code', v_investment.asset_code,
    'status', 'credited',
    'source', 'admin_manual'
  );
end;
$$;

revoke all on function public.admin_grant_referral_commission(uuid,bigint,text,text,uuid) from public, anon;
grant execute on function public.admin_grant_referral_commission(uuid,bigint,text,text,uuid) to authenticated;
