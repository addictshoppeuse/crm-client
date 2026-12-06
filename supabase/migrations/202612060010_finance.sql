-- Dovozo clients : finances.
-- Deux flux de revenus, tous deux recurrents :
--   1. l'abonnement, lisse mois par mois a partir de la souscription ;
--   2. la commission prelevee sur les collaborations payees.
-- Un client de l'offre gratuite ne paie aucun abonnement mais porte le taux
-- de commission le plus eleve : tout classement par valeur additionne les deux.

create table public.plans (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  label text not null check (char_length(label) between 1 and 60),
  price_monthly numeric(12,2) check (price_monthly >= 0),
  price_yearly numeric(12,2) check (price_yearly >= 0),
  commission_rate numeric(5,2) not null default 0
    check (commission_rate >= 0 and commission_rate <= 100),
  is_custom boolean not null default false,
  position integer not null default 0,
  archived boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (organization_id, label)
);

-- amount_override est exprime dans l'unite de billing_period : le montant
-- reellement facture par periode. Un abonnement annuel a 2490 est donc lisse
-- a 207,50 par mois, pas facture 2490 le mois de la souscription.
create table public.subscriptions (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  prospect_id uuid not null references public.prospects(id) on delete cascade,
  plan_id uuid not null references public.plans(id) on delete restrict,
  billing_period text not null check (billing_period in ('mensuel','annuel')),
  amount_override numeric(12,2) check (amount_override >= 0),
  commission_rate_override numeric(5,2)
    check (commission_rate_override >= 0 and commission_rate_override <= 100),
  started_on date not null,
  ended_on date,
  note text not null default '',
  created_by uuid not null references auth.users(id) on delete restrict,
  updated_by uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (ended_on is null or ended_on >= started_on)
);

-- Un seul abonnement ouvert a la fois par client : empeche le double comptage
-- quand un prospect quitte puis retrouve le statut Gagne.
create unique index subscriptions_one_active_idx
  on public.subscriptions(prospect_id) where ended_on is null;
create index subscriptions_org_period_idx
  on public.subscriptions(organization_id, started_on, ended_on);

create table public.commissions (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  prospect_id uuid references public.prospects(id) on delete cascade,
  period_month date not null,
  collaborations_amount numeric(12,2) check (collaborations_amount >= 0),
  amount numeric(12,2) not null check (amount >= 0),
  source text not null default 'manuel' check (source in ('manuel','import')),
  note text not null default '',
  created_by uuid not null references auth.users(id) on delete restrict,
  updated_by uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (date_trunc('month', period_month) = period_month)
);

create unique index commissions_client_month_idx
  on public.commissions(organization_id, prospect_id, period_month)
  where prospect_id is not null;
create unique index commissions_global_month_idx
  on public.commissions(organization_id, period_month)
  where prospect_id is null;

-- Recettes ponctuelles : ni abonnement, ni commission.
create table public.revenues (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  prospect_id uuid references public.prospects(id) on delete set null,
  received_on date not null,
  label text not null check (char_length(label) between 1 and 160),
  amount numeric(12,2) not null check (amount >= 0),
  note text not null default '',
  created_by uuid not null references auth.users(id) on delete restrict,
  updated_by uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.expenses (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  spent_on date not null,
  label text not null check (char_length(label) between 1 and 160),
  category text not null default 'Divers' check (char_length(category) <= 60),
  amount numeric(12,2) not null check (amount >= 0),
  recurring boolean not null default false,
  note text not null default '',
  created_by uuid not null references auth.users(id) on delete restrict,
  updated_by uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index revenues_org_date_idx on public.revenues(organization_id, received_on desc);
create index expenses_org_date_idx on public.expenses(organization_id, spent_on desc);

create trigger plans_identity before insert or update on public.plans
  for each row execute function public.set_record_identity();
create trigger plans_touch before update on public.plans
  for each row execute function public.touch_updated_at();
create trigger subscriptions_identity before insert or update on public.subscriptions
  for each row execute function public.set_record_identity();
create trigger subscriptions_touch before update on public.subscriptions
  for each row execute function public.touch_updated_at();
create trigger commissions_identity before insert or update on public.commissions
  for each row execute function public.set_record_identity();
create trigger commissions_touch before update on public.commissions
  for each row execute function public.touch_updated_at();
create trigger revenues_identity before insert or update on public.revenues
  for each row execute function public.set_record_identity();
create trigger revenues_touch before update on public.revenues
  for each row execute function public.touch_updated_at();
create trigger expenses_identity before insert or update on public.expenses
  for each row execute function public.set_record_identity();
create trigger expenses_touch before update on public.expenses
  for each row execute function public.touch_updated_at();

alter table public.plans enable row level security;
alter table public.subscriptions enable row level security;
alter table public.commissions enable row level security;
alter table public.revenues enable row level security;
alter table public.expenses enable row level security;

-- Finances : lecture et ecriture pour tout membre actif, suppression admin,
-- comme prospects. Rien de personnel ici, contrairement aux saisies de temps.
do $$
declare t text;
begin
  foreach t in array array['plans','subscriptions','commissions','revenues','expenses'] loop
    execute format($f$
      create policy %1$s_select_active_member on public.%1$s
      for select to authenticated using (public.is_active_member(organization_id));
      create policy %1$s_insert_active_member on public.%1$s
      for insert to authenticated
      with check (organization_id = public.current_organization_id() and public.is_active_member(organization_id));
      create policy %1$s_update_active_member on public.%1$s
      for update to authenticated using (public.is_active_member(organization_id))
      with check (organization_id = public.current_organization_id() and public.is_active_member(organization_id));
      create policy %1$s_delete_admin on public.%1$s
      for delete to authenticated
      using (public.is_active_member(organization_id) and public.current_app_role() = 'admin');
    $f$, t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

-- Fonction d'audit distincte : elargir record_audit_event() modifierait les
-- enregistrements de activities, une table en production.
create or replace function public.record_finance_audit_event()
returns trigger language plpgsql security definer set search_path = public, auth as $$
declare row_data jsonb; org_id uuid; row_id uuid;
begin
  row_data := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  org_id := (row_data->>'organization_id')::uuid;
  row_id := nullif(row_data->>'id', '')::uuid;
  insert into public.audit_log(organization_id, entity, action, record_id, actor_id, payload)
  values (org_id, tg_table_name, lower(tg_op), row_id, auth.uid(),
    row_data - 'label' - 'note');
  return case when tg_op = 'DELETE' then old else new end;
end $$;

create trigger subscriptions_audit after insert or update or delete on public.subscriptions
  for each row execute function public.record_finance_audit_event();
create trigger commissions_audit after insert or update or delete on public.commissions
  for each row execute function public.record_finance_audit_event();
create trigger revenues_audit after insert or update or delete on public.revenues
  for each row execute function public.record_finance_audit_event();
create trigger expenses_audit after insert or update or delete on public.expenses
  for each row execute function public.record_finance_audit_event();

-- Revenu d'abonnement developpe mois par mois. Source unique du revenu
-- d'abonnement : il n'est jamais saisi comme une recette.
create or replace view public.monthly_subscription_revenue
with (security_invoker = true) as
  select s.organization_id,
         s.prospect_id,
         s.id as subscription_id,
         m.period_month::date as period_month,
         round(case when s.billing_period = 'annuel'
                    then coalesce(s.amount_override, p.price_yearly, 0) / 12
                    else coalesce(s.amount_override, p.price_monthly, 0)
               end, 2) as amount
  from public.subscriptions s
  join public.plans p on p.id = s.plan_id
  cross join lateral generate_series(
    date_trunc('month', s.started_on),
    date_trunc('month', coalesce(s.ended_on, current_date)),
    interval '1 month') as m(period_month);

grant select on public.monthly_subscription_revenue to authenticated;

-- Restauration : subscriptions et commissions sont "on delete cascade", donc
-- le "delete from prospects" les supprimerait definitivement ; revenues est
-- "on delete set null" et serait detache. On sauvegarde les lignes entieres
-- des deux premieres et les liens des autres, puis on retablit.
create or replace function public.restore_organization_backup(payload jsonb)
returns jsonb language plpgsql security definer set search_path = public, auth as $$
declare
  org_id uuid := public.current_organization_id();
  prospect_row jsonb; activity_row jsonb; history_row jsonb;
  prospect_count integer; activity_count integer; history_count integer;
  saved_time_links jsonb;
  saved_revenue_links jsonb;
  saved_subscriptions jsonb;
  saved_commissions jsonb;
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

  -- Lignes entieres des tables supprimees en cascade.
  select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) into saved_subscriptions
    from public.subscriptions s where s.organization_id = org_id;
  select coalesce(jsonb_agg(to_jsonb(c)), '[]'::jsonb) into saved_commissions
    from public.commissions c where c.organization_id = org_id;
  -- Liens des recettes ponctuelles, qui survivent mais seraient detachees.
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'prospect_id', prospect_id)), '[]'::jsonb)
    into saved_revenue_links
    from public.revenues where organization_id = org_id and prospect_id is not null;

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

  -- Reinsertion des abonnements et commissions, identifiants compris.
  insert into public.subscriptions
  select * from jsonb_populate_recordset(null::public.subscriptions, saved_subscriptions) r
   where exists (select 1 from public.prospects p where p.id = r.prospect_id);
  insert into public.commissions
  select * from jsonb_populate_recordset(null::public.commissions, saved_commissions) r
   where r.prospect_id is null
      or exists (select 1 from public.prospects p where p.id = r.prospect_id);

  update public.revenues rv
     set prospect_id = (l->>'prospect_id')::uuid
    from jsonb_array_elements(saved_revenue_links) l
   where rv.id = (l->>'id')::uuid
     and rv.organization_id = org_id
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
