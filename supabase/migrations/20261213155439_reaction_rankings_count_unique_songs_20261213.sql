create or replace function public.get_song_reaction_rankings(p_game_id uuid)
returns table(reaction text, ranking_position integer, song_id uuid, title text, artist text, album_art_url text, spotify_url text, owner_player_names text, reaction_count bigint)
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not exists(select 1 from public.games g where g.id = p_game_id and g.song_rankings_revealed = true) then
    raise exception 'Os rankings das músicas ainda não foram revelados';
  end if;
  return query
  with owner_names as (
    select so.song_id, string_agg(distinct p.name, ', ' order by p.name) as owners
    from public.song_owners so join public.players p on p.id = so.player_id and p.game_id = p_game_id
    group by so.song_id
  ), totals as (
    select sr.reaction, s.id as song_id, s.title, s.artist, s.album_art_url, s.spotify_url,
      coalesce(onames.owners, 'Dono não identificado') as owners, count(*)::bigint as reaction_count
    from public.song_reactions sr
    join public.rounds r on r.id = sr.round_id and r.game_id = p_game_id
    join public.songs s on s.id = r.song_id and s.game_id = p_game_id
    left join owner_names onames on onames.song_id = s.id
    where sr.game_id = p_game_id
    group by sr.reaction, s.id, s.title, s.artist, s.album_art_url, s.spotify_url, onames.owners
  ), ranked as (
    select t.*, rank() over(partition by t.reaction order by t.reaction_count desc)::integer as place from totals t
  )
  select ranked.reaction, ranked.place, ranked.song_id, ranked.title, ranked.artist,
    ranked.album_art_url, ranked.spotify_url, ranked.owners, ranked.reaction_count
  from ranked where ranked.place <= 3
  order by case ranked.reaction when 'dislike' then 1 when 'like' then 2 when 'love' then 3 else 4 end,
    ranked.place, ranked.title;
end;
$function$;

create or replace function public.admin_get_song_reaction_rankings(p_game_id uuid, p_password text)
returns table(reaction text, ranking_position integer, song_id uuid, title text, artist text, album_art_url text, spotify_url text, owner_player_names text, reaction_count bigint)
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id, p_password) then raise exception 'Senha administrativa inválida'; end if;
  return query
  with owner_names as (
    select so.song_id, string_agg(distinct p.name, ', ' order by p.name) as owners
    from public.song_owners so join public.players p on p.id = so.player_id and p.game_id = p_game_id
    group by so.song_id
  ), totals as (
    select sr.reaction, s.id as song_id, s.title, s.artist, s.album_art_url, s.spotify_url,
      coalesce(onames.owners, 'Dono não identificado') as owners, count(*)::bigint as reaction_count
    from public.song_reactions sr
    join public.rounds r on r.id = sr.round_id and r.game_id = p_game_id
    join public.songs s on s.id = r.song_id and s.game_id = p_game_id
    left join owner_names onames on onames.song_id = s.id
    where sr.game_id = p_game_id
    group by sr.reaction, s.id, s.title, s.artist, s.album_art_url, s.spotify_url, onames.owners
  ), ranked as (
    select t.*, rank() over(partition by t.reaction order by t.reaction_count desc)::integer as place from totals t
  )
  select ranked.reaction, ranked.place, ranked.song_id, ranked.title, ranked.artist,
    ranked.album_art_url, ranked.spotify_url, ranked.owners, ranked.reaction_count
  from ranked where ranked.place <= 3
  order by case ranked.reaction when 'dislike' then 1 when 'like' then 2 when 'love' then 3 else 4 end,
    ranked.place, ranked.title;
end;
$function$;
