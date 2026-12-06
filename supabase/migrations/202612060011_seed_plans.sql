-- Creation des offres d'abonnement.
-- Ces lignes ne peuvent pas etre inserees depuis le navigateur par un script :
-- set_record_identity() derive organization_id de auth.uid(), et il n'y a pas
-- de session. On passe donc par une migration, en desactivant le declencheur
-- le temps de l'insertion et en posant organization_id explicitement.
--
-- Tarifs repris de la grille publique. L'annuel y est vendu avec deux mois
-- offerts, donc annuel = 10 x mensuel : 1490 / 10 = 149 et 2490 / 10 = 249,
-- ce qui recoupe les equivalents mensuels affiches (124 et 208).
-- Ils restent modifiables dans l'application.
--
-- Idempotent : aucune organisation qui possede deja une offre n'est touchee.

alter table public.plans disable trigger plans_identity;

insert into public.plans (organization_id, label, price_monthly, price_yearly, commission_rate, is_custom, position)
select o.id, v.label, v.price_monthly, v.price_yearly, v.commission_rate, v.is_custom, v.position
  from public.organizations o
 cross join (values
   ('Gratuit', 0::numeric,    0::numeric,    15::numeric, false, 0),
   ('Starter', 149::numeric,  1490::numeric, 10::numeric, false, 1),
   ('Pro',     249::numeric,  2490::numeric, 10::numeric, false, 2),
   ('Agence',  null::numeric, null::numeric, 0::numeric,  true,  3)
 ) as v(label, price_monthly, price_yearly, commission_rate, is_custom, position)
 where not exists (select 1 from public.plans p where p.organization_id = o.id)
on conflict (organization_id, label) do nothing;

alter table public.plans enable trigger plans_identity;
