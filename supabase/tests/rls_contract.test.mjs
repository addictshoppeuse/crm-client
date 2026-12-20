import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const migration = new URL('../migrations/202609190002_rls_and_audit.sql', import.meta.url)

test('RLS distinguishes active members, administrators and personal preferences', async () => {
  const sql = await readFile(migration, 'utf8')
  assert.match(sql, /prospects_select_active_member/i)
  assert.match(sql, /prospects_delete_admin/i)
  assert.match(sql, /memberships_admin_manage/i)
  assert.match(sql, /user_preferences_own_rows/i)
  assert.match(sql, /current_app_role\(\) = 'admin'/i)
  assert.doesNotMatch(sql, /using\s*\(\s*true\s*\)/i)
})

test('audit records and restore RPC are server-controlled', async () => {
  const sql = await readFile(migration, 'utf8')
  assert.match(sql, /create or replace function public\.record_audit_event\(\)/i)
  assert.match(sql, /create or replace function public\.restore_organization_backup\(payload jsonb\)/i)
  assert.match(sql, /jsonb_typeof\(payload->'prospects'\) <> 'array'/i)
  assert.match(sql, /revoke all on function public\.restore_organization_backup\(jsonb\) from public/i)
  assert.match(sql, /grant execute on function public\.restore_organization_backup\(jsonb\) to authenticated/i)
})

test('markets is readable by members and writable by admins only', async () => {
  const sql = await readFile(new URL('../migrations/202612080015_markets.sql', import.meta.url), 'utf8')
  assert.match(sql, /create policy markets_select_active_member[^;]*using \(public\.is_active_member\(organization_id\)\)/i)
  assert.match(sql, /create policy markets_insert_admin[^;]*current_app_role\(\) = 'admin'/i)
  assert.match(sql, /create policy markets_update_admin[^;]*current_app_role\(\) = 'admin'/i)
  assert.match(sql, /create policy markets_delete_admin[^;]*current_app_role\(\) = 'admin'/i)
  assert.match(sql, /grant select, insert, update, delete on public\.markets to authenticated/i)
})

test('message templates are shared content, deletable by admins only', async () => {
  const sql = await readFile(new URL('../migrations/202612200017_message_templates.sql', import.meta.url), 'utf8')
  assert.match(sql, /create policy message_templates_select_active_member[^;]*using \(public\.is_active_member\(organization_id\)\)/i)
  assert.match(sql, /create policy message_templates_insert_active_member[^;]*current_organization_id\(\)/i)
  assert.match(sql, /create policy message_templates_update_active_member[^;]*current_organization_id\(\)/i)
  assert.match(sql, /create policy message_templates_delete_admin[^;]*current_app_role\(\) = 'admin'/i)
  assert.match(sql, /grant select, insert, update, delete on public\.message_templates to authenticated/i)
})

test('a recorded send only ever changes by its reply', async () => {
  const sql = await readFile(new URL('../migrations/202612200018_template_sends.sql', import.meta.url), 'utf8')
  assert.match(sql, /grant select, insert, delete on public\.template_sends to authenticated/i)
  assert.match(sql, /grant update \(replied_at\) on public\.template_sends to authenticated/i)
  assert.match(sql, /create policy template_sends_insert_active_member[^;]*user_id = auth\.uid\(\)/i)
  assert.match(sql, /create policy template_sends_delete_admin[^;]*current_app_role\(\) = 'admin'/i)
})

test('objectives stay personal once they carry a market', async () => {
  const sql = await readFile(new URL('../migrations/202612200019_objectives_market.sql', import.meta.url), 'utf8')
  assert.match(sql, /create policy objectives_own_rows[^;]*using \(user_id = auth\.uid\(\) and public\.is_active_member\(organization_id\)\)/i)
  assert.match(sql, /create policy objectives_own_rows[^;]*with check \(user_id = auth\.uid\(\) and organization_id = public\.current_organization_id\(\)/i)
})
