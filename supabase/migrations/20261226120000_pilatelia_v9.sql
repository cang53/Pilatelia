-- Pilatelia v9 : cours « débutant », mis en avant dans l'agenda et sur la page de réservation.

alter table public.classes add column if not exists beginner boolean not null default false;

-- Journal : même fonction qu'en v7, avec le marquage débutant en plus.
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
      jsonb_build_object('cours', new.title, 'coach', new.coach, 'duree', new.duration_minutes, 'places', new.capacity, 'prix_cents', new.price_cents, 'debutant', new.beginner));
    return new;

  elsif tg_op = 'UPDATE' then
    if (new.starts_at, new.duration_minutes, new.capacity, new.title, new.coach, new.price_cents, new.beginner)
       is distinct from (old.starts_at, old.duration_minutes, old.capacity, old.title, old.coach, old.price_cents, old.beginner) then
      insert into activity_log (actor, action, resume, class_id, starts_at, details)
      values (who, 'cours_modifie',
        case when new.starts_at is distinct from old.starts_at
          then format('Cours déplacé : %s du %s → %s', new.title, log_fmt(old.starts_at), log_fmt(new.starts_at))
          when (new.duration_minutes, new.capacity, new.title, new.coach, new.price_cents)
            is not distinct from (old.duration_minutes, old.capacity, old.title, old.coach, old.price_cents)
          then format(case when new.beginner then 'Indiqué comme cours débutant : %s le %s' else 'N''est plus un cours débutant : %s le %s' end, new.title, log_fmt(new.starts_at))
          else format('Cours modifié : %s le %s (%s min, %s places)', new.title, log_fmt(new.starts_at), new.duration_minutes, new.capacity) end,
        new.id, new.starts_at,
        jsonb_build_object(
          'avant', jsonb_build_object('debut', old.starts_at, 'cours', old.title, 'coach', old.coach, 'duree', old.duration_minutes, 'places', old.capacity, 'prix_cents', old.price_cents, 'debutant', old.beginner),
          'apres', jsonb_build_object('debut', new.starts_at, 'cours', new.title, 'coach', new.coach, 'duree', new.duration_minutes, 'places', new.capacity, 'prix_cents', new.price_cents, 'debutant', new.beginner)));
    end if;
    return new;

  else -- DELETE (trigger BEFORE : les réservations sont encore visibles)
    select count(*), coalesce(jsonb_agg(jsonb_build_object('id', id, 'nom', guest_name, 'email', guest_email, 'telephone', guest_phone, 'reservee_le', created_at)), '[]'::jsonb)
      into n, inscrites from bookings where class_id = old.id;
    insert into activity_log (actor, action, resume, class_id, starts_at, details)
    values (who, 'cours_supprime',
      format('Cours supprimé : %s le %s — %s inscrite(s) au moment de la suppression', old.title, log_fmt(old.starts_at), n),
      old.id, old.starts_at,
      jsonb_build_object('cours', old.title, 'coach', old.coach, 'duree', old.duration_minutes, 'places', old.capacity, 'prix_cents', old.price_cents, 'debutant', old.beginner, 'inscrites', inscrites));
    return old;
  end if;
end $$;
