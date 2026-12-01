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
  v_previous text;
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

  select sr.reaction into v_previous
  from public.song_reactions sr
  where sr.round_id = p_round_id and sr.player_id = p_player_id;
  if v_previous is not null then
    raise exception 'Sua reação já foi registrada e não pode ser alterada nesta rodada';
  end if;

  if p_reaction = 'love' then
    select count(*)::integer into v_love_used
    from public.song_reaction_quota_uses qu
    where qu.game_id = p_game_id and qu.player_id = p_player_id and qu.reaction = 'love';
    if v_love_used >= 3 then
      raise exception 'Você já usou seus 3 corações nesta partida';
    end if;
  elsif p_reaction = 'hate' then
    select count(*)::integer into v_hate_used
    from public.song_reaction_quota_uses qu
    where qu.game_id = p_game_id and qu.player_id = p_player_id and qu.reaction = 'hate';
    if v_hate_used >= 3 then
      raise exception 'Você já usou suas 3 reações de ódio nesta partida';
    end if;
  end if;

  if p_reaction in ('love', 'hate') then
    insert into public.song_reaction_quota_uses(game_id, round_id, player_id, reaction)
    values (p_game_id, p_round_id, p_player_id, p_reaction);
  end if;

  insert into public.song_reactions(game_id, round_id, player_id, reaction)
  values (p_game_id, p_round_id, p_player_id, p_reaction);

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

revoke all on function public.cast_song_reaction(uuid, uuid, uuid, text, text) from public, authenticated;
grant execute on function public.cast_song_reaction(uuid, uuid, uuid, text, text) to anon;

