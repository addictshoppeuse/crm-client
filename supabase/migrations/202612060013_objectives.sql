-- Objectifs mensuels, personnels.
--
-- Deux natures dans une seule table :
--   kind = 'manuel'  -> la case cochee (done) fait foi, pas de cible.
--   kind = autre     -> une cible chiffree (target), l'avancement est
--                       calcule depuis les tables temps / finances / historique.
--                       done n'est pas utilise.
--
-- Pas de declencheur d'audit : les lectures de audit_log sont reservees aux
-- administrateurs depuis 202609190003, et les objectifs d'une personne ne
-- doivent pas y etre lisibles. Meme choix que pour time_entries.
--
-- Pas de reprise de restore_organization_backup : cette table ne reference
-- pas prospects, et la restauration ne supprime que prospects.

create table if not exists public.objectives (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  period_month date not null,
  label text not null check (char_length(label) between 1 and 160),
  kind text not null default 'manuel' check (kind in (
    'manuel','heures','heures_prospection','contacts','prospects_gagnes',
    'marge','ca_total','commissions','mrr_nouveau','abonnements_souscrits'
  )),
  target numeric(12,2) check (target is null or target > 0),
  done boolean not null default false,
  position integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint objectives_target_matches_kind
    check ((kind = 'manuel' and target is null) or (kind <> 'manuel' and target is not null)),
  constraint objectives_period_is_first_of_month
    check (date_trunc('month', period_month) = period_month)
);

create index if not exists objectives_user_period_idx
  on public.objectives(organization_id, user_id, period_month desc);

create trigger objectives_identity before insert or update on public.objectives
  for each row execute function public.set_record_identity();
create trigger objectives_touch before update on public.objectives
  for each row execute function public.touch_updated_at();

alter table public.objectives enable row level security;

-- Calquee sur time_entries_own_rows : chacun ne voit que ses objectifs,
-- y compris un administrateur de l'organisation.
create policy objectives_own_rows on public.objectives
for all to authenticated
using (user_id = auth.uid() and public.is_active_member(organization_id))
with check (user_id = auth.uid() and organization_id = public.current_organization_id());

grant select, insert, update, delete on public.objectives to authenticated;
