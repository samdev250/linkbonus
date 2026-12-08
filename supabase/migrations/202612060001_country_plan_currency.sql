create or replace function public.validate_investment_plan_country_currency()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_country_currency text;
begin
  if nullif(btrim(coalesce(new.country_code, '')), '') is null then
    return new;
  end if;

  select m.currency_code into v_country_currency
  from public.country_currency_map m
  where m.country_code = upper(btrim(new.country_code));

  if v_country_currency is not null
    and upper(btrim(new.settlement_asset_code)) <> v_country_currency then
    raise exception 'Settlement currency must be % for %', v_country_currency, upper(btrim(new.country_code));
  end if;
  return new;
end;
$$;

drop trigger if exists investment_plans_validate_country_currency on public.investment_plans;
create trigger investment_plans_validate_country_currency
before insert or update of country_code, settlement_asset_code
on public.investment_plans
for each row execute function public.validate_investment_plan_country_currency();
