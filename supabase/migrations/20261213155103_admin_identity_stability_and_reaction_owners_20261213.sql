create or replace function public.admin_set_owner_name(
  p_game_id uuid,
  p_password text,
  p_name text
) returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_name text := nullif(btrim(p_name), '');
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;
  if v_name is null or length(v_name) > 32 then
    raise exception 'Informe um nome de 1 a 32 caracteres para o administrador';
  end if;
  insert into public.players(game_id, name, avatar_emoji, is_admin_owner)
  values (p_game_id, v_name, '👑', true)
  on conflict (game_id) where is_admin_owner
  do update set name = excluded.name, avatar_emoji = '👑';
  return true;
end;
$function$;

revoke all on function public.admin_set_owner_name(uuid, text, text) from public, authenticated;
grant execute on function public.admin_set_owner_name(uuid, text, text) to anon;

create or replace function public.cast_vote(p_round_id uuid, p_player_id uuid, p_session_token text, p_choice_player_id uuid)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_game uuid;
  v_session_hash text;
  v_legacy_hash text;
begin
  select r.game_id into v_game
  from public.rounds r
  where r.id = p_round_id and r.status = 'voting' and now() < r.ends_at;
  if v_game is null then raise exception 'A votação não está aberta'; end if;

  if exists(select 1 from public.players p where p.id = p_player_id and p.game_id = v_game and p.is_admin_owner) then
    raise exception 'O administrador pode ser escolhido, mas não pode votar';
  end if;

  v_session_hash := public.hash_session_token(p_session_token || ':' || v_game::text);
  v_legacy_hash := public.hash_session_token(p_session_token);
  if not exists (
    select 1 from public.player_sessions ps
    where ps.player_id = p_player_id
      and (ps.session_token_hash = v_session_hash or ps.session_token_hash = v_legacy_hash)
  ) then raise exception 'Jogador inválido'; end if;
  if not exists(select 1 from public.players p where p.id = p_player_id and p.game_id = v_game and not p.is_admin_owner) then
    raise exception 'Jogador inválido';
  end if;
  if not exists(select 1 from public.players p where p.id = p_choice_player_id and p.game_id = v_game) then
    raise exception 'Escolha inválida';
  end if;

  insert into public.votes(round_id, player_id, choice_player_id)
  values (p_round_id, p_player_id, p_choice_player_id)
  on conflict (round_id, player_id)
  do update set choice_player_id = excluded.choice_player_id, created_at = now();
  return true;
end;
$function$;

revoke all on function public.cast_vote(uuid, uuid, text, uuid) from public, authenticated;
grant execute on function public.cast_vote(uuid, uuid, text, uuid) to anon;

create or replace function public.admin_start_final(p_game_id uuid, p_password text)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id, p_password) then raise exception 'Senha administrativa inválida'; end if;
  if exists(select 1 from public.rounds r where r.game_id = p_game_id and r.status in ('voting', 'results', 'reveal')) then
    raise exception 'Ainda existe uma rodada em andamento';
  end if;
  if exists (
    select 1 from public.songs s where s.game_id = p_game_id and not exists (
      select 1 from public.song_owners so join public.players p on p.id = so.player_id
      where so.song_id = s.id and p.game_id = p_game_id
    )
  ) or exists (
    select 1 from public.songs s join public.song_owners so on so.song_id = s.id
    left join public.players p on p.id = so.player_id
    where s.game_id = p_game_id and p.game_id is distinct from p_game_id
  ) then raise exception 'Existem músicas com dono não mapeado ou inválido'; end if;

  delete from public.final_results fr where fr.game_id = p_game_id;
  insert into public.final_results(game_id, player_id, score, rank)
  select p.game_id, p.id,
    coalesce(sum(case when exists (
      select 1 from public.round_owners ro where ro.round_id = r.id and ro.player_id = v.choice_player_id
    ) then 1 else 0 end), 0)::int, 1
  from public.players p
  left join public.votes v on v.player_id = p.id
  left join public.rounds r on r.id = v.round_id and r.game_id = p_game_id
  left join public.songs s on s.id = r.song_id and s.game_id = p_game_id
  where p.game_id = p_game_id and not p.is_admin_owner
  group by p.game_id, p.id;

  update public.final_results fr set rank = q.calculated_rank
  from (
    select fr2.player_id, rank() over(order by fr2.score desc)::int as calculated_rank
    from public.final_results fr2 where fr2.game_id = p_game_id
  ) q
  where fr.game_id = p_game_id and fr.player_id = q.player_id;
  delete from public.public_rankings where game_id = p_game_id;
  update public.games set phase = 'final_ranking', final_reveal_rank = null where id = p_game_id;
  return true;
end;
$function$;

 drop function if exists public.get_song_reaction_rankings(uuid);
create function public.get_song_reaction_rankings(p_game_id uuid)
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
  with totals as (
    select sr.reaction, s.id as song_id, s.title, s.artist, s.album_art_url, s.spotify_url,
      coalesce(string_agg(distinct p.name, ', ' order by p.name), 'Dono não identificado') as owners,
      count(*)::bigint as reaction_count
    from public.song_reactions sr
    join public.rounds r on r.id = sr.round_id and r.game_id = p_game_id
    join public.songs s on s.id = r.song_id and s.game_id = p_game_id
    left join public.song_owners so on so.song_id = s.id
    left join public.players p on p.id = so.player_id and p.game_id = p_game_id
    where sr.game_id = p_game_id
    group by sr.reaction, s.id, s.title, s.artist, s.album_art_url, s.spotify_url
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
revoke all on function public.get_song_reaction_rankings(uuid) from public, authenticated;
grant execute on function public.get_song_reaction_rankings(uuid) to anon;

drop function if exists public.admin_get_song_reaction_rankings(uuid, text);
create function public.admin_get_song_reaction_rankings(p_game_id uuid, p_password text)
returns table(reaction text, ranking_position integer, song_id uuid, title text, artist text, album_art_url text, spotify_url text, owner_player_names text, reaction_count bigint)
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id, p_password) then raise exception 'Senha administrativa inválida'; end if;
  return query
  with totals as (
    select sr.reaction, s.id as song_id, s.title, s.artist, s.album_art_url, s.spotify_url,
      coalesce(string_agg(distinct p.name, ', ' order by p.name), 'Dono não identificado') as owners,
      count(*)::bigint as reaction_count
    from public.song_reactions sr
    join public.rounds r on r.id = sr.round_id and r.game_id = p_game_id
    join public.songs s on s.id = r.song_id and s.game_id = p_game_id
    left join public.song_owners so on so.song_id = s.id
    left join public.players p on p.id = so.player_id and p.game_id = p_game_id
    where sr.game_id = p_game_id
    group by sr.reaction, s.id, s.title, s.artist, s.album_art_url, s.spotify_url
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
revoke all on function public.admin_get_song_reaction_rankings(uuid, text) from public, authenticated;
grant execute on function public.admin_get_song_reaction_rankings(uuid, text) to anon;
