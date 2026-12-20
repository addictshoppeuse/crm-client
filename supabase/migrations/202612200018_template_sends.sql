-- Dovozo clients : les envois de modeles, et les reponses obtenues.
--
-- Une ligne par envoi, jamais dedoublonnee : le meme modele envoye deux
-- fois au meme prospect compte deux fois. La mesure s'arrete a la reponse.
--
-- Pas de declencheur set_record_identity() ici, et c'est voulu : il pose
-- user_id := auth.uid() a chaque insertion, donc une restauration
-- attribuerait tous les envois passes a la personne qui restaure. Les
-- valeurs par defaut et la politique d'insertion donnent la meme garantie.
--
-- Pas d'audit non plus : audit_log est lisible par les administrateurs, et
-- l'activite de prospection d'une personne n'a pas a y figurer. Meme choix
-- que time_entries et objectives.

create table public.template_sends (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null default public.current_organization_id()
    references public.organizations(id) on delete cascade,
  template_id uuid not null references public.message_templates(id) on delete cascade,
  prospect_id uuid not null references public.prospects(id) on delete cascade,
  -- Le marche du prospect AU MOMENT de l'envoi, jamais recalcule : sinon
  -- requalifier un prospect deplacerait ses envois passes d'un marche a
  -- l'autre. Pas de « on delete set null », pour la meme raison.
  market_id uuid references public.markets(id),
  user_id uuid default auth.uid() references auth.users(id) on delete set null,
  sent_at timestamptz not null default now(),
  replied_at timestamptz,
  created_at timestamptz not null default now()
);

create index template_sends_prospect_idx on public.template_sends(prospect_id, sent_at desc);
create index template_sends_template_idx on public.template_sends(template_id);
create index template_sends_market_idx on public.template_sends(market_id) where market_id is not null;
create index template_sends_org_idx on public.template_sends(organization_id);

alter table public.template_sends enable row level security;

create policy template_sends_select_active_member on public.template_sends
for select to authenticated using (public.is_active_member(organization_id));

create policy template_sends_insert_active_member on public.template_sends
for insert to authenticated
with check (organization_id = public.current_organization_id()
  and public.is_active_member(organization_id)
  and user_id = auth.uid()
  and exists (select 1 from public.message_templates t
    where t.id = template_id and t.organization_id = public.current_organization_id())
  and exists (select 1 from public.prospects p
    where p.id = prospect_id and p.organization_id = public.current_organization_id())
  and (market_id is null or exists (select 1 from public.markets m
    where m.id = market_id and m.organization_id = public.current_organization_id())));

create policy template_sends_update_active_member on public.template_sends
for update to authenticated
using (public.is_active_member(organization_id))
with check (organization_id = public.current_organization_id()
  and public.is_active_member(organization_id));

create policy template_sends_delete_admin on public.template_sends
for delete to authenticated
using (public.is_active_member(organization_id) and public.current_app_role() = 'admin');

-- Seule la reponse se modifie : ni le modele, ni le marche, ni la date d'un
-- envoi deja note. Le droit est pose sur la colonne, la base le garantit.
grant select, insert, delete on public.template_sends to authenticated;
grant update (replied_at) on public.template_sends to authenticated;

-- Envois et reponses par modele, marche et mois d'envoi (heure de Paris).
-- security_invoker : la vue respecte les politiques de la table.
create or replace view public.template_performance
with (security_invoker = true) as
  select organization_id,
         template_id,
         market_id,
         date_trunc('month', sent_at at time zone 'Europe/Paris')::date as period_month,
         count(*)::integer as sent_count,
         count(replied_at)::integer as reply_count
    from public.template_sends
   group by 1, 2, 3, 4;
grant select on public.template_performance to authenticated;

notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------
-- Restauration : les envois survivent.
--
-- template_sends suit les prospects en cascade : sans cette reprise, le
-- delete from prospects effacerait toutes les statistiques, sans erreur.
-- Les lignes sont mises de cote entieres puis reinserees, comme les
-- abonnements et les commissions. Fonction recopiee ENTIERE depuis
-- 202612200017_message_templates.sql ; deux ajouts, commentes sur place.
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
  saved_sends jsonb;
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

  -- AJOUT : les envois, lignes entieres.
  select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) into saved_sends
    from public.template_sends s where s.organization_id = org_id;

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

  -- AJOUT : les modeles de message absents de la base, apres les marches
  -- qu'ils referencent. Ceux deja presents ne sont pas touches : restaurer
  -- des prospects n'a pas a ecraser un texte retravaille depuis.
  --
  -- Le marche est cherche par identifiant, puis par libelle (un marche
  -- supprime et recree change d'identifiant). S'il reste introuvable, le
  -- modele revient ARCHIVE : sans marche et actif, il serait propose a tous
  -- les prospects.
  insert into public.message_templates(id, organization_id, market_id, moment, channel, label, subject, body, position, archived)
  select (t->>'id')::uuid, org_id, mk.id, t->>'moment',
         left(coalesce(t->>'channel', ''), 40), left(btrim(t->>'label'), 80),
         left(coalesce(t->>'subject', ''), 200), left(t->>'body', 10000),
         coalesce((t->>'position')::integer, 0),
         coalesce((t->>'archived')::boolean, false)
           or (nullif(t->>'market_id', '') is not null and mk.id is null)
    from jsonb_array_elements(case when jsonb_typeof(payload->'templates') = 'array'
                                   then payload->'templates' else '[]'::jsonb end) t
    left join lateral (
      select x.id from public.markets x
       where x.organization_id = org_id
         and (x.id::text = t->>'market_id'
              or lower(x.label) = (
                select lower(m->>'label')
                  from jsonb_array_elements(case when jsonb_typeof(payload->'markets') = 'array'
                                                 then payload->'markets' else '[]'::jsonb end) m
                 where m->>'id' = t->>'market_id' limit 1))
       order by (x.id::text = t->>'market_id') desc
       limit 1
    ) mk on true
   where nullif(t->>'id', '') is not null
     and t->>'moment' in ('prise_de_contact', 'relance', 'proposition')
     and nullif(btrim(t->>'label'), '') is not null
     and nullif(btrim(t->>'body'), '') is not null
     and not exists (select 1 from public.message_templates x where x.id = (t->>'id')::uuid);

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

  -- AJOUT : les envois reviennent tels quels, auteur, marche et dates
  -- compris. Ceux d'un prospect absent de la sauvegarde partent avec lui.
  insert into public.template_sends
  select * from jsonb_populate_recordset(null::public.template_sends, saved_sends) r
   where exists (select 1 from public.prospects p where p.id = r.prospect_id);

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
