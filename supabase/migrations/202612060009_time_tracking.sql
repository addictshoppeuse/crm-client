-- Dovozo clients : suivi du temps de travail.
-- Catégories libres au niveau de l'organisation, saisies personnelles.
-- Les saisies de temps ne sont pas auditées : audit_log est lisible par les
-- administrateurs, et les heures d'une personne lui appartiennent.

create table public.time_categories (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  label text not null check (char_length(label) between 1 and 60),
  color text not null default '#E35D2B' check (char_length(color) <= 20),
  is_prospection boolean not null default false,
  position integer not null default 0,
  archived boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (organization_id, label)
);

create table public.time_entries (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  category_id uuid not null references public.time_categories(id) on delete restrict,
  prospect_id uuid references public.prospects(id) on delete set null,
  entry_date date not null,
  minutes integer not null check (minutes > 0 and minutes <= 1440),
  note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index time_entries_user_date_idx
  on public.time_entries(organization_id, user_id, entry_date desc);
create index time_entries_prospect_idx
  on public.time_entries(prospect_id) where prospect_id is not null;
create index time_categories_org_idx
  on public.time_categories(organization_id, position);

create trigger time_categories_identity before insert or update on public.time_categories
  for each row execute function public.set_record_identity();
create trigger time_categories_touch before update on public.time_categories
  for each row execute function public.touch_updated_at();
create trigger time_entries_identity before insert or update on public.time_entries
  for each row execute function public.set_record_identity();
create trigger time_entries_touch before update on public.time_entries
  for each row execute function public.touch_updated_at();

alter table public.time_categories enable row level security;
alter table public.time_entries enable row level security;

-- Catégories : partagées par l'organisation, suppression réservée aux admins.
create policy time_categories_select_active_member on public.time_categories
for select to authenticated using (public.is_active_member(organization_id));
create policy time_categories_insert_active_member on public.time_categories
for insert to authenticated
with check (organization_id = public.current_organization_id() and public.is_active_member(organization_id));
create policy time_categories_update_active_member on public.time_categories
for update to authenticated using (public.is_active_member(organization_id))
with check (organization_id = public.current_organization_id() and public.is_active_member(organization_id));
create policy time_categories_delete_admin on public.time_categories
for delete to authenticated
using (public.is_active_member(organization_id) and public.current_app_role() = 'admin');

-- Saisies : strictement personnelles, sur le modèle de user_preferences_own_rows.
create policy time_entries_own_rows on public.time_entries
for all to authenticated
using (user_id = auth.uid() and public.is_active_member(organization_id))
with check (user_id = auth.uid() and organization_id = public.current_organization_id());

grant select, insert, update, delete on public.time_categories to authenticated;
grant select, insert, update, delete on public.time_entries to authenticated;

-- Totaux mensuels : évite de charger tout l'historique dans le navigateur.
create or replace view public.monthly_time_totals
with (security_invoker = true) as
  select organization_id,
         user_id,
         date_trunc('month', entry_date)::date as period_month,
         category_id,
         sum(minutes)::bigint as minutes
  from public.time_entries
  group by organization_id, user_id, date_trunc('month', entry_date)::date, category_id;

grant select on public.monthly_time_totals to authenticated;

-- Restauration : sans cela, le "delete from prospects" ci-dessous detacherait
-- definitivement chaque saisie de temps de son client (on delete set null).
-- Reprise mot pour mot de 202609200008_contact_role.sql, augmentee de la
-- memorisation puis du retablissement des liens.
create or replace function public.restore_organization_backup(payload jsonb)
returns jsonb language plpgsql security definer set search_path = public, auth as $$
declare
  org_id uuid := public.current_organization_id();
  prospect_row jsonb; activity_row jsonb; history_row jsonb;
  prospect_count integer; activity_count integer; history_count integer;
  saved_time_links jsonb;
begin
  if org_id is null or public.current_app_role() <> 'admin' then
    raise exception 'Administrator membership required' using errcode = '42501';
  end if;
  if payload->>'format' <> 'dovozo-clients' or coalesce((payload->>'version')::integer, 0) <> 1 then
    raise exception 'Unsupported backup format' using errcode = '22023';
  end if;
  if jsonb_typeof(payload->'prospects') <> 'array'
     or jsonb_typeof(payload->'activities') <> 'array'
     or jsonb_typeof(payload->'statusHistory') <> 'array' then
    raise exception 'Backup collections must be arrays' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_array_elements(payload->'prospects') p
    where jsonb_typeof(p) <> 'object'
       or nullif(btrim(p->>'company'), '') is null
       or p->>'priority' not in ('Faible','Normale','Haute')
       or p->>'status' not in ('Identifié','Contacté','Relancé','Call prévu','Proposition','Gagné','Perdu','À recontacter')
       or nullif(p->>'id','') is null
  ) then raise exception 'Invalid prospect row' using errcode = '22023'; end if;
  if (select count(*) from jsonb_array_elements(payload->'prospects')) <>
     (select count(distinct p->>'id') from jsonb_array_elements(payload->'prospects') p) then
    raise exception 'Duplicate prospect id' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_array_elements((payload->'activities') || (payload->'statusHistory')) r
    where not exists (select 1 from jsonb_array_elements(payload->'prospects') p where p->>'id' = r->>'prospect_id')
  ) then raise exception 'Orphan history row' using errcode = '22023'; end if;

  -- Liens saisie de temps -> prospect, avant la suppression.
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'prospect_id', prospect_id)), '[]'::jsonb)
    into saved_time_links
    from public.time_entries
   where organization_id = org_id and prospect_id is not null;

  delete from public.prospects where organization_id = org_id;

  for prospect_row in select value from jsonb_array_elements(payload->'prospects') loop
    insert into public.prospects(
      id, organization_id, company, contact_name, contact_role, email, phone, status, priority, notes, competitor,
      owner_id, contact_date, followup_date, reminder_date, next_meeting, contract_end, source_order, created_by, updated_by
    ) values (
      (prospect_row->>'id')::uuid, org_id, prospect_row->>'company', coalesce(prospect_row->>'contact_name',''), coalesce(prospect_row->>'contact_role',''),
      coalesce(prospect_row->>'email',''), coalesce(prospect_row->>'phone',''), prospect_row->>'status', prospect_row->>'priority',
      coalesce(prospect_row->>'notes',''), coalesce(prospect_row->>'competitor',''),
      nullif(prospect_row->>'owner_id','')::uuid, nullif(prospect_row->>'contact_date','')::date,
      nullif(prospect_row->>'followup_date','')::date, nullif(prospect_row->>'reminder_date','')::date,
      nullif(prospect_row->>'next_meeting','')::date, nullif(prospect_row->>'contract_end','')::date, coalesce((prospect_row->>'source_order')::integer,0), auth.uid(), auth.uid()
    );
  end loop;

  -- Retablissement des liens : les identifiants de prospects sont preserves.
  update public.time_entries te
     set prospect_id = (l->>'prospect_id')::uuid
    from jsonb_array_elements(saved_time_links) l
   where te.id = (l->>'id')::uuid
     and te.organization_id = org_id
     and exists (select 1 from public.prospects p where p.id = (l->>'prospect_id')::uuid);

  for activity_row in select value from jsonb_array_elements(payload->'activities') loop
    insert into public.activities(id, organization_id, prospect_id, activity_type, note, happened_at, actor_id)
    values ((activity_row->>'id')::uuid, org_id, (activity_row->>'prospect_id')::uuid,
      coalesce(activity_row->>'activity_type','Note'), coalesce(activity_row->>'note',''),
      coalesce(nullif(activity_row->>'happened_at','')::timestamptz, now()), auth.uid());
  end loop;

  for history_row in select value from jsonb_array_elements(payload->'statusHistory') loop
    insert into public.status_history(id, organization_id, prospect_id, from_status, to_status, changed_at, actor_id)
    values ((history_row->>'id')::uuid, org_id, (history_row->>'prospect_id')::uuid,
      history_row->>'from_status', history_row->>'to_status',
      coalesce(nullif(history_row->>'changed_at','')::timestamptz, now()), auth.uid());
  end loop;

  prospect_count := jsonb_array_length(payload->'prospects');
  activity_count := jsonb_array_length(payload->'activities');
  history_count := jsonb_array_length(payload->'statusHistory');
  return jsonb_build_object('prospects', prospect_count, 'activities', activity_count, 'statusHistory', history_count);
end $$;

revoke all on function public.restore_organization_backup(jsonb) from public;
grant execute on function public.restore_organization_backup(jsonb) to authenticated;
