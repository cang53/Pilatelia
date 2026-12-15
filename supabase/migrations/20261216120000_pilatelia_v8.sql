-- Pilatelia v8 : le studio peut déplacer une cliente vers un autre cours (sans la retirer).
-- Le journal enregistre ce déplacement de façon lisible (« Déplacée par le studio : … du … → … »).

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
      values (who, case when new.class_id is distinct from old.class_id then 'reservation_deplacee' else 'reservation_modifiee' end,
        case when new.class_id is distinct from old.class_id
          then format('Déplacée%s : %s (%s) du %s → %s le %s',
            case when who = 'studio' then ' par le studio' else '' end,
            new.guest_name, new.guest_email,
            coalesce((select log_fmt(starts_at) from classes where id = old.class_id), '?'),
            coalesce(slot_title, '?'), coalesce(log_fmt(slot_start), '?'))
          else format('Réservation modifiée : %s pour %s le %s', new.guest_name, coalesce(slot_title, '?'), coalesce(log_fmt(slot_start), '?')) end,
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

