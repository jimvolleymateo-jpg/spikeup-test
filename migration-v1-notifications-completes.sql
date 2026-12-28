-- SpikeUp V1 sans paiement — notifications complètes
-- À exécuter APRÈS migration-notifications-parametres.sql et
-- migration-v1-sans-paiement-presence.sql. Idempotente.
-- Centre in-app + badge réels, anti-doublons par dedupe_key, réglages
-- par catégorie, heures silencieuses pour le push (sauf urgent/jour J),
-- rappels générés côté serveur (cron si disponible + à l'ouverture app),
-- jetons push Expo préparés pour l'application native installée.

create extension if not exists pgcrypto;

alter table public.notifications add column if not exists category text;
alter table public.notifications add column if not exists dedupe_key text;
alter table public.notifications add column if not exists urgent boolean not null default false;
alter table public.notifications add column if not exists push_status text not null default 'pending';
alter table public.notifications add column if not exists push_after timestamptz;
create unique index if not exists notifications_dedupe_key_idx
  on public.notifications (dedupe_key) where dedupe_key is not null;
create index if not exists notifications_push_pending_idx
  on public.notifications (push_after) where push_status = 'pending';

create or replace function public.notification_category(p_type text)
returns text language sql immutable as $$
  select case
    when p_type like 'compte%' or p_type like 'profil%' then 'compte'
    when p_type like 'organisateur%' or p_type in ('nouvelle_equipe','annulation_capitaine') then 'organisateur'
    when p_type like 'favori%' then 'favoris'
    when p_type like 'nouveau_tournoi%' then 'nouveaux_tournois'
    when p_type like 'tournoi%' then 'tournois'
    when p_type like 'presence%' or p_type like 'pointage%' then 'presences'
    when p_type like 'rappel%' or p_type like 'jour_j%' then 'rappels'
    when p_type like 'avis%' then 'avis'
    when p_type in ('promotion','liste_attente') or p_type like 'place%' then 'places'
    else 'validation'
  end;
$$;

create or replace function public.notify_user_dedupe(
  p_user_id uuid, p_type text, p_title text, p_body text,
  p_tournament_id uuid, p_registration_id uuid,
  p_dedupe_key text default null, p_urgent boolean default false
) returns void
language plpgsql security definer set search_path = public
as $$
declare
  reglages jsonb;
  cat text := public.notification_category(p_type);
  cle text;
  debut time; fin time; heure_locale time; jour_local date;
  pousser_apres timestamptz := now();
begin
  if p_user_id is null then return; end if;
  cle := 'notif_' || cat;
  select settings into reglages from public.user_settings where user_id = p_user_id;
  if reglages is not null and (reglages ->> cle) = 'false' then return; end if;
  -- Anciens réglages : favoris/tournois suivent places/nouveaux si absents.
  if cat = 'favoris' and reglages is not null and reglages ->> cle is null
     and (reglages ->> 'notif_places') = 'false' then return; end if;

  if not coalesce(p_urgent,false)
     and coalesce((reglages ->> 'heures_silencieuses')::boolean, true) then
    begin
      debut := coalesce((reglages ->> 'silence_debut')::time, time '22:00');
      fin := coalesce((reglages ->> 'silence_fin')::time, time '08:00');
    exception when others then debut := time '22:00'; fin := time '08:00';
    end;
    heure_locale := (now() at time zone 'Europe/Paris')::time;
    jour_local := (now() at time zone 'Europe/Paris')::date;
    if debut > fin and (heure_locale >= debut or heure_locale < fin) then
      pousser_apres := ((jour_local + case when heure_locale >= debut then 1 else 0 end) + fin)
        at time zone 'Europe/Paris';
    elsif debut <= fin and heure_locale >= debut and heure_locale < fin then
      pousser_apres := (jour_local + fin) at time zone 'Europe/Paris';
    end if;
  end if;

  insert into public.notifications
    (user_id,type,title,body,tournament_id,registration_id,category,dedupe_key,urgent,push_after)
  values
    (p_user_id,p_type,p_title,p_body,p_tournament_id,p_registration_id,cat,
     case when p_dedupe_key is null then null else p_user_id::text || ':' || p_dedupe_key end,
     coalesce(p_urgent,false), pousser_apres)
  on conflict (dedupe_key) where dedupe_key is not null do nothing;
end;
$$;
revoke all on function public.notify_user_dedupe(uuid,text,text,text,uuid,uuid,text,boolean)
  from public, anon, authenticated;

-- Compatibilité avec les déclencheurs existants.
create or replace function public.notify_user(
  p_user_id uuid, p_type text, p_title text, p_body text,
  p_tournament_id uuid, p_registration_id uuid
) returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.notify_user_dedupe(p_user_id,p_type,p_title,p_body,
    p_tournament_id,p_registration_id,null,
    p_type in ('tournoi_annule','jour_j','rappel_2h','desinscription'));
end;
$$;
revoke all on function public.notify_user(uuid,text,text,text,uuid,uuid)
  from public, anon, authenticated;

-- ---------- Jetons push natifs (Expo), préparés ----------
create table if not exists public.push_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  token text not null unique,
  platform text check (platform in ('ios','android')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.push_tokens enable row level security;
revoke all on public.push_tokens from anon, public;
grant select, insert, update, delete on public.push_tokens to authenticated;
drop policy if exists "push_tokens_own" on public.push_tokens;
create policy "push_tokens_own" on public.push_tokens
  for all to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- ---------- Avis après tournoi ----------
create table if not exists public.tournament_reviews (
  id uuid primary key default gen_random_uuid(),
  registration_id uuid not null unique references public.registrations(id) on delete cascade,
  tournament_id uuid not null references public.tournaments(id) on delete cascade,
  captain_id uuid not null references auth.users(id) on delete cascade,
  organizer_id uuid not null references auth.users(id) on delete cascade,
  rating integer not null check (rating between 1 and 5),
  comment text check (comment is null or char_length(comment) <= 1000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.tournament_reviews enable row level security;
revoke all on public.tournament_reviews from anon, public;
grant select, insert, update, delete on public.tournament_reviews to authenticated;
drop policy if exists "reviews_select_own_or_organizer" on public.tournament_reviews;
create policy "reviews_select_own_or_organizer" on public.tournament_reviews
  for select to authenticated using (auth.uid() in (captain_id, organizer_id));
drop policy if exists "reviews_insert_captain_past" on public.tournament_reviews;
create policy "reviews_insert_captain_past" on public.tournament_reviews
  for insert to authenticated with check (
    auth.uid() = captain_id and exists (
      select 1 from public.registrations r join public.tournaments t on t.id = r.tournament_id
       where r.id = registration_id and r.captain_id = auth.uid()
         and r.status = 'confirmee' and t.id = tournament_id
         and t.organizer_id = organizer_id and t.starts_at < now()));
drop policy if exists "reviews_update_own" on public.tournament_reviews;
create policy "reviews_update_own" on public.tournament_reviews
  for update to authenticated using (auth.uid() = captain_id) with check (auth.uid() = captain_id);
drop policy if exists "reviews_delete_own" on public.tournament_reviews;
create policy "reviews_delete_own" on public.tournament_reviews
  for delete to authenticated using (auth.uid() = captain_id);

create or replace function public.notify_review_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare t public.tournaments%rowtype;
begin
  select * into t from public.tournaments where id = new.tournament_id;
  perform public.notify_user_dedupe(new.organizer_id,'avis_recu','⭐ Nouvel avis',
    'Un capitaine a donné ' || new.rating || '/5 à ' || coalesce(t.title,'ton tournoi') || '.',
    new.tournament_id,new.registration_id,'avis_recu:' || new.id::text || ':' || new.updated_at::text,false);
  if tg_op = 'INSERT' then
    perform public.notify_user_dedupe(new.captain_id,'avis_envoye','⭐ Merci pour ton avis',
      'Ton avis sur ' || coalesce(t.title,'le tournoi') || ' a bien été envoyé à l’organisateur.',
      new.tournament_id,new.registration_id,'avis_envoye:' || new.id::text,false);
  end if;
  return new;
end;
$$;
revoke all on function public.notify_review_change() from public, anon, authenticated;
drop trigger if exists tournament_reviews_notify on public.tournament_reviews;
create trigger tournament_reviews_notify after insert or update on public.tournament_reviews
  for each row execute function public.notify_review_change();

-- ---------- Compte / profils / organisateur ----------
create or replace function public.notify_player_profile_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform public.notify_user_dedupe(new.user_id,'profil_joueur_cree','🏐 Profil joueur créé',
      'Bienvenue ' || new.first_name || ' ! Ton profil joueur est prêt, tu peux préinscrire ton équipe à un tournoi.',
      null,null,'profil_joueur_cree',false);
  end if;
  return new;
end;
$$;
revoke all on function public.notify_player_profile_change() from public, anon, authenticated;
drop trigger if exists player_profiles_notify on public.player_profiles;
create trigger player_profiles_notify after insert on public.player_profiles
  for each row execute function public.notify_player_profile_change();

create or replace function public.notify_organizer_profile_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform public.notify_user_dedupe(new.user_id,'organisateur_demande_recue','🛡️ Demande organisateur reçue',
      'Ta demande pour ' || new.club_name || ' est en attente de vérification. Tu peux préparer des brouillons ; la publication s’ouvrira après validation.',
      null,null,'organisateur_demande:' || new.created_at::text,false);
  elsif new.status is distinct from old.status then
    if new.status = 'verified' then
      perform public.notify_user_dedupe(new.user_id,'organisateur_verifie','✅ Organisateur vérifié',
        'Bonne nouvelle : ' || new.club_name || ' est vérifié. Tu peux maintenant publier tes tournois sur SpikeUp.',
        null,null,'organisateur_verifie:' || new.updated_at::text,false);
    elsif new.status = 'rejected' then
      perform public.notify_user_dedupe(new.user_id,'organisateur_refuse','Organisateur non validé',
        'Ta demande organisateur pour ' || new.club_name || ' n’a pas été validée. Vérifie tes informations ou contacte SpikeUp.',
        null,null,'organisateur_refuse:' || new.updated_at::text,false);
    elsif new.status = 'pending' then
      perform public.notify_user_dedupe(new.user_id,'organisateur_demande_recue','🛡️ Demande organisateur en attente',
        'Ta demande pour ' || new.club_name || ' est de nouveau en attente de vérification.',
        null,null,'organisateur_pending:' || new.updated_at::text,false);
    end if;
  end if;
  return new;
end;
$$;
revoke all on function public.notify_organizer_profile_change() from public, anon, authenticated;
drop trigger if exists organizer_profiles_notify on public.organizer_profiles;
create trigger organizer_profiles_notify after insert or update on public.organizer_profiles
  for each row execute function public.notify_organizer_profile_change();

-- ---------- Favoris ----------
create or replace function public.notify_favorite_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare t public.tournaments%rowtype;
begin
  select * into t from public.tournaments where id = new.tournament_id;
  perform public.notify_user_dedupe(new.user_id,'favori_ajoute','♥ Tournoi en favori',
    coalesce(t.title,'Ce tournoi') || ' est dans tes favoris. On te préviendra s’il se remplit ou si une place se libère.',
    new.tournament_id,null,'favori_ajoute:' || new.tournament_id::text || ':' || new.created_at::text,false);
  return new;
end;
$$;
revoke all on function public.notify_favorite_change() from public, anon, authenticated;
drop trigger if exists tournament_favorites_notify on public.tournament_favorites;
create trigger tournament_favorites_notify after insert on public.tournament_favorites
  for each row execute function public.notify_favorite_change();

-- ---------- Tournois : créé, brouillon, publié, modifié, annulé ----------
create or replace function public.notify_tournament_published(p_tournament_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare t public.tournaments%rowtype; u record;
begin
  select * into t from public.tournaments where id = p_tournament_id;
  if not found or t.status <> 'published' then return; end if;
  perform public.notify_user_dedupe(t.organizer_id,'tournoi_publie','🎉 Tournoi publié',
    t.title || ' est publié à ' || t.city || '. Les équipes peuvent se préinscrire.',
    t.id,null,'tournoi_publie:' || t.id::text || ':' || coalesce(t.published_at,now())::text,false);
  for u in select id from auth.users where id <> t.organizer_id loop
    perform public.notify_user_dedupe(u.id,'nouveau_tournoi','🏐 Nouveau tournoi',
      t.title || ' · ' || t.format || ' ' || lower(t.genre) || ' à ' || t.city || '. Préinscription sans paiement, prix à régler sur place.',
      t.id,null,'nouveau_tournoi:' || t.id::text,false);
  end loop;
end;
$$;
revoke all on function public.notify_tournament_published(uuid) from public, anon, authenticated;

create or replace function public.notify_tournament_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare destinataire record; changements text;
begin
  if tg_op = 'INSERT' then
    if new.status = 'published' then
      perform public.notify_tournament_published(new.id);
    else
      perform public.notify_user_dedupe(new.organizer_id,'tournoi_brouillon_cree','📝 Brouillon créé',
        'Ton brouillon ' || new.title || ' est enregistré. Il n’est visible que par toi jusqu’à publication.',
        new.id,null,'tournoi_brouillon:' || new.id::text,false);
    end if;
    return new;
  end if;

  if tg_op = 'DELETE' then
    perform public.notify_user_dedupe(old.organizer_id,'tournoi_brouillon_supprime','🗑️ Brouillon supprimé',
      'Le brouillon ' || old.title || ' a été supprimé.',null,null,
      'tournoi_supprime:' || old.id::text,false);
    return old;
  end if;

  if old.status is distinct from new.status then
    if new.status = 'published' then
      perform public.notify_tournament_published(new.id);
    elsif new.status = 'cancelled' then
      for destinataire in
        select distinct user_id from (
          select captain_id as user_id from public.registrations
           where tournament_id = new.id and status in ('confirmee','en_attente_validation','liste_attente')
          union select user_id from public.tournament_favorites where tournament_id = new.id
          union select new.organizer_id
        ) s
      loop
        perform public.notify_user_dedupe(destinataire.user_id,'tournoi_annule','❌ Tournoi annulé',
          new.title || ' à ' || new.city || ' est annulé par l’organisateur.',
          new.id,null,'tournoi_annule:' || new.id::text || ':' || new.updated_at::text,true);
      end loop;
    elsif old.status = 'published' and new.status = 'draft' then
      for destinataire in
        select distinct user_id from (
          select captain_id as user_id from public.registrations
           where tournament_id = new.id and status in ('confirmee','en_attente_validation','liste_attente')
          union select user_id from public.tournament_favorites where tournament_id = new.id
          union select new.organizer_id
        ) s
      loop
        perform public.notify_user_dedupe(destinataire.user_id,'tournoi_depublie','Tournoi dépublié',
          new.title || ' n’est plus publié pour le moment.',new.id,null,
          'tournoi_depublie:' || new.id::text || ':' || new.updated_at::text,false);
      end loop;
    end if;
    return new;
  end if;

  if new.status = 'published' and (
       new.title is distinct from old.title or new.starts_at is distinct from old.starts_at
    or new.ends_at is distinct from old.ends_at or new.address is distinct from old.address
    or new.city is distinct from old.city or new.venue_name is distinct from old.venue_name
    or new.price_cents is distinct from old.price_cents
    or new.capacity_teams is distinct from old.capacity_teams
    or new.registration_deadline is distinct from old.registration_deadline
    or new.validation_mode is distinct from old.validation_mode) then
    changements := concat_ws(', ',
      case when new.starts_at is distinct from old.starts_at then 'date/heure' end,
      case when new.address is distinct from old.address or new.city is distinct from old.city
             or new.venue_name is distinct from old.venue_name then 'lieu' end,
      case when new.price_cents is distinct from old.price_cents then 'prix sur place' end,
      case when new.capacity_teams is distinct from old.capacity_teams then 'nombre d’équipes' end,
      case when new.registration_deadline is distinct from old.registration_deadline then 'date limite' end,
      case when new.title is distinct from old.title then 'titre' end);
    for destinataire in
      select distinct user_id from (
        select captain_id as user_id from public.registrations
         where tournament_id = new.id and status in ('confirmee','en_attente_validation','liste_attente')
        union select user_id from public.tournament_favorites where tournament_id = new.id
      ) s where user_id <> new.organizer_id
    loop
      perform public.notify_user_dedupe(destinataire.user_id,'tournoi_modifie','✏️ Tournoi modifié',
        new.title || ' a été modifié (' || changements || '). Vérifie la fiche avant de venir.',
        new.id,null,'tournoi_modifie:' || new.id::text || ':' || date_trunc('minute',new.updated_at)::text,false);
    end loop;
    perform public.notify_user_dedupe(new.organizer_id,'tournoi_modifie_organisateur','✏️ Modifications enregistrées',
      'Les modifications de ' || new.title || ' (' || changements || ') sont en ligne ; les équipes concernées et les favoris sont prévenus.',
      new.id,null,'tournoi_modifie_orga:' || new.id::text || ':' || date_trunc('minute',new.updated_at)::text,false);
    if new.capacity_teams > old.capacity_teams then
      perform public.notify_favorites_places(new.id,'favori_place_liberee');
    end if;
  end if;
  return new;
end;
$$;
revoke all on function public.notify_tournament_change() from public, anon, authenticated;
drop trigger if exists tournaments_notify on public.tournaments;
create trigger tournaments_notify after insert or update or delete on public.tournaments
  for each row execute function public.notify_tournament_change();

-- ---------- Préinscriptions : compléments (présence, pointage, complet) ----------
create or replace function public.notify_registration_extra()
returns trigger language plpgsql security definer set search_path = public as $$
declare t public.tournaments%rowtype; restantes integer;
begin
  select * into t from public.tournaments where id = new.tournament_id;
  if not found then return new; end if;

  if tg_op = 'UPDATE' and old.attendance_confirmed_at is null
     and new.attendance_confirmed_at is not null then
    perform public.notify_user_dedupe(t.organizer_id,'presence_confirmee','✅ Présence confirmée',
      new.team_name || ' a confirmé sa présence pour ' || t.title || '.',
      t.id,new.id,'presence_confirmee:' || new.id::text,false);
    perform public.notify_user_dedupe(new.captain_id,'presence_confirmee_capitaine','✅ Présence confirmée',
      'Ta présence pour ' || t.title || ' est confirmée. Prix à régler sur place ou auprès de l’organisateur.',
      t.id,new.id,'presence_confirmee_cap:' || new.id::text,false);
  end if;

  if tg_op = 'UPDATE' and old.checked_in_at is null and new.checked_in_at is not null then
    perform public.notify_user_dedupe(new.captain_id,'pointage_confirme','🎟️ Pointage confirmé',
      new.team_name || ' est pointée pour ' || t.title || '. Bon tournoi !',
      t.id,new.id,'pointage:' || new.id::text,true);
    perform public.notify_user_dedupe(t.organizer_id,'pointage_equipe','🎟️ Équipe pointée',
      new.team_name || ' vient d’être pointée pour ' || t.title || '.',
      t.id,new.id,'pointage_orga:' || new.id::text,true);
  end if;

  if tg_op = 'UPDATE' and new.status = 'annulee' and new.cancelled_by = 'capitaine'
     and old.status is distinct from new.status then
    perform public.notify_user_dedupe(new.captain_id,'annulation_capitaine_confirmee','↩️ Préinscription annulée',
      'La préinscription de ' || new.team_name || ' à ' || t.title || ' est annulée. Ta place est libérée.',
      t.id,new.id,'annulation_cap:' || new.id::text,false);
  end if;

  if new.status in ('confirmee','en_attente_validation') then
    select greatest(t.capacity_teams - count(*),0) into restantes
      from public.registrations
     where tournament_id = t.id and status in ('confirmee','en_attente_validation');
    if restantes = 0 then
      perform public.notify_user_dedupe(t.organizer_id,'tournoi_complet_organisateur','🎉 Tournoi complet',
        t.title || ' est complet : ' || t.capacity_teams || ' équipes préinscrites.',
        t.id,new.id,'tournoi_complet_orga:' || t.id::text || ':' || new.id::text,false);
    elsif restantes <= 3 and tg_op = 'INSERT' then
      perform public.notify_user_dedupe(t.organizer_id,'tournoi_presque_complet_organisateur','🔥 Plus que ' || restantes || ' place(s)',
        t.title || ' se remplit : plus que ' || restantes || ' place(s).',
        t.id,new.id,'tournoi_presque_orga:' || t.id::text || ':' || restantes::text || ':' || current_date::text,false);
    end if;
  end if;
  return new;
end;
$$;
revoke all on function public.notify_registration_extra() from public, anon, authenticated;
drop trigger if exists registrations_notify_extra on public.registrations;
create trigger registrations_notify_extra
  after insert or update of status, attendance_confirmed_at, checked_in_at
  on public.registrations for each row execute function public.notify_registration_extra();

-- La confirmation de présence notifie via le déclencheur ci-dessus :
-- on retire la notification directe de l'ancienne fonction (anti-doublon).
create or replace function public.confirm_my_attendance(p_registration_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.registrations%rowtype; t public.tournaments%rowtype;
begin
  if auth.uid() is null then raise exception 'Non connecté.'; end if;
  select * into r from public.registrations
   where id = p_registration_id and captain_id = auth.uid() for update;
  if not found then raise exception 'Préinscription introuvable.'; end if;
  if r.status <> 'confirmee' then raise exception 'Seule une équipe confirmée peut confirmer sa présence.'; end if;
  select * into t from public.tournaments where id = r.tournament_id;
  if t.starts_at <= now() then raise exception 'Ce tournoi a déjà commencé.'; end if;
  if r.attendance_confirmed_at is null then
    update public.registrations set attendance_confirmed_at = now()
     where id = r.id returning * into r;
  end if;
  return public.my_registration_json(r);
end;
$$;
revoke all on function public.confirm_my_attendance(uuid) from public, anon;
grant execute on function public.confirm_my_attendance(uuid) to authenticated;

-- ---------- Rappels veille / matin / 2 h, jour J, après tournoi ----------
create or replace function public.generate_due_notifications(p_user_id uuid default null)
returns integer language plpgsql security definer set search_path = public as $$
declare
  ligne record; reglages jsonb; envoyees integer := 0;
  cible_veille timestamptz; cible_matin timestamptz; cible_2h timestamptz; cible_avis timestamptz;
begin
  for ligne in
    select r.id as registration_id, r.team_name, r.status, r.captain_id,
           r.attendance_confirmed_at, t.id as tournament_id, t.title, t.city,
           t.starts_at, t.ends_at, t.organizer_id, t.price_cents
      from public.registrations r
      join public.tournaments t on t.id = r.tournament_id
     where t.status = 'published'
       and r.status in ('confirmee','en_attente_validation','liste_attente')
       and (p_user_id is null or r.captain_id = p_user_id or t.organizer_id = p_user_id)
       and t.starts_at > now() - interval '3 days'
       and t.starts_at < now() + interval '3 days'
  loop
    cible_veille := (((ligne.starts_at at time zone 'Europe/Paris')::date - 1) + time '18:00')
      at time zone 'Europe/Paris';
    cible_matin := ((ligne.starts_at at time zone 'Europe/Paris')::date + time '08:00')
      at time zone 'Europe/Paris';
    cible_2h := ligne.starts_at - interval '2 hours';
    cible_avis := (((coalesce(ligne.ends_at, ligne.starts_at + interval '6 hours')
      at time zone 'Europe/Paris')::date + 1) + time '10:00') at time zone 'Europe/Paris';

    select settings into reglages from public.user_settings where user_id = ligne.captain_id;

    if ligne.status = 'confirmee' and now() >= cible_veille and now() < ligne.starts_at
       and coalesce((reglages ->> 'rappel_veille')::boolean,true) then
      perform public.notify_user_dedupe(ligne.captain_id,'rappel_veille','⏰ Tournoi demain',
        ligne.title || ' à ' || ligne.city || ', c’est demain. '
          || case when ligne.attendance_confirmed_at is null
                  then 'Confirme ta présence dans Mes préinscriptions, ou annule si ton équipe ne peut plus venir.'
                  else 'Présence confirmée, parfait. Prix à régler sur place.' end,
        ligne.tournament_id,ligne.registration_id,'rappel_veille:' || ligne.registration_id::text,false);
      envoyees := envoyees + 1;
      if ligne.attendance_confirmed_at is null then
        perform public.notify_user_dedupe(ligne.organizer_id,'presence_non_confirmee','⚠️ Présence non confirmée',
          ligne.team_name || ' n’a pas encore confirmé sa présence pour ' || ligne.title || ' (demain).',
          ligne.tournament_id,ligne.registration_id,'presence_non_conf_veille:' || ligne.registration_id::text,false);
      end if;
    end if;

    if ligne.status = 'confirmee' and now() >= cible_matin and now() < ligne.starts_at
       and coalesce((reglages ->> 'rappel_matin')::boolean,true) then
      perform public.notify_user_dedupe(ligne.captain_id,'jour_j','🏐 C’est le jour J !',
        ligne.title || ' à ' || ligne.city || ' aujourd’hui. Prépare ton QR de pointage et le prix à régler sur place.',
        ligne.tournament_id,ligne.registration_id,'jour_j:' || ligne.registration_id::text,true);
      envoyees := envoyees + 1;
    end if;

    if ligne.status = 'confirmee' and now() >= cible_2h and now() < ligne.starts_at
       and coalesce((reglages ->> 'rappel_2h')::boolean,true) then
      perform public.notify_user_dedupe(ligne.captain_id,'rappel_2h','⏰ Plus que 2 h',
        ligne.title || ' commence dans environ 2 h à ' || ligne.city || '.'
          || case when ligne.attendance_confirmed_at is null then ' Ta présence n’est pas encore confirmée !' else '' end,
        ligne.tournament_id,ligne.registration_id,'rappel_2h:' || ligne.registration_id::text,true);
      envoyees := envoyees + 1;
      if ligne.attendance_confirmed_at is null then
        perform public.notify_user_dedupe(ligne.organizer_id,'presence_non_confirmee','⚠️ Présence non confirmée',
          ligne.team_name || ' n’a toujours pas confirmé sa présence pour ' || ligne.title || ' (dans environ 2 h).',
          ligne.tournament_id,ligne.registration_id,'presence_non_conf_2h:' || ligne.registration_id::text,true);
      end if;
    end if;

    if ligne.status = 'liste_attente' and now() >= cible_veille and now() < ligne.starts_at
       and coalesce((reglages ->> 'rappel_veille')::boolean,true) then
      perform public.notify_user_dedupe(ligne.captain_id,'rappel_liste_attente','🕐 Toujours en liste d’attente',
        ligne.title || ' est demain et ton équipe est encore en liste d’attente. Si une place se libère, tu montes automatiquement et on te prévient.',
        ligne.tournament_id,ligne.registration_id,'rappel_attente:' || ligne.registration_id::text,false);
    end if;

    if ligne.status = 'confirmee' and now() >= cible_avis then
      perform public.notify_user_dedupe(ligne.captain_id,'avis_a_donner','⭐ Comment s’est passé le tournoi ?',
        'Donne ton avis sur ' || ligne.title || ' depuis Mes préinscriptions : ça aide l’organisateur et les autres équipes.',
        ligne.tournament_id,ligne.registration_id,'avis_a_donner:' || ligne.registration_id::text,false);
      envoyees := envoyees + 1;
    end if;
  end loop;

  -- Résumé organisateur veille + jour J (une fois par tournoi).
  for ligne in
    select t.id as tournament_id, t.title, t.city, t.starts_at, t.organizer_id,
           count(r.id) filter (where r.status = 'confirmee') as confirmees,
           count(r.id) filter (where r.status = 'confirmee' and r.attendance_confirmed_at is not null) as presentes,
           count(r.id) filter (where r.status = 'liste_attente') as attente
      from public.tournaments t
      left join public.registrations r on r.tournament_id = t.id
     where t.status = 'published'
       and (p_user_id is null or t.organizer_id = p_user_id)
       and t.starts_at > now() and t.starts_at < now() + interval '3 days'
     group by t.id, t.title, t.city, t.starts_at, t.organizer_id
  loop
    cible_veille := (((ligne.starts_at at time zone 'Europe/Paris')::date - 1) + time '18:00')
      at time zone 'Europe/Paris';
    cible_matin := ((ligne.starts_at at time zone 'Europe/Paris')::date + time '08:00')
      at time zone 'Europe/Paris';
    select settings into reglages from public.user_settings where user_id = ligne.organizer_id;
    if now() >= cible_veille and coalesce((reglages ->> 'rappel_veille')::boolean,true) then
      perform public.notify_user_dedupe(ligne.organizer_id,'rappel_organisateur_veille','⏰ Ton tournoi est demain',
        ligne.title || ' : ' || ligne.confirmees || ' équipe(s) confirmée(s), '
          || ligne.presentes || ' présence(s) confirmée(s), ' || ligne.attente || ' en liste d’attente.',
        ligne.tournament_id,null,'rappel_orga_veille:' || ligne.tournament_id::text,false);
    end if;
    if now() >= cible_matin and coalesce((reglages ->> 'rappel_matin')::boolean,true) then
      perform public.notify_user_dedupe(ligne.organizer_id,'jour_j_organisateur','🏐 Jour J de ton tournoi',
        ligne.title || ' à ' || ligne.city || ' aujourd’hui : ' || ligne.presentes || '/'
          || ligne.confirmees || ' présence(s) confirmée(s). Feuille de présence et QR dans Équipes préinscrites.',
        ligne.tournament_id,null,'jour_j_orga:' || ligne.tournament_id::text,true);
    end if;
  end loop;
  return envoyees;
end;
$$;
revoke all on function public.generate_due_notifications(uuid) from public, anon, authenticated;

create or replace function public.refresh_my_notifications()
returns integer language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return 0; end if;
  return public.generate_due_notifications(auth.uid());
end;
$$;
revoke all on function public.refresh_my_notifications() from public, anon;
grant execute on function public.refresh_my_notifications() to authenticated;

-- Planification serveur toutes les 15 minutes si pg_cron est disponible.
do $$
begin
  begin
    create extension if not exists pg_cron;
  exception when others then null;
  end;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'spikeup-notifications-rappels';
    perform cron.schedule('spikeup-notifications-rappels','*/15 * * * *',
      'select public.generate_due_notifications(null)');
  end if;
exception when others then null;
end;
$$;

-- Temps réel du centre de notifications si la publication existe.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables
                      where pubname = 'supabase_realtime' and schemaname = 'public'
                        and tablename = 'notifications') then
    alter publication supabase_realtime add table public.notifications;
  end if;
exception when others then null;
end;
$$;
