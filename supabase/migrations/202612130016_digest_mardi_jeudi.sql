-- Le rappel par email ne part plus que le mardi et le jeudi.
-- Les jobs pg_cron tournent en UTC ; à 08:00 et 09:00 UTC, c'est le même jour à Paris.
-- La fonction Edge `daily-digest` vérifie aussi le jour (heure de Paris) : ce filtre-ci
-- évite seulement de l'appeler pour rien les autres jours.
select cron.unschedule(jobid) from cron.job where jobname in ('dovozo-daily-digest-0800utc', 'dovozo-daily-digest-0900utc');
select cron.schedule('dovozo-daily-digest-0800utc', '0 8 * * 2,4', $$select public.call_daily_digest()$$);
select cron.schedule('dovozo-daily-digest-0900utc', '0 9 * * 2,4', $$select public.call_daily_digest()$$);
