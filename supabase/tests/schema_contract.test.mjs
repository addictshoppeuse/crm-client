import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const migration = new URL('../migrations/202609190001_team_schema.sql', import.meta.url)

test('the team schema defines every tenant table with RLS', async () => {
  const sql = await readFile(migration, 'utf8')
  const tables = ['organizations', 'memberships', 'prospects', 'activities', 'status_history', 'organization_settings', 'user_preferences', 'audit_log']
  for (const table of tables) {
    assert.match(sql, new RegExp(`create table public\\.${table}\\b`, 'i'), `${table} is missing`)
    assert.match(sql, new RegExp(`alter table public\\.${table} enable row level security`, 'i'), `${table} has no RLS`)
  }
  assert.match(sql, /create type public\.app_role as enum \('admin', 'collaborator'\)/i)
  assert.match(sql, /unique \(organization_id, user_id\)/i)
  assert.match(sql, /revoke all on all tables in schema public from anon/i)
})

test('identity fields are derived server-side and immutable', async () => {
  const sql = await readFile(migration, 'utf8')
  assert.match(sql, /create or replace function public\.set_record_identity\(\)/i)
  assert.match(sql, /new\.organization_id := public\.current_organization_id\(\)/i)
  assert.match(sql, /organization_id is immutable/i)
  assert.match(sql, /created_by is immutable/i)
})

const marketsMigration = new URL('../migrations/202612080015_markets.sql', import.meta.url)

test('markets is a tenant table with RLS and a case-insensitive unique label', async () => {
  const sql = await readFile(marketsMigration, 'utf8')
  assert.match(sql, /create table public\.markets\b/i)
  assert.match(sql, /alter table public\.markets enable row level security/i)
  assert.match(sql, /unique index markets_org_label_idx[^;]*lower\(label\)/i)
  assert.match(sql, /currency text not null default 'EUR'/i)
  assert.match(sql, /archived boolean not null default false/i)
  assert.match(sql, /create trigger markets_identity/i)
  assert.match(sql, /create trigger markets_touch/i)
  assert.match(sql, /create trigger markets_audit/i)
})

test('prospects and preferences carry the market', async () => {
  const sql = await readFile(marketsMigration, 'utf8')
  assert.match(sql, /add column if not exists market_id uuid references public\.markets\(id\) on delete set null/i)
  assert.match(sql, /add column if not exists market_scope text/i)
})

test('the restore accepts both backup formats and carries the market', async () => {
  const sql = await readFile(marketsMigration, 'utf8')
  assert.match(sql, /create or replace function public\.restore_organization_backup\(payload jsonb\)/i)
  assert.match(sql, /not in \(1, 2\)/i)
  assert.match(sql, /insert into public\.markets/i)
  assert.match(sql, /insert into public\.prospects\([^;]*market_id[^;]*\) values/i)
  assert.match(sql, /saved_subscriptions/i)
  assert.match(sql, /saved_commissions/i)
})

const templatesMigration = new URL('../migrations/202612200017_message_templates.sql', import.meta.url)

test('message templates are a tenant table with a closed set of moments', async () => {
  const sql = await readFile(templatesMigration, 'utf8')
  assert.match(sql, /create table public\.message_templates\b/i)
  assert.match(sql, /alter table public\.message_templates enable row level security/i)
  assert.match(sql, /moment in \('prise_de_contact', 'relance', 'proposition'\)/i)
  assert.match(sql, /create trigger message_templates_identity/i)
  assert.match(sql, /create trigger message_templates_touch/i)
  assert.match(sql, /create trigger message_templates_audit/i)
})

test('deleting a market never turns its templates into global ones', async () => {
  const sql = await readFile(templatesMigration, 'utf8')
  assert.match(sql, /market_id uuid references public\.markets\(id\),/i)
})

test('the restore still carries everything and adds the templates', async () => {
  const sql = await readFile(templatesMigration, 'utf8')
  assert.match(sql, /not in \(1, 2\)/i)
  assert.match(sql, /insert into public\.markets/i)
  assert.match(sql, /insert into public\.message_templates/i)
  assert.match(sql, /insert into public\.prospects\([^;]*market_id[^;]*\) values/i)
  assert.match(sql, /saved_subscriptions/i)
  assert.match(sql, /saved_commissions/i)
  assert.match(sql, /saved_time_links/i)
  assert.match(sql, /saved_revenue_links/i)
})

const sendsMigration = new URL('../migrations/202612200018_template_sends.sql', import.meta.url)

test('sends are kept whole by the restore and summed in an invoker view', async () => {
  const sql = await readFile(sendsMigration, 'utf8')
  assert.match(sql, /create table public\.template_sends\b/i)
  assert.match(sql, /alter table public\.template_sends enable row level security/i)
  assert.match(sql, /view public\.template_performance\s+with \(security_invoker = true\)/i)
  assert.match(sql, /into saved_sends[^;]*;\s*delete from public\.prospects/i)
  assert.match(sql, /insert into public\.template_sends[^;]*saved_sends/i)
  for (const kept of ['saved_subscriptions', 'saved_commissions', 'saved_time_links', 'saved_revenue_links']) assert.match(sql, new RegExp(kept, 'i'))
  assert.match(sql, /insert into public\.message_templates/i)
})

test('objectives accept a market only where it can be measured', async () => {
  const sql = await readFile(new URL('../migrations/202612200019_objectives_market.sql', import.meta.url), 'utf8')
  assert.match(sql, /add column market_id uuid references public\.markets\(id\),/i)
  assert.match(sql, /market_id is null or kind not in \('marge', 'heures', 'heures_prospection'\)/i)
  assert.match(sql, /view public\.monthly_market_measures\s+with \(security_invoker = true\)/i)
})
