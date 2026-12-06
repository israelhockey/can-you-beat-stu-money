-- Can You Beat Stu Money? : database setup
-- Paste this whole file into Supabase > SQL Editor > New query, then press Run.
-- Safe to run again: it only creates what is missing and replaces the functions.
--
-- Security model: the tables are locked (row level security on, no policies), so the
-- public "anon" key can't read or change them directly. The game only talks to the
-- functions below, which check the player's token or PIN before doing anything.
-- PINs are stored as bcrypt hashes, never as plain text.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.players (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  name_key     text not null unique,
  pin_hash     text not null,
  token        text not null unique default encode(extensions.gen_random_bytes(24), 'hex'),
  wins         int  not null default 0,
  losses       int  not null default 0,
  ties         int  not null default 0,
  goals        int  not null default 0,
  shots        int  not null default 0,
  streak       int  not null default 0,
  best_streak  int  not null default 0,
  failed       int  not null default 0,
  locked_until timestamptz,
  created_at   timestamptz not null default now(),
  last_seen    timestamptz not null default now()
);

create table if not exists public.matches (
  id               uuid primary key default gen_random_uuid(),
  challenger_id    uuid not null references public.players(id) on delete cascade,
  opponent_id      uuid references public.players(id) on delete cascade, -- null = open challenge
  challenger_shots text not null check (challenger_shots ~ '^[01]{5}$'),
  opponent_shots   text check (opponent_shots ~ '^[01]{5}$'),
  status           text not null default 'pending' check (status in ('pending', 'done')),
  winner_id        uuid references public.players(id),               -- null + done = tie
  created_at       timestamptz not null default now(),
  finished_at      timestamptz
);
create index if not exists matches_opponent_idx   on public.matches (opponent_id, status);
create index if not exists matches_challenger_idx on public.matches (challenger_id, status);

alter table public.players enable row level security;
alter table public.matches enable row level security;
revoke all on public.players, public.matches from anon, authenticated;

create or replace function public._goals(s text) returns int
language sql immutable as $$ select length(replace(coalesce(s, ''), '0', '')) $$;

-- Sign in, or create the player the first time a name is used.
create or replace function public.enter(p_name text, p_pin text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare
  n text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  k text;
  p players;
  is_new boolean := false;
begin
  if length(n) < 2 or length(n) > 16 then return json_build_object('error', 'Name must be 2 to 16 characters'); end if;
  if coalesce(p_pin, '') !~ '^[0-9]{4}$' then return json_build_object('error', 'PIN must be 4 digits'); end if;
  k := lower(n);
  select * into p from players where name_key = k;
  if not found then
    insert into players (name, name_key, pin_hash) values (n, k, crypt(p_pin, gen_salt('bf'))) returning * into p;
    is_new := true;
  else
    if p.locked_until is not null and p.locked_until > now() then
      return json_build_object('error', 'Too many wrong PINs. Try again in 10 minutes');
    end if;
    if p.pin_hash <> crypt(p_pin, p.pin_hash) then
      update players set failed = failed + 1,
        locked_until = case when failed + 1 >= 5 then now() + interval '10 minutes' end
      where id = p.id;
      return json_build_object('error', 'That name is taken and the PIN doesn''t match');
    end if;
    update players set failed = 0, locked_until = null, last_seen = now() where id = p.id;
  end if;
  return json_build_object('token', p.token, 'id', p.id, 'name', p.name, 'created', is_new);
end $$;

-- Everything the lobby shows, in one call.
create or replace function public.lobby(p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare me players;
begin
  select * into me from players where token = p_token;
  if not found then return json_build_object('error', 'signed_out'); end if;
  update players set last_seen = now() where id = me.id;
  return json_build_object(
    'me', json_build_object('id', me.id, 'name', me.name, 'wins', me.wins, 'losses', me.losses, 'ties', me.ties,
                            'goals', me.goals, 'shots', me.shots, 'streak', me.streak, 'best_streak', me.best_streak),
    'inbox', coalesce((select json_agg(x order by x.created_at desc) from (
        select m.id, m.created_at, c.id as from_id, c.name as from_name, _goals(m.challenger_shots) as score
        from matches m join players c on c.id = m.challenger_id
        where m.status = 'pending' and m.opponent_id = me.id) x), '[]'::json),
    'sent', coalesce((select json_agg(x order by x.created_at desc) from (
        select m.id, m.created_at, m.opponent_id, o.name as opponent_name, _goals(m.challenger_shots) as score
        from matches m left join players o on o.id = m.opponent_id
        where m.status = 'pending' and m.challenger_id = me.id) x), '[]'::json),
    'recent', coalesce((select json_agg(x order by x.finished_at desc) from (
        select m.id, m.finished_at, m.challenger_id, c.name as challenger_name, m.opponent_id, o.name as opponent_name,
               m.challenger_shots, m.opponent_shots, m.winner_id
        from matches m join players c on c.id = m.challenger_id join players o on o.id = m.opponent_id
        where m.status = 'done' and (m.challenger_id = me.id or m.opponent_id = me.id)
        order by m.finished_at desc limit 20) x), '[]'::json),
    'leaderboard', coalesce((select json_agg(x) from (
        select id, name, wins, losses, ties, goals, shots from players
        where wins + losses + ties > 0
        order by wins desc, wins::float / greatest(wins + losses + ties, 1) desc, goals desc
        limit 50) x), '[]'::json),
    'players', coalesce((select json_agg(x) from (
        select id, name, wins, losses, ties from players where id <> me.id
        order by last_seen desc limit 500) x), '[]'::json)
  );
end $$;

-- Post your 5 shots as a challenge. p_opponent = null makes an open challenge anyone can take.
create or replace function public.challenge(p_token text, p_opponent uuid, p_shots text) returns json
language plpgsql security definer set search_path = public as $$
declare me players; opp players; mid uuid;
begin
  select * into me from players where token = p_token;
  if not found then return json_build_object('error', 'signed_out'); end if;
  if coalesce(p_shots, '') !~ '^[01]{5}$' then return json_build_object('error', 'Bad shots'); end if;
  if (select count(*) from matches where challenger_id = me.id and status = 'pending') >= 20 then
    return json_build_object('error', 'You have 20 challenges waiting. Wait for some answers first');
  end if;
  if p_opponent is not null then
    select * into opp from players where id = p_opponent;
    if not found or opp.id = me.id then return json_build_object('error', 'Player not found'); end if;
    if exists (select 1 from matches where challenger_id = me.id and opponent_id = opp.id and status = 'pending') then
      return json_build_object('error', 'You already have a challenge waiting on ' || opp.name);
    end if;
  end if;
  insert into matches (challenger_id, opponent_id, challenger_shots) values (me.id, p_opponent, p_shots) returning id into mid;
  return json_build_object('id', mid, 'opponent_name', opp.name, 'score', _goals(p_shots));
end $$;

-- Look up one challenge (for links sent on WhatsApp).
create or replace function public.get_match(p_token text, p_id uuid) returns json
language plpgsql security definer set search_path = public as $$
declare me players; m matches; cn text; onm text;
begin
  select * into me from players where token = p_token;
  if not found then return json_build_object('error', 'signed_out'); end if;
  select * into m from matches where id = p_id;
  if not found then return json_build_object('error', 'That challenge doesn''t exist anymore'); end if;
  select name into cn from players where id = m.challenger_id;
  select name into onm from players where id = m.opponent_id;
  return json_build_object('id', m.id, 'status', m.status, 'challenger_id', m.challenger_id, 'challenger_name', cn,
    'opponent_id', m.opponent_id, 'opponent_name', onm, 'score', _goals(m.challenger_shots), 'winner_id', m.winner_id,
    'challenger_shots', case when m.status = 'done' then m.challenger_shots end, 'opponent_shots', m.opponent_shots,
    'mine', m.challenger_id = me.id,
    'playable', m.status = 'pending' and m.challenger_id <> me.id and (m.opponent_id is null or m.opponent_id = me.id));
end $$;

-- Answer a challenge with your 5 shots. Records update for both players.
create or replace function public.play(p_token text, p_id uuid, p_shots text) returns json
language plpgsql security definer set search_path = public as $$
declare me players; m matches; a int; b int; w uuid; cn text;
begin
  select * into me from players where token = p_token;
  if not found then return json_build_object('error', 'signed_out'); end if;
  if coalesce(p_shots, '') !~ '^[01]{5}$' then return json_build_object('error', 'Bad shots'); end if;
  select * into m from matches where id = p_id for update;
  if not found then return json_build_object('error', 'That challenge doesn''t exist anymore'); end if;
  if m.status <> 'pending' then return json_build_object('error', 'Someone already answered this challenge'); end if;
  if m.challenger_id = me.id then return json_build_object('error', 'You can''t answer your own challenge'); end if;
  if m.opponent_id is not null and m.opponent_id <> me.id then return json_build_object('error', 'This challenge is for someone else'); end if;
  a := _goals(m.challenger_shots); b := _goals(p_shots);
  w := case when a > b then m.challenger_id when b > a then me.id end;
  update matches set opponent_id = me.id, opponent_shots = p_shots, status = 'done', winner_id = w, finished_at = now() where id = m.id;
  update players set
      wins   = wins   + (case when w = id then 1 else 0 end),
      losses = losses + (case when w is not null and w <> id then 1 else 0 end),
      ties   = ties   + (case when w is null then 1 else 0 end),
      goals  = goals  + (case when id = me.id then b else a end),
      shots  = shots  + 5,
      streak = case when w = id then streak + 1 else 0 end,
      best_streak = greatest(best_streak, case when w = id then streak + 1 else 0 end)
    where id in (m.challenger_id, me.id);
  select name into cn from players where id = m.challenger_id;
  return json_build_object('id', m.id, 'challenger_id', m.challenger_id, 'challenger_name', cn,
    'challenger_shots', m.challenger_shots, 'opponent_shots', p_shots, 'winner_id', w);
end $$;

-- Take back a challenge nobody has answered yet.
create or replace function public.cancel(p_token text, p_id uuid) returns json
language plpgsql security definer set search_path = public as $$
declare me players;
begin
  select * into me from players where token = p_token;
  if not found then return json_build_object('error', 'signed_out'); end if;
  delete from matches where id = p_id and challenger_id = me.id and status = 'pending';
  return json_build_object('ok', true);
end $$;

revoke all on function public._goals(text) from public, anon, authenticated;
revoke all on function public.enter(text, text), public.lobby(text), public.challenge(text, uuid, text),
  public.get_match(text, uuid), public.play(text, uuid, text), public.cancel(text, uuid) from public;
grant execute on function public.enter(text, text), public.lobby(text), public.challenge(text, uuid, text),
  public.get_match(text, uuid), public.play(text, uuid, text), public.cancel(text, uuid) to anon, authenticated;
