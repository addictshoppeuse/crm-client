-- Dovozo clients : des objectifs par marche.
--
-- null = tous les marches, le comportement d'avant : les objectifs deja
-- poses ne changent pas.
--
-- Trois natures refusent un marche, faute de source honnete :
--   marge                     les depenses sont globales, sans marche ;
--   heures, heures_prospection  le temps n'est pas suivi par marche.
--
-- Pas de « on delete set null » : un objectif Maroc deviendrait un objectif
-- global, juge sur d'autres chiffres, sans que personne ne le voie.

alter table public.objectives
  add column market_id uuid references public.markets(id),
  add constraint objectives_market_matches_kind
    check (market_id is null or kind not in ('marge', 'heures', 'heures_prospection'));
create index objectives_market_idx on public.objectives(market_id) where market_id is not null;

-- Meme politique qu'avant (chacun ne voit que ses objectifs), avec en plus :
-- le marche doit etre celui de l'organisation.
drop policy objectives_own_rows on public.objectives;
create policy objectives_own_rows on public.objectives
for all to authenticated
using (user_id = auth.uid() and public.is_active_member(organization_id))
with check (user_id = auth.uid() and organization_id = public.current_organization_id()
  and (market_id is null or exists (select 1 from public.markets m
    where m.id = market_id and m.organization_id = public.current_organization_id())));

-- Les mesures du mois par marche, une ligne par source. market_id null :
-- fiche sans marche, ou recette sans client. Elles sont gardees expres,
-- l'ecran annonce ce qui n'est rattache a aucun marche.
--
-- Le marche est celui que la fiche porte AUJOURD'HUI : renseigner le marche
-- d'un prospect deplace donc aussi les mois passes. C'est assume, un
-- objectif se lit dans le mois en cours.
--
-- changed_at est decoupe en UTC, comme la requete globale de l'application :
-- la somme des marches et du non rattache doit redonner le total affiche.
create or replace view public.monthly_market_measures
with (security_invoker = true) as
  select h.organization_id,
         date_trunc('month', h.changed_at at time zone 'UTC')::date as period_month,
         p.market_id,
         case h.to_status when 'Contacté' then 'contacts' else 'prospects_gagnes' end as kind,
         count(*)::numeric as value
    from public.status_history h
    left join public.prospects p on p.id = h.prospect_id
   where h.to_status in ('Contacté', 'Gagné')
   group by 1, 2, 3, 4
  union all
  select s.organization_id, date_trunc('month', s.started_on)::date, p.market_id,
         'abonnements_souscrits', count(*)::numeric
    from public.subscriptions s
    left join public.prospects p on p.id = s.prospect_id
   group by 1, 2, 3
  union all
  select r.organization_id, r.period_month, p.market_id, 'mrr_nouveau', sum(r.amount)
    from public.monthly_subscription_revenue r
    join public.subscriptions s on s.id = r.subscription_id
     and date_trunc('month', s.started_on)::date = r.period_month
    left join public.prospects p on p.id = r.prospect_id
   group by 1, 2, 3
  union all
  select c.organization_id, c.period_month, p.market_id, 'commissions', sum(c.amount)
    from public.commissions c
    left join public.prospects p on p.id = c.prospect_id
   group by 1, 2, 3
  union all
  -- ca_total : trois sources, donc jusqu'a trois lignes par marche.
  select r.organization_id, r.period_month, p.market_id, 'ca_total', sum(r.amount)
    from public.monthly_subscription_revenue r
    left join public.prospects p on p.id = r.prospect_id
   group by 1, 2, 3
  union all
  select c.organization_id, c.period_month, p.market_id, 'ca_total', sum(c.amount)
    from public.commissions c
    left join public.prospects p on p.id = c.prospect_id
   group by 1, 2, 3
  union all
  select v.organization_id, date_trunc('month', v.received_on)::date, p.market_id, 'ca_total', sum(v.amount)
    from public.revenues v
    left join public.prospects p on p.id = v.prospect_id
   group by 1, 2, 3;
grant select on public.monthly_market_measures to authenticated;

notify pgrst, 'reload schema';
