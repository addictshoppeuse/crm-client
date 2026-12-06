-- Correction des tarifs mensuels.
-- La migration 202612060011 posait 149 et 249, deduits a tort de la grille
-- annuelle. Les tarifs reels sont 124 et 208 par mois.
-- Les tarifs annuels (1490 et 2490) et les taux de commission etaient justes.

alter table public.plans disable trigger plans_identity;

update public.plans
   set price_monthly = 124, price_yearly = 1490
 where label = 'Starter' and price_monthly is distinct from 124;

update public.plans
   set price_monthly = 208, price_yearly = 2490
 where label = 'Pro' and price_monthly is distinct from 208;

alter table public.plans enable trigger plans_identity;
