alter table public.players
  add column if not exists is_admin_owner boolean not null default false;

create unique index if not exists players_one_admin_owner_per_game_idx
  on public.players (game_id)
  where is_admin_owner;

create or replace function public.admin_owner_name_links(
  p_game_id uuid,
  p_password text
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_result jsonb;
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;

  with owner_tokens as (
    select distinct s.id as song_id,
      btrim(token.name) as sheet_owner_name,
      public.normalize_owner_name(token.name) as normalized_name
    from public.songs s
    cross join lateral regexp_split_to_table(coalesce(s.owner, ''), '\s*\|\s*') as token(name)
    where s.game_id = p_game_id
      and public.normalize_owner_name(token.name) is not null
  ), grouped_names as (
    select ot.normalized_name,
      min(ot.sheet_owner_name) as sheet_owner_name,
      count(distinct ot.song_id)::integer as song_count
    from owner_tokens ot
    group by ot.normalized_name
  ), resolved as (
    select gn.sheet_owner_name,
      gn.normalized_name,
      gn.song_count,
      case when coalesce(mapped_player.is_admin_owner, false)
        then '__admin__' else coalesce(mapped_player.id::text, exact_match.player_id::text) end as mapped_player_id,
      coalesce(mapped_player.is_admin_owner, false) as is_admin_owner,
      (link.player_id is null and exact_match.player_id is not null) as is_auto_match
    from grouped_names gn
    left join public.owner_name_links link
      on link.game_id = p_game_id and link.normalized_name = gn.normalized_name
    left join public.players mapped_player
      on mapped_player.id = link.player_id and mapped_player.game_id = p_game_id
    left join lateral (
      select (array_agg(p.id))[1] as player_id
      from public.players p
      where p.game_id = p_game_id
        and not p.is_admin_owner
        and public.normalize_owner_name(p.name) = gn.normalized_name
      having count(*) = 1
    ) exact_match on true
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'sheet_owner_name', r.sheet_owner_name,
      'normalized_name', r.normalized_name,
      'song_count', r.song_count,
      'mapped_player_id', r.mapped_player_id,
      'is_admin_owner', r.is_admin_owner,
      'is_auto_match', r.is_auto_match
    ) order by r.sheet_owner_name), '[]'::jsonb)
  into v_result
  from resolved r;

  return v_result;
end;
$function$;

create or replace function public.admin_save_owner_name_links(
  p_game_id uuid,
  p_password text,
  p_links jsonb
) returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_item jsonb;
  v_owner_name text;
  v_normalized_name text;
  v_selected_id text;
  v_player_id uuid;
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;
  if jsonb_typeof(p_links) is distinct from 'array' then
    raise exception 'A lista de vínculos é inválida';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(p_links) e(value)
    group by public.normalize_owner_name(e.value ->> 'sheet_owner_name')
    having count(*) > 1
  ) then
    raise exception 'Um nome da planilha aparece mais de uma vez na lista';
  end if;

  delete from public.owner_name_links where game_id = p_game_id;

  for v_item in select e.value from jsonb_array_elements(p_links) e(value)
  loop
    v_owner_name := nullif(btrim(v_item ->> 'sheet_owner_name'), '');
    v_normalized_name := public.normalize_owner_name(v_owner_name);
    v_selected_id := nullif(v_item ->> 'player_id', '');
    v_player_id := null;

    if v_normalized_name is null then
      raise exception 'Um nome da planilha está vazio';
    end if;
    if not exists (
      select 1
      from public.songs s
      cross join lateral regexp_split_to_table(coalesce(s.owner, ''), '\s*\|\s*') as token(name)
      where s.game_id = p_game_id
        and public.normalize_owner_name(token.name) = v_normalized_name
    ) then
      raise exception 'O nome da planilha não existe mais nesta partida: %', v_owner_name;
    end if;

    if v_selected_id = '__admin__' then
      insert into public.players(game_id, name, avatar_emoji, is_admin_owner)
      values (p_game_id, 'Administrador', '🎧', true)
      on conflict (game_id) where is_admin_owner
      do update set name = excluded.name, avatar_emoji = excluded.avatar_emoji
      returning id into v_player_id;
    elsif v_selected_id is not null then
      begin
        v_player_id := v_selected_id::uuid;
      exception when invalid_text_representation then
        raise exception 'Um jogador selecionado é inválido';
      end;
      if not exists (
        select 1 from public.players p
        where p.id = v_player_id and p.game_id = p_game_id and not p.is_admin_owner
      ) then
        raise exception 'Um jogador selecionado não pertence a esta partida';
      end if;
    end if;

    if v_player_id is not null then
      insert into public.owner_name_links(game_id, normalized_name, sheet_owner_name, player_id)
      values (p_game_id, v_normalized_name, v_owner_name, v_player_id);
    end if;
  end loop;

  perform public.sync_game_song_owner_links(p_game_id);
  return true;
end;
$function$;

create or replace function public.admin_player_connections(p_game_id uuid, p_password text)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare v_result jsonb;
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'player_id', p.id,
    'name', p.name,
    'avatar_emoji', p.avatar_emoji,
    'last_seen_at', pp.last_seen_at,
    'is_online', coalesce(pp.last_seen_at >= now() - interval '45 seconds', false),
    'connection_status', case
      when pp.last_seen_at is null then 'never_seen'
      when pp.last_seen_at >= now() - interval '45 seconds' then 'online'
      else 'offline'
    end
  ) order by p.joined_at, p.name), '[]'::jsonb)
  into v_result
  from public.players p
  left join public.player_presence pp on pp.player_id = p.id
  where p.game_id = p_game_id and not p.is_admin_owner;
  return v_result;
end;
$function$;

create or replace function public.get_round_progress(p_round_id uuid)
returns table(answered_count integer, total_players integer)
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare v_game_id uuid;
begin
  select game_id into v_game_id from public.rounds where id = p_round_id;
  if v_game_id is null then raise exception 'Rodada nao encontrada'; end if;
  return query
  select
    (select count(*)::int from public.votes v where v.round_id = p_round_id),
    (select count(*)::int from public.players p where p.game_id = v_game_id and not p.is_admin_owner);
end;
$function$;

create or replace function public.admin_round_progress(p_game_id uuid, p_password text, p_round_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare v_result jsonb;
begin
  if not public.verify_admin(p_game_id, p_password) then raise exception 'Senha administrativa invalida'; end if;
  if not exists (select 1 from public.rounds where id = p_round_id and game_id = p_game_id) then
    raise exception 'Rodada invalida';
  end if;
  select jsonb_build_object(
    'answered_count', (select count(*)::int from public.votes v where v.round_id = p_round_id),
    'total_players', (select count(*)::int from public.players p where p.game_id = p_game_id and not p.is_admin_owner),
    'missing_players', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name) order by p.joined_at, p.name)
      from public.players p
      where p.game_id = p_game_id and not p.is_admin_owner
        and not exists (select 1 from public.votes v where v.round_id = p_round_id and v.player_id = p.id)
    ), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$function$;

create or replace function public.get_round_missing_players(p_round_id uuid, p_session_token text)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_game_id uuid;
  v_player_id uuid;
  v_game_hash text;
  v_legacy_hash text;
  v_result jsonb;
begin
  select r.game_id into v_game_id from public.rounds r where r.id = p_round_id;
  if v_game_id is null then raise exception 'Rodada não encontrada'; end if;
  v_game_hash := public.hash_session_token(p_session_token || ':' || v_game_id::text);
  v_legacy_hash := public.hash_session_token(p_session_token);
  select ps.player_id into v_player_id
  from public.player_sessions ps join public.players p on p.id = ps.player_id
  where p.game_id = v_game_id and ps.session_token_hash in (v_game_hash, v_legacy_hash)
  limit 1;
  if v_player_id is null then raise exception 'Sessão de jogador inválida'; end if;
  select jsonb_build_object(
    'answered_count', (select count(*)::int from public.votes v where v.round_id = p_round_id),
    'total_players', (select count(*)::int from public.players p where p.game_id = v_game_id and not p.is_admin_owner),
    'missing_players', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name) order by p.joined_at, p.name)
      from public.players p
      where p.game_id = v_game_id and not p.is_admin_owner
        and not exists (select 1 from public.votes v where v.round_id = p_round_id and v.player_id = p.id)
    ), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$function$;

revoke all on function public.admin_owner_name_links(uuid, text) from public, authenticated;
grant execute on function public.admin_owner_name_links(uuid, text) to anon;
revoke all on function public.admin_save_owner_name_links(uuid, text, jsonb) from public, authenticated;
grant execute on function public.admin_save_owner_name_links(uuid, text, jsonb) to anon;
revoke all on function public.admin_player_connections(uuid, text) from public, authenticated;
grant execute on function public.admin_player_connections(uuid, text) to anon;

