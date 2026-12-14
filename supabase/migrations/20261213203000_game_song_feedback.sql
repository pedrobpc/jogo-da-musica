-- Expose per-player song ratings/reactions after the song rankings are revealed.

create or replace function public.get_game_song_feedback(p_game_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public','extensions','pg_temp'
as $function$
declare v_result jsonb;
begin
  if not exists(select 1 from public.games g where g.id=p_game_id and g.song_rankings_revealed) then
    raise exception 'Os resultados individuais das músicas ainda não foram revelados';
  end if;
  with per_song as (
    select r.song_id,
      jsonb_agg(jsonb_build_object(
        'player_id',p.id,
        'name',p.name,
        'avatar_emoji',p.avatar_emoji,
        'rating',rt.rating,
        'reaction',sr.reaction
      ) order by lower(p.name),p.id) as players
    from public.rounds r
    join public.players p on p.game_id=r.game_id and not p.is_admin_owner
    left join public.song_ratings rt on rt.round_id=r.id and rt.player_id=p.id
    left join public.song_reactions sr on sr.round_id=r.id and sr.player_id=p.id
    where r.game_id=p_game_id
    group by r.song_id
  )
  select coalesce(jsonb_agg(jsonb_build_object('song_id',song_id,'players',players) order by song_id),'[]'::jsonb)
    into v_result
    from per_song;
  return v_result;
end;
$function$;
revoke all on function public.get_game_song_feedback(uuid) from public, authenticated;
grant execute on function public.get_game_song_feedback(uuid) to anon;

