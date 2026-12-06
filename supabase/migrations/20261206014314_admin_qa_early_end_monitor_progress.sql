create or replace function public.admin_start_final(p_game_id uuid, p_password text)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;

  if exists (
    select 1 from public.rounds r
    where r.game_id = p_game_id and r.status in ('voting', 'results', 'reveal')
  ) then
    raise exception 'Ainda existe uma rodada em andamento';
  end if;

  if exists (
    select 1
    from public.songs s
    where s.game_id = p_game_id
      and not exists (
        select 1
        from public.song_owners so
        join public.players p on p.id = so.player_id
        where so.song_id = s.id and p.game_id = p_game_id
      )
  ) or exists (
    select 1
    from public.songs s
    join public.song_owners so on so.song_id = s.id
    left join public.players p on p.id = so.player_id
    where s.game_id = p_game_id and p.game_id is distinct from p_game_id
  ) then
    raise exception 'Existem músicas com dono não mapeado ou inválido';
  end if;

  delete from public.final_results fr where fr.game_id = p_game_id;

  insert into public.final_results(game_id, player_id, score, rank)
  select p.game_id, p.id,
    coalesce(sum(case when exists (
      select 1
      from public.round_owners ro
      where ro.round_id = r.id and ro.player_id = v.choice_player_id
    ) then 1 else 0 end), 0)::int,
    1
  from public.players p
  left join public.votes v on v.player_id = p.id
  left join public.rounds r on r.id = v.round_id and r.game_id = p_game_id
  left join public.songs s on s.id = r.song_id and s.game_id = p_game_id
  where p.game_id = p_game_id
  group by p.game_id, p.id;

  update public.final_results fr
  set rank = q.calculated_rank
  from (
    select fr2.player_id, rank() over(order by fr2.score desc)::int as calculated_rank
    from public.final_results fr2
    where fr2.game_id = p_game_id
  ) q
  where fr.game_id = p_game_id and fr.player_id = q.player_id;

  delete from public.public_rankings where game_id = p_game_id;

  update public.games g
  set phase = 'final_ranking', final_reveal_rank = null
  where g.id = p_game_id;

  return true;
end;
$function$;

create or replace function public.get_monitor_round_progress(p_round_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_game_id uuid;
  v_result jsonb;
begin
  select r.game_id into v_game_id
  from public.rounds r
  where r.id = p_round_id;
  if v_game_id is null then raise exception 'Rodada não encontrada'; end if;

  select jsonb_build_object(
    'answered_count', (select count(*)::int from public.votes v where v.round_id = p_round_id),
    'total_players', (select count(*)::int from public.players p where p.game_id = v_game_id and not p.is_admin_owner),
    'missing_players', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'avatar_emoji', p.avatar_emoji)
        order by p.joined_at, p.name)
      from public.players p
      where p.game_id = v_game_id and not p.is_admin_owner
        and not exists (select 1 from public.votes v where v.round_id = p_round_id and v.player_id = p.id)
    ), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$function$;

revoke all on function public.get_monitor_round_progress(uuid) from public, authenticated;
grant execute on function public.get_monitor_round_progress(uuid) to anon;

