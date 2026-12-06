-- Les tarifs tiennent sur deux colonnes, pas une.
--
-- price_monthly est le prix SANS engagement, price_yearly le prix AVEC
-- engagement. Avec engagement, deux mois sont offerts : l'annee vaut dix
-- mensualites (149 x 10 = 1490, 249 x 10 = 2490), soit 124 et 208 par mois
-- une fois l'annee repartie. La migration 202612060012 avait pose ces deux
-- derniers chiffres dans price_monthly, ce qui faisait payer le tarif
-- engage a un client qui ne s'engage pas.
--
-- Gratuit (0 euro, 15 % de commission) et Agence (sur devis) ne bougent pas.

alter table public.plans disable trigger plans_identity;

update public.plans
   set price_monthly = 149, price_yearly = 1490
 where label = 'Starter' and price_monthly is distinct from 149;

update public.plans
   set price_monthly = 249, price_yearly = 2490
 where label = 'Pro' and price_monthly is distinct from 249;

alter table public.plans enable trigger plans_identity;
