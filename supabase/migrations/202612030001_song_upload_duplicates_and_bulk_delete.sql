create or replace function public.admin_merge_duplicate_songs(
  p_game_id uuid,
  p_password text,
  p_song_ids uuid[]
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_phase text;
  v_selected_count integer;
  v_distinct_count integer;
  v_duplicate_keys integer;
  v_canonical_id uuid;
  v_owner_label text;
  v_primary_owner_id uuid;
  v_owner_count integer;
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;

  select g.phase into v_phase
  from public.games g
  where g.id = p_game_id
  for update;
  if not found then raise exception 'Partida não encontrada'; end if;
  if v_phase <> 'lobby' then
    raise exception 'Para unir músicas, primeiro reinicie a partida e volte à sala de espera';
  end if;
  if p_song_ids is null or cardinality(p_song_ids) < 2 then
    raise exception 'Selecione pelo menos duas músicas repetidas';
  end if;

  select count(distinct x.id)::integer into v_distinct_count
  from unnest(p_song_ids) x(id)
  where x.id is not null;
  if v_distinct_count <> cardinality(p_song_ids) then
    raise exception 'A seleção contém músicas repetidas ou inválidas';
  end if;

  select count(*)::integer into v_selected_count
  from public.songs s
  where s.game_id = p_game_id and s.id = any(p_song_ids);
  if v_selected_count <> cardinality(p_song_ids) then
    raise exception 'Uma das músicas não pertence a esta partida';
  end if;
  if exists (
    select 1 from public.songs s
    where s.game_id = p_game_id and s.id = any(p_song_ids) and s.used = true
  ) or exists (
    select 1 from public.rounds r
    where r.game_id = p_game_id and r.song_id = any(p_song_ids)
  ) then
    raise exception 'Músicas com histórico de rodada não podem ser unidas. Reinicie a partida primeiro.';
  end if;

  select count(distinct
    lower(regexp_replace(btrim(s.title), '\s+', ' ', 'g')) || chr(31) ||
    lower(regexp_replace(btrim(s.artist), '\s+', ' ', 'g'))
  )::integer into v_duplicate_keys
  from public.songs s
  where s.game_id = p_game_id and s.id = any(p_song_ids);
  if v_duplicate_keys <> 1 then
    raise exception 'Só é possível unir músicas com o mesmo título e artista';
  end if;

  select s.id into v_canonical_id
  from public.songs s
  where s.game_id = p_game_id and s.id = any(p_song_ids)
  order by s.sort_order nulls last, s.created_at, s.id
  limit 1;

  select string_agg(parts.owner_name, ' | ' order by parts.owner_name)
    into v_owner_label
  from (
    select distinct btrim(names.name) as owner_name
    from public.songs s
    cross join lateral regexp_split_to_table(coalesce(s.owner, ''), '\s*\|\s*') as names(name)
    where s.game_id = p_game_id and s.id = any(p_song_ids)
      and btrim(names.name) <> ''
  ) parts;

  insert into public.song_owners(song_id, player_id)
  select v_canonical_id, owners.player_id
  from (
    select so.player_id
    from public.song_owners so
    join public.songs s on s.id = so.song_id and s.game_id = p_game_id
    where so.song_id = any(p_song_ids)
    union
    select s.owner_player_id
    from public.songs s
    where s.game_id = p_game_id and s.id = any(p_song_ids)
      and s.owner_player_id is not null
  ) owners
  on conflict (song_id, player_id) do nothing;

  select so.player_id into v_primary_owner_id
  from public.song_owners so
  join public.players p on p.id = so.player_id and p.game_id = p_game_id
  where so.song_id = v_canonical_id
  order by p.joined_at nulls last, p.name, p.id
  limit 1;

  select count(*)::integer into v_owner_count
  from public.song_owners so
  join public.players p on p.id = so.player_id and p.game_id = p_game_id
  where so.song_id = v_canonical_id;

  update public.songs s
  set owner = coalesce(nullif(v_owner_label, ''), s.owner),
      owner_player_id = v_primary_owner_id
  where s.id = v_canonical_id and s.game_id = p_game_id;

  delete from public.songs s
  where s.game_id = p_game_id and s.id = any(p_song_ids)
    and s.id <> v_canonical_id;

  return jsonb_build_object(
    'canonical_song_id', v_canonical_id,
    'merged_count', v_selected_count - 1,
    'owner_count', coalesce(v_owner_count, 0)
  );
end;
$function$;

create or replace function public.admin_delete_all_songs(
  p_game_id uuid,
  p_password text
) returns integer
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_phase text;
  v_deleted integer;
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;

  select g.phase into v_phase
  from public.games g
  where g.id = p_game_id
  for update;
  if not found then raise exception 'Partida não encontrada'; end if;
  if v_phase <> 'lobby' then
    raise exception 'Reinicie a partida antes de excluir todas as músicas';
  end if;
  if exists (select 1 from public.rounds r where r.game_id = p_game_id) then
    raise exception 'Há histórico de rodadas. Reinicie a partida antes de excluir as músicas';
  end if;

  delete from public.song_owners so
  using public.songs s
  where so.song_id = s.id and s.game_id = p_game_id;

  delete from public.songs s where s.game_id = p_game_id;
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$function$;

revoke all on function public.admin_merge_duplicate_songs(uuid, text, uuid[]) from public, authenticated;
grant execute on function public.admin_merge_duplicate_songs(uuid, text, uuid[]) to anon;
revoke all on function public.admin_delete_all_songs(uuid, text) from public, authenticated;
grant execute on function public.admin_delete_all_songs(uuid, text) to anon;

