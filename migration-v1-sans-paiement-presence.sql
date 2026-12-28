-- SpikeUp V1 sans paiement (décision Jimmy 2026-12-29)
-- Préinscriptions, prix à régler sur place / auprès de l'organisateur,
-- confirmation de présence anti no-show. Idempotente.
-- Prérequis : migrations étape 4 + notifications déjà exécutées.
-- Aucun paiement, aucun frais, aucune promesse de paiement dans l'app V1.

alter table public.registrations
  add column if not exists attendance_confirmed_at timestamptz;

comment on column public.registrations.attendance_confirmed_at is
  'Confirmation de présence du capitaine avant le tournoi (V1 sans paiement, anti no-show).';

-- Forme capitaine : ajoute la confirmation de présence.
create or replace function public.my_registration_json(r public.registrations)
returns jsonb
language sql
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'id', r.id,
    'tournament_id', r.tournament_id,
    'team_name', r.team_name,
    'team_level', r.team_level,
    'team_club_city', r.team_club_city,
    'payer_first_name', r.payer_first_name,
    'payer_last_name', r.payer_last_name,
    'status', r.status,
    'waitlist_position', r.waitlist_position,
    'qr_token', case when r.status = 'confirmee' then r.qr_token else null end,
    'cancelled_by', r.cancelled_by,
    'created_at', r.created_at,
    'promoted_at', r.promoted_at,
    'checked_in_at', r.checked_in_at,
    'attendance_confirmed_at', r.attendance_confirmed_at
  );
$$;
revoke all on function public.my_registration_json(public.registrations) from public, anon, authenticated;

-- Équipes de l'organisateur : ajoute la présence, jamais le jeton QR.
create or replace function public.organizer_registrations(p_tournament_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  result jsonb;
begin
  if auth.uid() is null then raise exception 'Non connecté.'; end if;
  if not exists (
    select 1 from public.tournaments
     where id = p_tournament_id and organizer_id = auth.uid()
  ) then
    raise exception 'Ce tournoi ne t''appartient pas.';
  end if;

  select coalesce(jsonb_agg(item order by priority, created_at), '[]'::jsonb)
    into result
  from (
    select
      case r.status
        when 'en_attente_validation' then 0
        when 'confirmee' then 1
        when 'liste_attente' then 2
        else 3
      end as priority,
      r.created_at,
      jsonb_build_object(
        'id', r.id,
        'tournament_id', r.tournament_id,
        'team_name', r.team_name,
        'team_level', r.team_level,
        'team_club_city', r.team_club_city,
        'payer_first_name', r.payer_first_name,
        'payer_last_name', r.payer_last_name,
        'captain_first_name', r.captain_first_name,
        'captain_last_name', r.captain_last_name,
        'captain_phone', r.captain_phone,
        'captain_email', case when r.captain_phone is null then r.captain_email else null end,
        'status', r.status,
        'waitlist_position', r.waitlist_position,
        'cancelled_by', r.cancelled_by,
        'checked_in_at', r.checked_in_at,
        'attendance_confirmed_at', r.attendance_confirmed_at,
        'created_at', r.created_at
      ) as item
    from public.registrations r
    where r.tournament_id = p_tournament_id
  ) rows;
  return result;
end;
$$;
revoke all on function public.organizer_registrations(uuid) from public, anon;
grant execute on function public.organizer_registrations(uuid) to authenticated;

-- Le capitaine confirme sa présence (équipe confirmée, avant le tournoi).
create or replace function public.confirm_my_attendance(p_registration_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.registrations%rowtype;
  t public.tournaments%rowtype;
  deja boolean;
begin
  if auth.uid() is null then raise exception 'Non connecté.'; end if;
  select * into r from public.registrations
   where id = p_registration_id and captain_id = auth.uid() for update;
  if not found then raise exception 'Préinscription introuvable.'; end if;
  if r.status <> 'confirmee' then
    raise exception 'Seule une équipe confirmée peut confirmer sa présence.';
  end if;
  select * into t from public.tournaments where id = r.tournament_id;
  if t.starts_at <= now() then
    raise exception 'Ce tournoi a déjà commencé.';
  end if;
  deja := r.attendance_confirmed_at is not null;
  if not deja then
    update public.registrations
       set attendance_confirmed_at = now()
     where id = r.id
     returning * into r;
    if to_regprocedure('public.notify_user(uuid,text,text,text,uuid,uuid)') is not null then
      perform public.notify_user(t.organizer_id, 'presence_confirmee',
        '✅ Présence confirmée',
        r.team_name || ' a confirmé sa présence pour ' || t.title || '.',
        t.id, r.id);
    end if;
  end if;
  return public.my_registration_json(r);
end;
$$;
revoke all on function public.confirm_my_attendance(uuid) from public, anon;
grant execute on function public.confirm_my_attendance(uuid) to authenticated;

-- Alerte organisateur : équipes confirmées sans confirmation de présence
-- à moins de 48 h du tournoi. Appelée à l'ouverture des équipes,
-- dédupliquée 24 h par équipe. Sans planificateur externe en V1 :
-- l'alerte part dès que l'organisateur ouvre son espace.
create or replace function public.signal_unconfirmed_attendance(p_tournament_id uuid)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  t public.tournaments%rowtype;
  r record;
  envoyees integer := 0;
begin
  if auth.uid() is null then return 0; end if;
  select * into t from public.tournaments
   where id = p_tournament_id and organizer_id = auth.uid();
  if not found then return 0; end if;
  if t.starts_at <= now() or t.starts_at > now() + interval '48 hours' then
    return 0;
  end if;
  if to_regprocedure('public.notify_user(uuid,text,text,text,uuid,uuid)') is null then
    return 0;
  end if;
  for r in
    select * from public.registrations
     where tournament_id = t.id and status = 'confirmee'
       and attendance_confirmed_at is null
  loop
    if not exists (
      select 1 from public.notifications
       where user_id = t.organizer_id
         and type = 'presence_non_confirmee'
         and registration_id = r.id
         and created_at > now() - interval '24 hours'
    ) then
      perform public.notify_user(t.organizer_id, 'presence_non_confirmee',
        '⚠️ Présence non confirmée',
        r.team_name || ' n''a pas encore confirmé sa présence pour ' || t.title
          || ', qui approche. Tu peux contacter le capitaine ou désinscrire l''équipe.',
        t.id, r.id);
      envoyees := envoyees + 1;
    end if;
  end loop;
  return envoyees;
end;
$$;
revoke all on function public.signal_unconfirmed_attendance(uuid) from public, anon;
grant execute on function public.signal_unconfirmed_attendance(uuid) to authenticated;

-- Notifications existantes : wording préinscription / sur place.
create or replace function public.notify_registration_change()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  t public.tournaments%rowtype;
  restantes integer;
begin
  select * into t from public.tournaments
   where id = coalesce(new.tournament_id, old.tournament_id);
  if not found then return coalesce(new, old); end if;

  if tg_op = 'INSERT' then
    -- Capitaine
    if new.status = 'confirmee' then
      perform public.notify_user(new.captain_id, 'inscription_confirmee',
        '🎉 Préinscription confirmée',
        'Ton équipe ' || new.team_name || ' est préinscrite à ' || t.title || '. Confirme ta présence dans Mes préinscriptions, ton QR de pointage y est aussi. Prix du tournoi à régler sur place ou auprès de l’organisateur.',
        t.id, new.id);
    elsif new.status = 'en_attente_validation' then
      perform public.notify_user(new.captain_id, 'inscription_attente_validation',
        '⏳ En attente de validation',
        'Ton équipe ' || new.team_name || ' attend la validation de l’organisateur pour ' || t.title || '. Ta place est réservée pendant l’attente.',
        t.id, new.id);
    elsif new.status = 'liste_attente' then
      perform public.notify_user(new.captain_id, 'liste_attente',
        '🕐 En liste d’attente',
        'Ton équipe ' || new.team_name || ' est en liste d’attente pour ' || t.title
          || ' (position ' || coalesce(new.waitlist_position::text, '?') || '). Si une place se libère, tu montes automatiquement.',
        t.id, new.id);
    end if;
    -- Organisateur
    perform public.notify_user(t.organizer_id, 'nouvelle_equipe',
      '🏐 Nouvelle équipe préinscrite',
      new.team_name || ' (' || new.captain_first_name || ' ' || new.captain_last_name || ') vient de se préinscrire à ' || t.title || '.',
      t.id, new.id);
    -- Favoris : presque complet / complet
    if new.status in ('confirmee', 'en_attente_validation') then
      select greatest(t.capacity_teams - count(*), 0) into restantes
        from public.registrations
       where tournament_id = t.id and status in ('confirmee', 'en_attente_validation');
      if restantes = 0 then
        perform public.notify_favorites_places(t.id, 'favori_complet');
      elsif restantes <= 3 then
        perform public.notify_favorites_places(t.id, 'favori_presque_complet');
      end if;
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    if old.status = 'liste_attente' and new.status in ('confirmee', 'en_attente_validation') then
      perform public.notify_user(new.captain_id, 'promotion',
        '🎉 Une place s’est libérée !',
        'Ton équipe ' || new.team_name || ' monte de la liste d’attente pour ' || t.title
          || case when new.status = 'confirmee' then ' : elle est confirmée : confirme ta présence dans Mes préinscriptions, ton QR y est aussi.'
                  else ' : elle attend maintenant la validation de l’organisateur.' end,
        t.id, new.id);
    elsif old.status = 'en_attente_validation' and new.status = 'confirmee' then
      perform public.notify_user(new.captain_id, 'inscription_confirmee',
        '✅ Préinscription validée',
        'L’organisateur a validé la préinscription de ton équipe ' || new.team_name || ' pour ' || t.title || '. Confirme ta présence dans Mes préinscriptions, ton QR de pointage y est aussi. Prix du tournoi à régler sur place ou auprès de l’organisateur.',
        t.id, new.id);
    elsif new.status = 'refusee' then
      perform public.notify_user(new.captain_id, 'refus',
        'Préinscription refusée',
        'L’organisateur n’a pas retenu ton équipe ' || new.team_name || ' pour ' || t.title || '.',
        t.id, new.id);
    elsif new.status = 'annulee' and new.cancelled_by = 'organisateur' then
      perform public.notify_user(new.captain_id, 'desinscription',
        'Préinscription annulée par l’organisateur',
        'Ton équipe ' || new.team_name || ' a été désinscrite de ' || t.title || ' par l’organisateur.',
        t.id, new.id);
    elsif new.status = 'annulee' and new.cancelled_by = 'capitaine' then
      perform public.notify_user(t.organizer_id, 'annulation_capitaine',
        '↩️ Une équipe a annulé',
        new.team_name || ' a annulé sa préinscription à ' || t.title || '.',
        t.id, new.id);
    end if;
    -- Place libérée pour les favoris (si personne n'est monté à la place)
    if old.status in ('confirmee', 'en_attente_validation')
       and new.status in ('annulee', 'refusee') then
      select greatest(t.capacity_teams - count(*), 0) into restantes
        from public.registrations
       where tournament_id = t.id and status in ('confirmee', 'en_attente_validation');
      if restantes > 0 then
        perform public.notify_favorites_places(t.id, 'favori_place_liberee');
      end if;
    end if;
    return new;
  end if;

  return coalesce(new, old);
end;
$$;
revoke all on function public.notify_registration_change() from public, anon, authenticated;

