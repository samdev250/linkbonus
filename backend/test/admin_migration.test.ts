import assert from 'node:assert/strict';
import test from 'node:test';
import { readFile } from 'node:fs/promises';

const migrationPath = new URL('../../supabase/migrations/202612020001_admin_investment_funding_and_referrals.sql', import.meta.url);

test('admin investment migration defaults wallet debit and credits referral after ledger creation', async () => {
  const sql = await readFile(migrationPath, 'utf8');
  assert.match(sql, /p_funding_method text default 'wallet_debit'/);
  assert.match(sql, /'investment:' \|\| v_investment_id::text/);
  assert.match(sql, /v_referral := public\.credit_referral_commission\(v_investment_id\)/);
  assert.doesNotMatch(sql, /create trigger admin_created_investment_referral/);
});

test('migration ledger-backs invested and referral adjustments', async () => {
  const sql = await readFile(migrationPath, 'utf8');
  assert.match(sql, /create table if not exists public\.admin_referral_adjustments/);
  assert.match(sql, /alter table public\.admin_invested_adjustments\s+add column if not exists transaction_id/);
  assert.match(sql, /and a\.transaction_id is not null/);
});

test('ROI scheduling is exception tolerant and runs every minute', async () => {
  const sql = await readFile(migrationPath, 'utf8');
  assert.match(sql, /create extension if not exists pg_cron/);
  assert.match(sql, /\*\s+\*\s+\*\s+\*\s+\*/);
  assert.match(sql, /exception when others then/);
});
