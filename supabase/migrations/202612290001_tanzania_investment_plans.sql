insert into public.investment_plans (
  name, minimum_minor, maximum_minor, roi_rate_bps, roi_interval_hours,
  duration_days, active, settlement_asset_code, country_code,
  performance_methodology, risk_disclosure, updated_at
)
values
  ('TZS 100,000',     10000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 200,000',     20000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 300,000',     30000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 400,000',     40000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 500,000',     50000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 600,000',     60000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 700,000',     70000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 800,000',     80000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 900,000',     90000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 1,000,000',  100000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 2,000,000',  200000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 3,000,000',  300000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 4,000,000',  400000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 5,000,000',  500000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 6,000,000',  600000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 7,000,000',  700000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 8,000,000',  800000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 9,000,000',  900000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now()),
  ('TZS 10,000,000',1000000000,      null, 500, 24, 30, true, 'TZS', 'TZ', '5% daily income calculated from your active principal every 24 hours.', '', now())
on conflict (name) do update set
  minimum_minor = excluded.minimum_minor,
  maximum_minor = excluded.maximum_minor,
  roi_rate_bps = excluded.roi_rate_bps,
  roi_interval_hours = excluded.roi_interval_hours,
  duration_days = excluded.duration_days,
  active = true,
  settlement_asset_code = 'TZS',
  country_code = 'TZ',
  performance_methodology = excluded.performance_methodology,
  risk_disclosure = excluded.risk_disclosure,
  updated_at = now();
