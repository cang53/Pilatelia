-- Pilatelia v7 : journal complet (historique) de tout ce qui se passe.
--
-- Chaque ajout / modification / suppression de cours, réservation, prestation ou paramètre
-- est enregistré par des triggers : rien n'y échappe, même une modification faite à la main
-- dans Supabase. Le Worker y ajoute les événements sans changement de données (e-mails
-- envoyés, réservations refusées, connexions admin refusées…).
--
-- « actor » = qui a fait l'action : 'cliente' (site public), 'studio' (espace admin),
-- 'systeme' (rappels automatiques) ou 'supabase (manuel)' (modification directe en base).
-- Le Worker l'indique dans l'en-tête HTTP x-pilatelia-actor, lu ici via PostgREST.
--
-- Lecture dans Supabase : Table Editor → activity_log (trier par « at » décroissant).
-- La colonne « resume » est une phrase lisible ; « details » contient tout le reste.

create table if not exists public.activity_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  actor text not null default 'supabase (manuel)',
  action text not null,
  resume text,
  class_id uuid,
  booking_id uuid,
  guest_name text,
  guest_email text,
  starts_at timestamptz,
  details jsonb not null default '{}'::jsonb
);
create index if not exists activity_log_at_idx on public.activity_log (at desc);
create index if not exists activity_log_class_idx on public.activity_log (class_id);
create index if not exists activity_log_email_idx on public.activity_log (guest_email);

alter table public.activity_log enable row level security;
revoke all on public.activity_log from anon, authenticated;

-- Qui fait l'action (en-tête envoyé par le Worker ; absent = modification directe en base).
create or replace function public.log_actor() returns text language sql stable as $$
  select left(coalesce(
    nullif(current_setting('request.headers', true), '')::json ->> 'x-pilatelia-actor',
    'supabase (manuel)'), 40)
$$;

-- Date lisible, heure de Bruxelles.
create or replace function public.log_fmt(t timestamptz) returns text language sql immutable as $$
  select to_char(t at time zone 'Europe/Brussels', 'DD/MM/YYYY HH24:MI')
$$;

-- ---------- Cours ----------
create or replace function public.log_classes() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  who text := log_actor();
  inscrites jsonb;
  n integer;
begin
  if tg_op = 'INSERT' then
    insert into activity_log (actor, action, resume, class_id, starts_at, details)
    values (who, 'cours_ajoute',
      format('Cours ajouté : %s le %s (%s min, %s places)', new.title, log_fmt(new.starts_at), new.duration_minutes, new.capacity),
      new.id, new.starts_at,
      jsonb_build_object('cours', new.title, 'coach', new.coach, 'duree', new.duration_minutes, 'places', new.capacity, 'prix_cents', new.price_cents));
    return new;

  elsif tg_op = 'UPDATE' then
    if (new.starts_at, new.duration_minutes, new.capacity, new.title, new.coach, new.price_cents)
       is distinct from (old.starts_at, old.duration_minutes, old.capacity, old.title, old.coach, old.price_cents) then
      insert into activity_log (actor, action, resume, class_id, starts_at, details)
      values (who, 'cours_modifie',
        case when new.starts_at is distinct from old.starts_at
          then format('Cours déplacé : %s du %s → %s', new.title, log_fmt(old.starts_at), log_fmt(new.starts_at))
          else format('Cours modifié : %s le %s (%s min, %s places)', new.title, log_fmt(new.starts_at), new.duration_minutes, new.capacity) end,
        new.id, new.starts_at,
        jsonb_build_object(
          'avant', jsonb_build_object('debut', old.starts_at, 'cours', old.title, 'coach', old.coach, 'duree', old.duration_minutes, 'places', old.capacity, 'prix_cents', old.price_cents),
          'apres', jsonb_build_object('debut', new.starts_at, 'cours', new.title, 'coach', new.coach, 'duree', new.duration_minutes, 'places', new.capacity, 'prix_cents', new.price_cents)));
    end if;
    return new;

  else -- DELETE (trigger BEFORE : les réservations sont encore visibles)
    select count(*), coalesce(jsonb_agg(jsonb_build_object('id', id, 'nom', guest_name, 'email', guest_email, 'telephone', guest_phone, 'reservee_le', created_at)), '[]'::jsonb)
      into n, inscrites from bookings where class_id = old.id;
    insert into activity_log (actor, action, resume, class_id, starts_at, details)
    values (who, 'cours_supprime',
      format('Cours supprimé : %s le %s — %s inscrite(s) au moment de la suppression', old.title, log_fmt(old.starts_at), n),
      old.id, old.starts_at,
      jsonb_build_object('cours', old.title, 'coach', old.coach, 'duree', old.duration_minutes, 'places', old.capacity, 'prix_cents', old.price_cents, 'inscrites', inscrites));
    return old;
  end if;
end $$;

drop trigger if exists classes_log on public.classes;
drop trigger if exists classes_log_del on public.classes;
create trigger classes_log after insert or update on public.classes
  for each row execute function public.log_classes();
create trigger classes_log_del before delete on public.classes
  for each row execute function public.log_classes();

-- ---------- Réservations ----------
create or replace function public.log_bookings() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  who text := log_actor();
  b bookings;
  c classes;
  slot_title text;
  slot_start timestamptz;
  class_exists boolean;
begin
  if tg_op = 'DELETE' then b := old; else b := new; end if;
  select * into c from classes where id = b.class_id;
  class_exists := found;
  if class_exists then
    slot_title := c.title; slot_start := c.starts_at;
  else
    -- Cours supprimé dans la même opération : on reprend ses infos dans le journal.
    select details ->> 'cours', starts_at into slot_title, slot_start
      from activity_log where class_id = b.class_id and action = 'cours_supprime' order by id desc limit 1;
  end if;

  if tg_op = 'INSERT' then
    insert into activity_log (actor, action, resume, class_id, booking_id, guest_name, guest_email, starts_at, details)
    values (who, 'reservation_creee',
      format('%s : %s (%s) pour %s le %s',
        case when who = 'studio' then 'Inscription par le studio' else 'Réservation' end,
        new.guest_name, new.guest_email, coalesce(slot_title, '?'), coalesce(log_fmt(slot_start), '?')),
      new.class_id, new.id, new.guest_name, new.guest_email, slot_start,
      jsonb_build_object('telephone', new.guest_phone, 'cours', slot_title));
    return new;

  elsif tg_op = 'UPDATE' then
    if (new.class_id, new.guest_name, new.guest_email, new.guest_phone)
       is distinct from (old.class_id, old.guest_name, old.guest_email, old.guest_phone) then
      insert into activity_log (actor, action, resume, class_id, booking_id, guest_name, guest_email, starts_at, details)
      values (who, 'reservation_modifiee',
        format('Réservation modifiée : %s pour %s le %s', new.guest_name, coalesce(slot_title, '?'), coalesce(log_fmt(slot_start), '?')),
        new.class_id, new.id, new.guest_name, new.guest_email, slot_start,
        jsonb_build_object(
          'avant', jsonb_build_object('cours_id', old.class_id, 'nom', old.guest_name, 'email', old.guest_email, 'telephone', old.guest_phone),
          'apres', jsonb_build_object('cours_id', new.class_id, 'nom', new.guest_name, 'email', new.guest_email, 'telephone', new.guest_phone)));
    end if;
    return new;

  else
    insert into activity_log (actor, action, resume, class_id, booking_id, guest_name, guest_email, starts_at, details)
    values (who,
      case when class_exists then 'reservation_annulee' else 'reservation_supprimee_avec_cours' end,
      format('%s : %s (%s) pour %s le %s',
        case when not class_exists then 'Réservation supprimée avec le cours'
             when who = 'cliente' then 'Annulée par la cliente'
             when who = 'studio' then 'Retirée par le studio'
             else 'Réservation supprimée' end,
        old.guest_name, old.guest_email, coalesce(slot_title, '?'), coalesce(log_fmt(slot_start), '?')),
      old.class_id, old.id, old.guest_name, old.guest_email, slot_start,
      jsonb_build_object('telephone', old.guest_phone, 'cours', slot_title, 'reservee_le', old.created_at));
    return old;
  end if;
end $$;

drop trigger if exists bookings_log on public.bookings;
create trigger bookings_log after insert or update or delete on public.bookings
  for each row execute function public.log_bookings();

-- ---------- Annulations tardives ----------
create or replace function public.log_late() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into activity_log (actor, action, resume, class_id, guest_name, guest_email, starts_at)
  values (log_actor(), 'annulation_tardive',
    format('Annulation à moins de 24h signalée : %s (%s), cours du %s', new.guest_name, new.guest_email, log_fmt(new.starts_at)),
    new.class_id, new.guest_name, new.guest_email, new.starts_at);
  return new;
end $$;

drop trigger if exists late_cancellations_log on public.late_cancellations;
create trigger late_cancellations_log after insert on public.late_cancellations
  for each row execute function public.log_late();

-- ---------- Prestations ----------
create or replace function public.log_services() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  who text := log_actor();
begin
  if tg_op = 'INSERT' then
    insert into activity_log (actor, action, resume, details)
    values (who, 'prestation_ajoutee', format('Prestation ajoutée : %s', new.name), to_jsonb(new));
    return new;
  elsif tg_op = 'UPDATE' then
    insert into activity_log (actor, action, resume, details)
    values (who, 'prestation_modifiee', format('Prestation modifiée : %s', new.name),
      jsonb_build_object('avant', to_jsonb(old), 'apres', to_jsonb(new)));
    return new;
  else
    insert into activity_log (actor, action, resume, details)
    values (who, 'prestation_supprimee', format('Prestation supprimée : %s', old.name), to_jsonb(old));
    return old;
  end if;
end $$;

drop trigger if exists services_log on public.services;
create trigger services_log after insert or update or delete on public.services
  for each row execute function public.log_services();

-- ---------- Paramètres du studio ----------
create or replace function public.log_studio() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  who text := log_actor();
  diff jsonb;
  old_j jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end;
  new_j jsonb := to_jsonb(new);
begin
  select coalesce(jsonb_object_agg(n.key, jsonb_build_object('avant', old_j -> n.key, 'apres', n.value)), '{}'::jsonb)
    into diff
    from jsonb_each(new_j) n
   where n.value is distinct from coalesce(old_j -> n.key, 'null'::jsonb)
     and n.key not in ('updated_at', 'singleton', 'story_bg', 'admin_password_hash');
  if diff <> '{}'::jsonb then
    insert into activity_log (actor, action, resume, details)
    values (who, 'studio_modifie',
      'Infos studio modifiées : ' || (select string_agg(k, ', ') from jsonb_object_keys(diff) k), diff);
  end if;
  if (new_j -> 'admin_password_hash') is distinct from coalesce(old_j -> 'admin_password_hash', 'null'::jsonb) then
    insert into activity_log (actor, action, resume)
    values (who, 'mot_de_passe_modifie',
      case when new.admin_password_hash is null then 'Mot de passe admin réinitialisé (retour à ADMIN_PASSWORD)'
           else 'Mot de passe admin modifié' end);
  end if;
  if (new_j -> 'story_bg') is distinct from coalesce(old_j -> 'story_bg', 'null'::jsonb) then
    insert into activity_log (actor, action, resume)
    values (who, 'fond_story_modifie',
      case when new.story_bg is null then 'Fond de la story : retour au fond par défaut' else 'Fond de la story remplacé' end);
  end if;
  return new;
end $$;

drop trigger if exists studio_settings_log on public.studio_settings;
create trigger studio_settings_log after insert or update on public.studio_settings
  for each row execute function public.log_studio();
