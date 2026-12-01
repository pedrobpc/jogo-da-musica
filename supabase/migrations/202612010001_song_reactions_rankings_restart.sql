alter table public.games
  add column if not exists song_rankings_revealed boolean not null default false;

create table if not exists public.song_reactions (
  id uuid primary key default extensions.gen_random_uuid(),
  game_id uuid not null references public.games(id) on delete cascade,
  round_id uuid not null references public.rounds(id) on delete cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  reaction text not null check (reaction in ('like', 'dislike', 'love', 'hate')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (round_id, player_id)
);

create index if not exists song_reactions_game_reaction_idx
  on public.song_reactions (game_id, reaction, round_id);
create index if not exists song_reactions_player_usage_idx
  on public.song_reactions (game_id, player_id, reaction);

-- Keep a permanent usage record for capped reactions, even if a player later
-- changes the reaction currently shown for that round.
create table if not exists public.song_reaction_quota_uses (
  game_id uuid not null references public.games(id) on delete cascade,
  round_id uuid not null references public.rounds(id) on delete cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  reaction text not null check (reaction in ('love', 'hate')),
  used_at timestamptz not null default now(),
  primary key (round_id, player_id, reaction)
);
create index if not exists song_reaction_quota_uses_player_idx
  on public.song_reaction_quota_uses (game_id, player_id, reaction);
alter table public.song_reaction_quota_uses enable row level security;
revoke all on table public.song_reaction_quota_uses from anon, authenticated;

alter table public.song_reactions enable row level security;
revoke all on table public.song_reactions from anon, authenticated;

create or replace function public.cast_song_reaction(
  p_game_id uuid,
  p_round_id uuid,
  p_player_id uuid,
  p_session_token text,
  p_reaction text
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_status text;
  v_title text;
  v_session_hash text;
  v_legacy_hash text;
  v_love_used integer;
  v_hate_used integer;
begin
  if p_reaction not in ('like', 'dislike', 'love', 'hate') then
    raise exception 'Reação inválida';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_game_id::text || ':' || p_player_id::text, 0));

  select r.status, r.revealed_title
    into v_status, v_title
  from public.rounds r
  join public.games g on g.id = r.game_id and g.current_round_id = r.id
  where r.id = p_round_id and r.game_id = p_game_id
  for update of r, g;

  if v_status is distinct from 'reveal' or nullif(v_title, '') is null then
    raise exception 'As reações ficam abertas após a revelação da música e até o fim da rodada';
  end if;

  v_session_hash := public.hash_session_token(p_session_token || ':' || p_game_id::text);
  v_legacy_hash := public.hash_session_token(p_session_token);
  if not exists (
    select 1 from public.player_sessions ps
    where ps.player_id = p_player_id
      and (ps.session_token_hash = v_session_hash or ps.session_token_hash = v_legacy_hash)
  ) or not exists (
    select 1 from public.players p where p.id = p_player_id and p.game_id = p_game_id
  ) then
    raise exception 'Jogador inválido';
  end if;

  if p_reaction in ('love', 'hate') then
    if not exists (
      select 1 from public.song_reaction_quota_uses qu
      where qu.round_id = p_round_id and qu.player_id = p_player_id and qu.reaction = p_reaction
    ) then
      if p_reaction = 'love' then
        select count(*)::integer into v_love_used
        from public.song_reaction_quota_uses qu
        where qu.game_id = p_game_id and qu.player_id = p_player_id and qu.reaction = 'love';
        if v_love_used >= 3 then
          raise exception 'Você já usou seus 3 corações nesta partida';
        end if;
      else
        select count(*)::integer into v_hate_used
        from public.song_reaction_quota_uses qu
        where qu.game_id = p_game_id and qu.player_id = p_player_id and qu.reaction = 'hate';
        if v_hate_used >= 3 then
          raise exception 'Você já usou suas 3 reações de ódio nesta partida';
        end if;
      end if;
      insert into public.song_reaction_quota_uses(game_id, round_id, player_id, reaction)
      values (p_game_id, p_round_id, p_player_id, p_reaction);
    end if;
  end if;

  insert into public.song_reactions(game_id, round_id, player_id, reaction)
  values (p_game_id, p_round_id, p_player_id, p_reaction)
  on conflict (round_id, player_id)
  do update set reaction = excluded.reaction, updated_at = now();

  select count(*) filter (where qu.reaction = 'love')::integer,
         count(*) filter (where qu.reaction = 'hate')::integer
    into v_love_used, v_hate_used
  from public.song_reaction_quota_uses qu
  where qu.game_id = p_game_id and qu.player_id = p_player_id;

  return jsonb_build_object(
    'reaction', p_reaction,
    'love_used', coalesce(v_love_used, 0),
    'hate_used', coalesce(v_hate_used, 0)
  );
end;
$function$;

create or replace function public.get_round_reactions(
  p_game_id uuid,
  p_round_id uuid,
  p_player_id uuid,
  p_session_token text
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_status text;
  v_session_hash text;
  v_legacy_hash text;
  v_counts jsonb;
  v_reaction text;
  v_love_used integer;
  v_hate_used integer;
begin
  select r.status into v_status
  from public.rounds r
  join public.games g on g.id = r.game_id and g.current_round_id = r.id
  where r.id = p_round_id and r.game_id = p_game_id;

  if v_status not in ('reveal', 'done') then
    raise exception 'Esta rodada não está disponível para consultar reações';
  end if;

  v_session_hash := public.hash_session_token(p_session_token || ':' || p_game_id::text);
  v_legacy_hash := public.hash_session_token(p_session_token);
  if not exists (
    select 1 from public.player_sessions ps
    where ps.player_id = p_player_id
      and (ps.session_token_hash = v_session_hash or ps.session_token_hash = v_legacy_hash)
  ) or not exists (
    select 1 from public.players p where p.id = p_player_id and p.game_id = p_game_id
  ) then
    raise exception 'Jogador inválido';
  end if;

  select coalesce(jsonb_object_agg(q.reaction, q.amount), '{}'::jsonb)
    into v_counts
  from (
    select sr.reaction, count(*)::integer as amount
    from public.song_reactions sr
    where sr.round_id = p_round_id
    group by sr.reaction
  ) q;

  select sr.reaction into v_reaction
  from public.song_reactions sr
  where sr.round_id = p_round_id and sr.player_id = p_player_id;

  select count(*) filter (where qu.reaction = 'love')::integer,
         count(*) filter (where qu.reaction = 'hate')::integer
    into v_love_used, v_hate_used
  from public.song_reaction_quota_uses qu
  where qu.game_id = p_game_id and qu.player_id = p_player_id;

  return jsonb_build_object(
    'counts', v_counts,
    'my_reaction', v_reaction,
    'love_used', coalesce(v_love_used, 0),
    'hate_used', coalesce(v_hate_used, 0),
    'love_remaining', greatest(0, 3 - coalesce(v_love_used, 0)),
    'hate_remaining', greatest(0, 3 - coalesce(v_hate_used, 0)),
    'open', v_status = 'reveal'
  );
end;
$function$;

create or replace function public.get_song_reaction_rankings(p_game_id uuid)
returns table (
  reaction text,
  ranking_position integer,
  song_id uuid,
  title text,
  artist text,
  album_art_url text,
  spotify_url text,
  reaction_count bigint
)
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not exists (
    select 1 from public.games g
    where g.id = p_game_id and g.song_rankings_revealed = true
  ) then
    raise exception 'Os rankings das músicas ainda não foram revelados';
  end if;

  return query
  with totals as (
    select sr.reaction, s.id as song_id, s.title, s.artist, s.album_art_url, s.spotify_url,
           count(*)::bigint as reaction_count
    from public.song_reactions sr
    join public.rounds r on r.id = sr.round_id and r.game_id = p_game_id
    join public.songs s on s.id = r.song_id and s.game_id = p_game_id
    where sr.game_id = p_game_id
    group by sr.reaction, s.id, s.title, s.artist, s.album_art_url, s.spotify_url
  ), ranked as (
    select t.*, rank() over (partition by t.reaction order by t.reaction_count desc)::integer as place
    from totals t
  )
  select ranked.reaction, ranked.place, ranked.song_id, ranked.title, ranked.artist,
         ranked.album_art_url, ranked.spotify_url, ranked.reaction_count
  from ranked
  where ranked.place <= 3
  order by case ranked.reaction when 'dislike' then 1 when 'like' then 2 when 'love' then 3 else 4 end,
           ranked.place, ranked.title;
end;
$function$;

create or replace function public.admin_get_song_reaction_rankings(p_game_id uuid, p_password text)
returns table (
  reaction text,
  ranking_position integer,
  song_id uuid,
  title text,
  artist text,
  album_art_url text,
  spotify_url text,
  reaction_count bigint
)
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;

  return query
  with totals as (
    select sr.reaction, s.id as song_id, s.title, s.artist, s.album_art_url, s.spotify_url,
           count(*)::bigint as reaction_count
    from public.song_reactions sr
    join public.rounds r on r.id = sr.round_id and r.game_id = p_game_id
    join public.songs s on s.id = r.song_id and s.game_id = p_game_id
    where sr.game_id = p_game_id
    group by sr.reaction, s.id, s.title, s.artist, s.album_art_url, s.spotify_url
  ), ranked as (
    select t.*, rank() over (partition by t.reaction order by t.reaction_count desc)::integer as place
    from totals t
  )
  select ranked.reaction, ranked.place, ranked.song_id, ranked.title, ranked.artist,
         ranked.album_art_url, ranked.spotify_url, ranked.reaction_count
  from ranked
  where ranked.place <= 3
  order by case ranked.reaction when 'dislike' then 1 when 'like' then 2 when 'love' then 3 else 4 end,
           ranked.place, ranked.title;
end;
$function$;

create or replace function public.admin_start_song_rankings(p_game_id uuid, p_password text)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;
  perform public.admin_start_final(p_game_id, p_password);
  update public.games g set song_rankings_revealed = true where g.id = p_game_id;
  return true;
end;
$function$;

create or replace function public.admin_begin_player_rankings(p_game_id uuid, p_password text)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;
  if not exists (
    select 1 from public.games g
    where g.id = p_game_id and g.phase = 'final_ranking' and g.song_rankings_revealed = true
  ) then
    raise exception 'A etapa dos rankings das músicas ainda não foi iniciada';
  end if;
  update public.games g set song_rankings_revealed = false where g.id = p_game_id;
  return true;
end;
$function$;

create or replace function public.admin_restart_game(p_game_id uuid, p_password text)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;

  perform 1 from public.games g where g.id = p_game_id for update;
  if not found then raise exception 'Partida não encontrada'; end if;

  update public.games g
  set phase = 'lobby', round_no = 0, current_round_id = null,
      final_reveal_rank = null, song_rankings_revealed = false
  where g.id = p_game_id;

  delete from public.public_rankings where game_id = p_game_id;
  delete from public.final_results where game_id = p_game_id;
  delete from public.song_reaction_quota_uses where game_id = p_game_id;
  delete from public.song_reactions where game_id = p_game_id;
  delete from public.votes where round_id in (select r.id from public.rounds r where r.game_id = p_game_id);
  delete from public.round_results where round_id in (select r.id from public.rounds r where r.game_id = p_game_id);
  delete from public.round_owners where round_id in (select r.id from public.rounds r where r.game_id = p_game_id);
  delete from public.rounds where game_id = p_game_id;

  update public.songs s set used = false where s.game_id = p_game_id;
  return true;
end;
$function$;

revoke all on function public.cast_song_reaction(uuid, uuid, uuid, text, text) from public, authenticated;
grant execute on function public.cast_song_reaction(uuid, uuid, uuid, text, text) to anon;
revoke all on function public.get_round_reactions(uuid, uuid, uuid, text) from public, authenticated;
grant execute on function public.get_round_reactions(uuid, uuid, uuid, text) to anon;
revoke all on function public.get_song_reaction_rankings(uuid) from public, authenticated;
grant execute on function public.get_song_reaction_rankings(uuid) to anon;
revoke all on function public.admin_get_song_reaction_rankings(uuid, text) from public, authenticated;
grant execute on function public.admin_get_song_reaction_rankings(uuid, text) to anon;
revoke all on function public.admin_start_song_rankings(uuid, text) from public, authenticated;
grant execute on function public.admin_start_song_rankings(uuid, text) to anon;
revoke all on function public.admin_begin_player_rankings(uuid, text) from public, authenticated;
grant execute on function public.admin_begin_player_rankings(uuid, text) to anon;
revoke all on function public.admin_restart_game(uuid, text) from public, authenticated;
grant execute on function public.admin_restart_game(uuid, text) to anon;

