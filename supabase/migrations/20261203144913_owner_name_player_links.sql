create or replace function public.normalize_owner_name(p_name text)
returns text
language sql
immutable
parallel safe
set search_path to 'public', 'pg_temp'
as $function$
  select nullif(lower(regexp_replace(btrim(coalesce(p_name, '')), '[[:space:]]+', ' ', 'g')), '');
$function$;

create table if not exists public.owner_name_links (
  game_id uuid not null references public.games(id) on delete cascade,
  normalized_name text not null,
  sheet_owner_name text not null,
  player_id uuid references public.players(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (game_id, normalized_name)
);

alter table public.owner_name_links enable row level security;
revoke all on table public.owner_name_links from public, anon, authenticated;

create or replace function public.sync_song_owner_links(p_song_id uuid)
returns void
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_game_id uuid;
  v_primary_owner_id uuid;
begin
  select s.game_id into v_game_id
  from public.songs s
  where s.id = p_song_id;

  if v_game_id is null then
    return;
  end if;

  delete from public.song_owners so where so.song_id = p_song_id;

  insert into public.song_owners(song_id, player_id)
  select distinct p_song_id, resolved.player_id
  from (
    select coalesce(link.player_id, exact_match.player_id) as player_id
    from public.songs s
    cross join lateral regexp_split_to_table(coalesce(s.owner, ''), '\s*\|\s*') as owner_part(name)
    left join public.owner_name_links link
      on link.game_id = s.game_id
     and link.normalized_name = public.normalize_owner_name(owner_part.name)
    left join lateral (
      select (array_agg(p.id))[1] as player_id
      from public.players p
      where p.game_id = s.game_id
        and public.normalize_owner_name(p.name) = public.normalize_owner_name(owner_part.name)
      having count(*) = 1
    ) exact_match on true
    where s.id = p_song_id
      and public.normalize_owner_name(owner_part.name) is not null
  ) resolved
  where resolved.player_id is not null
  on conflict (song_id, player_id) do nothing;

  select so.player_id into v_primary_owner_id
  from public.song_owners so
  join public.players p on p.id = so.player_id and p.game_id = v_game_id
  where so.song_id = p_song_id
  order by p.joined_at nulls last, p.name, p.id
  limit 1;

  update public.songs s
  set owner_player_id = v_primary_owner_id
  where s.id = p_song_id;
end;
$function$;

create or replace function public.sync_game_song_owner_links(p_game_id uuid)
returns void
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_song_id uuid;
begin
  for v_song_id in
    select s.id from public.songs s where s.game_id = p_game_id
  loop
    perform public.sync_song_owner_links(v_song_id);
  end loop;
end;
$function$;

create or replace function public.sync_song_owner_links_trigger()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  perform public.sync_song_owner_links(new.id);
  return new;
end;
$function$;

create or replace function public.sync_player_owner_name_links_trigger()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
begin
  perform public.sync_game_song_owner_links(new.game_id);
  return new;
end;
$function$;

drop trigger if exists songs_sync_owner_name_links on public.songs;
create trigger songs_sync_owner_name_links
after insert or update of owner on public.songs
for each row execute function public.sync_song_owner_links_trigger();

drop trigger if exists players_sync_owner_name_links_insert on public.players;
create trigger players_sync_owner_name_links_insert
after insert on public.players
for each row execute function public.sync_player_owner_name_links_trigger();

drop trigger if exists players_sync_owner_name_links_update on public.players;
create trigger players_sync_owner_name_links_update
after update of name on public.players
for each row execute function public.sync_player_owner_name_links_trigger();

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
      coalesce(link.player_id, exact_match.player_id) as mapped_player_id,
      (link.player_id is null and exact_match.player_id is not null) as is_auto_match
    from grouped_names gn
    left join public.owner_name_links link
      on link.game_id = p_game_id and link.normalized_name = gn.normalized_name
    left join lateral (
      select (array_agg(p.id))[1] as player_id
      from public.players p
      where p.game_id = p_game_id
        and public.normalize_owner_name(p.name) = gn.normalized_name
      having count(*) = 1
    ) exact_match on true
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'sheet_owner_name', r.sheet_owner_name,
      'normalized_name', r.normalized_name,
      'song_count', r.song_count,
      'mapped_player_id', r.mapped_player_id,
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
    v_player_id := nullif(v_item ->> 'player_id', '')::uuid;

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
    if v_player_id is not null and not exists (
      select 1 from public.players p
      where p.id = v_player_id and p.game_id = p_game_id
    ) then
      raise exception 'Um jogador selecionado não pertence a esta partida';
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

revoke all on function public.normalize_owner_name(text) from public, anon, authenticated;
revoke all on function public.sync_song_owner_links(uuid) from public, anon, authenticated;
revoke all on function public.sync_game_song_owner_links(uuid) from public, anon, authenticated;
revoke all on function public.sync_song_owner_links_trigger() from public, anon, authenticated;
revoke all on function public.sync_player_owner_name_links_trigger() from public, anon, authenticated;
revoke all on function public.admin_owner_name_links(uuid, text) from public, authenticated;
grant execute on function public.admin_owner_name_links(uuid, text) to anon;
revoke all on function public.admin_save_owner_name_links(uuid, text, jsonb) from public, authenticated;
grant execute on function public.admin_save_owner_name_links(uuid, text, jsonb) to anon;

do $block$
declare
  v_game_id uuid;
begin
  for v_game_id in select g.id from public.games g loop
    perform public.sync_game_song_owner_links(v_game_id);
  end loop;
end;
$block$;

