-- Dovozo clients : les marches.
--
-- Pourquoi une table, et non une liste en jsonb dans organization_settings
-- comme les statuts : les huit statuts forment un ensemble FERME dont seuls
-- les libelles sont personnalisables, et restore_organization_backup() les
-- ecrit meme en dur dans sa validation. Les marches sont une liste OUVERTE :
-- apres le Maroc viendra autre chose. Une table donne l'unicite, la
-- propagation d'un renommage et l'archivage, pour le prix d'une politique
-- RLS, une seule fois.
--
-- currency n'est lu par aucun calcul aujourd'hui : formatMoney() reste en
-- euros et aucun tarif n'est porte ici. La colonne est posee maintenant
-- parce que l'ajouter plus tard couterait une migration sur une table deja
-- peuplee, et parce qu'elle documente le marche pour qui lit le schema.

create table public.markets (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  label text not null check (char_length(label) between 1 and 60),
  currency text not null default 'EUR' check (char_length(currency) = 3),
  position integer not null default 0,
  archived boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Unicite insensible a la casse : « Maroc » et « maroc » ne doivent pas
-- pouvoir coexister, sinon une faute de frappe sort un prospect du filtre
-- sans que personne ne le voie.
create unique index markets_org_label_idx
  on public.markets(organization_id, lower(label));
create index markets_org_position_idx
  on public.markets(organization_id, position);

create trigger markets_identity before insert or update on public.markets
  for each row execute function public.set_record_identity();
create trigger markets_touch before update on public.markets
  for each row execute function public.touch_updated_at();
-- record_audit_event() est generique : il ne lit que organization_id et id,
-- que markets porte tous les deux. De la configuration partagee s'audite,
-- comme prospects.
create trigger markets_audit after insert or update or delete on public.markets
  for each row execute function public.record_audit_event();

-- Le marche d'un prospect. Nullable, et aucune reprise de donnees : les
-- prospects existants restent sans marche jusqu'a ce qu'on y touche. Leur
-- poser « France » d'office inventerait une donnee pour toutes les lignes
-- du passe. « on delete set null » parce que supprimer un marche ne doit
-- jamais supprimer un prospect ; c'est aussi pourquoi l'interface refuse
-- de supprimer un marche que des prospects portent, Postgres ne le
-- refuserait pas, il les viderait en silence.
alter table public.prospects
  add column if not exists market_id uuid references public.markets(id) on delete set null;
create index prospects_market_idx on public.prospects(market_id) where market_id is not null;

-- La portee de marche, personnelle. Du texte libre et non une cle
-- etrangere, parce que la colonne porte aussi deux valeurs sentinelles qui
-- ne sont pas des marches : '' (tous les marches) et 'none' (les prospects
-- sans marche). Une cle etrangere les interdirait.
alter table public.user_preferences
  add column if not exists market_scope text;

alter table public.markets enable row level security;

-- Lecture pour tout membre actif ; ecriture et suppression pour
-- l'administrateur seul. C'est une liste structurante, au meme titre que
-- les statuts et les colonnes du pipeline, qui exigent deja la permission
-- « settings » dans l'interface.
create policy markets_select_active_member on public.markets
for select to authenticated using (public.is_active_member(organization_id));

create policy markets_insert_admin on public.markets
for insert to authenticated
with check (organization_id = public.current_organization_id()
  and public.is_active_member(organization_id)
  and public.current_app_role() = 'admin');

create policy markets_update_admin on public.markets
for update to authenticated
using (public.is_active_member(organization_id) and public.current_app_role() = 'admin')
with check (organization_id = public.current_organization_id()
  and public.current_app_role() = 'admin');

create policy markets_delete_admin on public.markets
for delete to authenticated
using (public.is_active_member(organization_id) and public.current_app_role() = 'admin');

grant select, insert, update, delete on public.markets to authenticated;

-- C'est le grant qui expose une table dans l'API de ce projet : les
-- migrations revoquent tout de « authenticated » (202609190001) puis
-- accordent table par table. PostgREST garde pourtant un cache de schema,
-- d'ou ce notify : sans lui l'application recoit un PGRST205 jusqu'au
-- prochain rafraichissement, ce que le message d'aide du suivi du temps
-- contournait a la main.
notify pgrst, 'reload schema';
