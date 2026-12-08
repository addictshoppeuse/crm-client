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

-- ---------------------------------------------------------------------
-- Restauration : passage au format 2.
--
-- La fonction est recopiee ENTIERE depuis 202612060010_finance.sql, car
-- un "create or replace" remplace tout le corps : en omettre une partie
-- supprimerait silencieusement la sauvegarde des abonnements et des
-- commissions, que le delete from prospects detruirait en cascade.
-- Trois changements seulement, commentes sur place : les versions 1 et 2
-- acceptees, les marches reinseres avant les prospects, et market_id
-- dans la reinsertion des prospects.
-- ---------------------------------------------------------------------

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
  -- CHANGEMENT 1 : le format 2 emporte les marches. Le format 1 reste lu,
  -- sinon les sauvegardes deja entre les mains de l'utilisatrice
  -- deviendraient illisibles du jour au lendemain.
  if payload->>'format' <> 'dovozo-clients'
     or coalesce((payload->>'version')::integer, 0) not in (1, 2) then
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

  -- CHANGEMENT 2 : les marches de la sauvegarde, reinseres AVANT les
  -- prospects qui les referencent. Une sauvegarde de version 1 n'a pas la
  -- cle « markets » : jsonb_typeof renvoie alors NULL, la condition est
  -- fausse et le bloc est sans effet. Les marches deja presents ne sont pas
  -- touches, ni par identifiant ni par libelle -- l'index unique est
  -- insensible a la casse, et une collision de libelle ferait echouer toute
  -- la restauration.
  --
  -- Le declencheur markets_identity n'est PAS desactive : il pose
  -- organization_id := current_organization_id(), qui vaut deja org_id ici,
  -- donc il est sans effet. Un « alter table ... disable trigger »
  -- demanderait la propriete de la table pour rien.
  insert into public.markets(id, organization_id, label, currency, position, archived)
  select (m->>'id')::uuid, org_id, m->>'label',
         coalesce(nullif(m->>'currency', ''), 'EUR'),
         coalesce((m->>'position')::integer, 0),
         coalesce((m->>'archived')::boolean, false)
    from jsonb_array_elements(coalesce(payload->'markets', '[]'::jsonb)) m
   where jsonb_typeof(payload->'markets') = 'array'
     and nullif(m->>'id', '') is not null
     and nullif(btrim(m->>'label'), '') is not null
     and not exists (select 1 from public.markets x where x.id = (m->>'id')::uuid)
     and not exists (select 1 from public.markets x
                      where x.organization_id = org_id
                        and lower(x.label) = lower(m->>'label'));

  for prospect_row in select value from jsonb_array_elements(payload->'prospects') loop
    insert into public.prospects(
      id, organization_id, company, contact_name, contact_role, email, phone, status, priority, notes, competitor, market_id,
      owner_id, contact_date, followup_date, reminder_date, next_meeting, contract_end, source_order, created_by, updated_by
    ) values (
      (prospect_row->>'id')::uuid, org_id, prospect_row->>'company', coalesce(prospect_row->>'contact_name',''), coalesce(prospect_row->>'contact_role',''),
      coalesce(prospect_row->>'email',''), coalesce(prospect_row->>'phone',''), prospect_row->>'status', prospect_row->>'priority',
      coalesce(prospect_row->>'notes',''), coalesce(prospect_row->>'competitor',''),
      -- CHANGEMENT 3 : le marche n'est garde que s'il se resout dans cette
      -- organisation. Une sauvegarde de version 1, ou un identifiant qui ne
      -- correspond a aucun marche, laisse null plutot qu'une reference
      -- pendante.
      (select x.id from public.markets x
        where x.id = nullif(prospect_row->>'market_id','')::uuid
          and x.organization_id = org_id),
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
