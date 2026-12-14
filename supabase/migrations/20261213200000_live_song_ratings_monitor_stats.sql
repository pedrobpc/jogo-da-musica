-- Live song reveal with parallel owner voting, half-star ratings, and group emoji quotas.

alter table public.games
  add column if not exists reaction_quota_generation integer not null default 0;

create table if not exists public.song_ratings (
  game_id uuid not null references public.games(id) on delete cascade,
  round_id uuid not null references public.rounds(id) on delete cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  rating numeric(2,1) not null check (rating >= 0.5 and rating <= 5 and rating * 2 = trunc(rating * 2)),
  created_at timestamptz not null default now(),
  primary key (round_id, player_id)
);
create index if not exists song_ratings_game_round_idx on public.song_ratings(game_id, round_id);
alter table public.song_ratings enable row level security;
revoke all on table public.song_ratings from anon, authenticated;

create table if not exists public.song_reaction_quota_grants (
  id uuid primary key default extensions.gen_random_uuid(),
  game_id uuid not null references public.games(id) on delete cascade,
  generation integer not null,
  reaction text not null check (reaction in ('love','hate')),
  created_at timestamptz not null default now()
);
create index if not exists song_reaction_quota_grants_current_idx
  on public.song_reaction_quota_grants(game_id, generation, reaction);
alter table public.song_reaction_quota_grants enable row level security;
revoke all on table public.song_reaction_quota_grants from anon, authenticated;

create or replace function public.bump_reaction_quota_generation_on_restart()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
begin
  if new.phase = 'lobby' and old.phase <> 'lobby' then
    new.reaction_quota_generation := old.reaction_quota_generation + 1;
  end if;
  return new;
end;
$function$;
revoke all on function public.bump_reaction_quota_generation_on_restart() from public, anon, authenticated;
drop trigger if exists reset_reaction_quotas_on_game_restart on public.games;
create trigger reset_reaction_quotas_on_game_restart
before update of phase on public.games
for each row execute function public.bump_reaction_quota_generation_on_restart();

create or replace function public.admin_reveal_song(p_game_id uuid, p_password text)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_round_id uuid;
  v_song_id uuid;
  v_title text;
  v_artist text;
  v_album text;
  v_spotify text;
begin
  if not public.verify_admin(p_game_id, p_password) then
    raise exception 'Senha administrativa inválida';
  end if;
  select g.current_round_id into v_round_id from public.games g where g.id = p_game_id for update;
  if v_round_id is null then raise exception 'Nenhuma rodada atual'; end if;
  select r.song_id into v_song_id from public.rounds r
    where r.id = v_round_id and r.game_id = p_game_id and r.status = 'voting';
  if v_song_id is null then raise exception 'A votação não está aberta'; end if;
  select s.title, s.artist, s.album_art_url, s.spotify_url
    into v_title, v_artist, v_album, v_spotify
    from public.songs s where s.id = v_song_id and s.game_id = p_game_id;
  if v_title is null then raise exception 'Não foi possível encontrar a música desta rodada'; end if;
  update public.rounds r
     set revealed_title = v_title,
         revealed_artist = v_artist,
         revealed_album_art_url = v_album,
         revealed_spotify_url = v_spotify
   where r.id = v_round_id and r.game_id = p_game_id and r.status = 'voting';
  return true;
end;
$function$;
revoke all on function public.admin_reveal_song(uuid,text) from public, authenticated;
grant execute on function public.admin_reveal_song(uuid,text) to anon;

create or replace function public.admin_grant_reaction_to_all(p_game_id uuid, p_password text, p_reaction text)
returns integer
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_generation integer;
  v_count integer;
begin
  if not public.verify_admin(p_game_id, p_password) then raise exception 'Senha administrativa inválida'; end if;
  if p_reaction not in ('love','hate') then raise exception 'Escolha 💛 ou 💩'; end if;
  select g.reaction_quota_generation into v_generation
    from public.games g where g.id = p_game_id for update;
  if v_generation is null then raise exception 'Partida não encontrada'; end if;
  insert into public.song_reaction_quota_grants(game_id, generation, reaction)
    values (p_game_id, v_generation, p_reaction);
  select count(*)::integer into v_count from public.song_reaction_quota_grants q
    where q.game_id = p_game_id and q.generation = v_generation and q.reaction = p_reaction;
  return v_count;
end;
$function$;
revoke all on function public.admin_grant_reaction_to_all(uuid,text,text) from public, authenticated;
grant execute on function public.admin_grant_reaction_to_all(uuid,text,text) to anon;

create or replace function public.cast_song_rating(
  p_game_id uuid, p_round_id uuid, p_player_id uuid, p_session_token text, p_rating numeric
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_title text;
  v_session_hash text;
  v_legacy_hash text;
begin
  if p_rating is null or p_rating < 0.5 or p_rating > 5 or p_rating * 2 <> trunc(p_rating * 2) then
    raise exception 'Escolha uma nota de meia estrela a cinco estrelas';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_game_id::text || ':' || p_player_id::text, 0));
  select r.revealed_title into v_title
    from public.rounds r join public.games g on g.id = r.game_id and g.current_round_id = r.id
   where r.id = p_round_id and r.game_id = p_game_id and r.status = 'voting' and now() < r.ends_at
   for update of r, g;
  if nullif(v_title, '') is null then raise exception 'A avaliação abre depois de o administrador revelar a música e termina com os palpites'; end if;
  v_session_hash := public.hash_session_token(p_session_token || ':' || p_game_id::text);
  v_legacy_hash := public.hash_session_token(p_session_token);
  if not exists(select 1 from public.player_sessions ps where ps.player_id=p_player_id and (ps.session_token_hash=v_session_hash or ps.session_token_hash=v_legacy_hash))
     or not exists(select 1 from public.players p where p.id=p_player_id and p.game_id=p_game_id and not p.is_admin_owner) then
    raise exception 'Jogador inválido';
  end if;
  insert into public.song_ratings(game_id,round_id,player_id,rating) values(p_game_id,p_round_id,p_player_id,p_rating)
    on conflict (round_id,player_id) do nothing;
  if not found then raise exception 'Sua avaliação desta música já foi registrada e não pode ser alterada'; end if;
  return jsonb_build_object('rating',p_rating);
end;
$function$;
revoke all on function public.cast_song_rating(uuid,uuid,uuid,text,numeric) from public, authenticated;
grant execute on function public.cast_song_rating(uuid,uuid,uuid,text,numeric) to anon;

create or replace function public.cast_song_reaction(
  p_game_id uuid, p_round_id uuid, p_player_id uuid, p_session_token text, p_reaction text
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions', 'pg_temp'
as $function$
declare
  v_title text;
  v_generation integer;
  v_session_hash text;
  v_legacy_hash text;
  v_base_limit integer;
  v_extra integer;
  v_used integer;
begin
  if p_reaction not in ('love','hate') then raise exception 'A reação deve ser 💛 ou 💩'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_game_id::text || ':' || p_player_id::text, 0));
  select r.revealed_title, g.reaction_quota_generation into v_title, v_generation
    from public.rounds r join public.games g on g.id=r.game_id and g.current_round_id=r.id
   where r.id=p_round_id and r.game_id=p_game_id and r.status='voting' and now()<r.ends_at
   for update of r,g;
  if nullif(v_title,'') is null then raise exception 'A reação abre depois de o administrador revelar a música e termina com os palpites'; end if;
  v_session_hash:=public.hash_session_token(p_session_token||':'||p_game_id::text);
  v_legacy_hash:=public.hash_session_token(p_session_token);
  if not exists(select 1 from public.player_sessions ps where ps.player_id=p_player_id and (ps.session_token_hash=v_session_hash or ps.session_token_hash=v_legacy_hash))
     or not exists(select 1 from public.players p where p.id=p_player_id and p.game_id=p_game_id and not p.is_admin_owner) then
    raise exception 'Jogador inválido';
  end if;
  if exists(select 1 from public.song_reactions sr where sr.round_id=p_round_id and sr.player_id=p_player_id) then
    raise exception 'Você já escolheu 💛 ou 💩 para esta música; a reação não pode ser alterada';
  end if;
  select ceil(count(*)::numeric/2)::integer into v_base_limit
    from public.players p where p.game_id=p_game_id and not p.is_admin_owner;
  select count(*)::integer into v_extra from public.song_reaction_quota_grants q
    where q.game_id=p_game_id and q.generation=v_generation and q.reaction=p_reaction;
  select count(*)::integer into v_used from public.song_reaction_quota_uses q
    where q.game_id=p_game_id and q.player_id=p_player_id and q.reaction=p_reaction;
  if v_used >= coalesce(v_base_limit,0)+coalesce(v_extra,0) then
    raise exception 'Você já usou todas as reações deste tipo nesta partida';
  end if;
  insert into public.song_reaction_quota_uses(game_id,round_id,player_id,reaction)
    values(p_game_id,p_round_id,p_player_id,p_reaction);
  insert into public.song_reactions(game_id,round_id,player_id,reaction)
    values(p_game_id,p_round_id,p_player_id,p_reaction);
  return jsonb_build_object('reaction',p_reaction,'used',v_used+1,'remaining',greatest(0,coalesce(v_base_limit,0)+coalesce(v_extra,0)-v_used-1));
end;
$function$;
revoke all on function public.cast_song_reaction(uuid,uuid,uuid,text,text) from public, authenticated;
grant execute on function public.cast_song_reaction(uuid,uuid,uuid,text,text) to anon;

create or replace function public.get_round_reactions(p_game_id uuid,p_round_id uuid,p_player_id uuid,p_session_token text)
returns jsonb
language plpgsql
security definer
set search_path to 'public','extensions','pg_temp'
as $function$
declare
  v_title text; v_status text; v_end timestamptz; v_generation integer;
  v_hash text; v_legacy text; v_my_reaction text; v_my_rating numeric;
  v_love_used integer; v_hate_used integer; v_love_extra integer; v_hate_extra integer; v_base integer;
  v_counts jsonb; v_ratings jsonb; v_avg numeric; v_rating_count integer;
begin
  select r.revealed_title,r.status,r.ends_at,g.reaction_quota_generation
    into v_title,v_status,v_end,v_generation
    from public.rounds r join public.games g on g.id=r.game_id and g.current_round_id=r.id
   where r.id=p_round_id and r.game_id=p_game_id;
  if v_title is null or v_status not in ('voting','reveal','done') then raise exception 'Esta música ainda não foi revelada'; end if;
  v_hash:=public.hash_session_token(p_session_token||':'||p_game_id::text); v_legacy:=public.hash_session_token(p_session_token);
  if not exists(select 1 from public.player_sessions ps where ps.player_id=p_player_id and (ps.session_token_hash=v_hash or ps.session_token_hash=v_legacy))
     or not exists(select 1 from public.players p where p.id=p_player_id and p.game_id=p_game_id and not p.is_admin_owner) then raise exception 'Jogador inválido'; end if;
  select coalesce(jsonb_object_agg(x.reaction,x.amount),'{}'::jsonb) into v_counts from (
    select sr.reaction,count(*)::int amount from public.song_reactions sr where sr.round_id=p_round_id and sr.reaction in ('love','hate') group by sr.reaction
  ) x;
  select sr.reaction into v_my_reaction from public.song_reactions sr where sr.round_id=p_round_id and sr.player_id=p_player_id;
  select rt.rating into v_my_rating from public.song_ratings rt where rt.round_id=p_round_id and rt.player_id=p_player_id;
  select coalesce(jsonb_object_agg(x.rating::text,x.amount),'{}'::jsonb) into v_ratings from (
    select rt.rating,count(*)::int amount from public.song_ratings rt where rt.round_id=p_round_id group by rt.rating
  ) x;
  select round(avg(rt.rating),2),count(*)::int into v_avg,v_rating_count from public.song_ratings rt where rt.round_id=p_round_id;
  select count(*) filter(where q.reaction='love')::int,count(*) filter(where q.reaction='hate')::int into v_love_used,v_hate_used
    from public.song_reaction_quota_uses q where q.game_id=p_game_id and q.player_id=p_player_id;
  select count(*) filter(where q.reaction='love')::int,count(*) filter(where q.reaction='hate')::int into v_love_extra,v_hate_extra
    from public.song_reaction_quota_grants q where q.game_id=p_game_id and q.generation=v_generation;
  select ceil(count(*)::numeric/2)::int into v_base from public.players p where p.game_id=p_game_id and not p.is_admin_owner;
  return jsonb_build_object('counts',v_counts,'my_reaction',v_my_reaction,'my_rating',v_my_rating,
    'ratings',v_ratings,'rating_average',v_avg,'rating_count',coalesce(v_rating_count,0),
    'love_used',coalesce(v_love_used,0),'hate_used',coalesce(v_hate_used,0),
    'love_remaining',greatest(0,coalesce(v_base,0)+coalesce(v_love_extra,0)-coalesce(v_love_used,0)),
    'hate_remaining',greatest(0,coalesce(v_base,0)+coalesce(v_hate_extra,0)-coalesce(v_hate_used,0)),
    'open',v_status='voting' and v_end>now());
end;
$function$;
revoke all on function public.get_round_reactions(uuid,uuid,uuid,text) from public, authenticated;
grant execute on function public.get_round_reactions(uuid,uuid,uuid,text) to anon;

create or replace function public.get_public_round_reaction_summary(p_game_id uuid,p_round_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public','extensions','pg_temp'
as $function$
declare v_title text; v_status text; v_counts jsonb; v_ratings jsonb; v_avg numeric; v_rating_count integer;
begin
  select r.revealed_title,r.status into v_title,v_status from public.rounds r join public.games g on g.id=r.game_id and g.current_round_id=r.id
   where r.id=p_round_id and r.game_id=p_game_id;
  if v_title is null or v_status not in ('voting','reveal','done') then return jsonb_build_object('visible',false); end if;
  select coalesce(jsonb_object_agg(x.reaction,x.amount),'{}'::jsonb) into v_counts from (
    select sr.reaction,count(*)::int amount from public.song_reactions sr where sr.round_id=p_round_id and sr.reaction in ('love','hate') group by sr.reaction
  ) x;
  select coalesce(jsonb_object_agg(x.rating::text,x.amount),'{}'::jsonb) into v_ratings from (
    select rt.rating,count(*)::int amount from public.song_ratings rt where rt.round_id=p_round_id group by rt.rating
  ) x;
  select round(avg(rt.rating),2),count(*)::int into v_avg,v_rating_count from public.song_ratings rt where rt.round_id=p_round_id;
  return jsonb_build_object('visible',true,'counts',v_counts,'ratings',v_ratings,'rating_average',v_avg,'rating_count',coalesce(v_rating_count,0));
end;
$function$;
revoke all on function public.get_public_round_reaction_summary(uuid,uuid) from public, authenticated;
grant execute on function public.get_public_round_reaction_summary(uuid,uuid) to anon;

drop function if exists public.admin_get_song_reaction_rankings(uuid,text);
drop function if exists public.get_song_reaction_rankings(uuid);
create function public.get_song_reaction_rankings(p_game_id uuid)
returns table(reaction text,ranking_position integer,song_id uuid,title text,artist text,album_art_url text,spotify_url text,owner_player_names text,reaction_count bigint,average_rating numeric)
language plpgsql security definer set search_path to 'public','extensions','pg_temp'
as $function$
begin
  if not exists(select 1 from public.games g where g.id=p_game_id and g.song_rankings_revealed) then raise exception 'Os rankings das músicas ainda não foram revelados'; end if;
  return query
  with owner_names as (
    select so.song_id,string_agg(distinct p.name,', ' order by p.name) owners
      from public.song_owners so join public.players p on p.id=so.player_id and p.game_id=p_game_id group by so.song_id
  ), rating_stats as (
    select r.song_id,avg(rt.rating)::numeric(3,2) avg_rating,count(*)::bigint rating_count
      from public.rounds r join public.song_ratings rt on rt.round_id=r.id
      where r.game_id=p_game_id group by r.song_id
  ), reaction_stats as (
    select r.song_id,count(*) filter(where sr.reaction='love')::bigint love_count,
      count(*) filter(where sr.reaction='hate')::bigint hate_count
      from public.rounds r join public.song_reactions sr on sr.round_id=r.id and sr.reaction in ('love','hate')
      where r.game_id=p_game_id group by r.song_id
  ), stats as (
    select s.id song_id,rs.avg_rating,coalesce(rs.rating_count,0)::bigint rating_count,
      coalesce(es.love_count,0)::bigint love_count,coalesce(es.hate_count,0)::bigint hate_count
      from public.songs s left join rating_stats rs on rs.song_id=s.id left join reaction_stats es on es.song_id=s.id
      where s.game_id=p_game_id
  ), cats as (
    select 'rating_best'::text cat,s.song_id,s.avg_rating value,s.rating_count amount from stats s where s.rating_count>0
    union all select 'rating_worst',s.song_id,s.avg_rating,s.rating_count from stats s where s.rating_count>0
    union all select 'love',s.song_id,s.love_count::numeric,s.love_count from stats s where s.love_count>0
    union all select 'hate',s.song_id,s.hate_count::numeric,s.hate_count from stats s where s.hate_count>0
  ), ranked as (
    select c.*,row_number() over(partition by c.cat order by
      case when c.cat in ('rating_best','love','hate') then -c.value else c.value end,
      c.amount desc,c.song_id)::int pos
    from cats c
  )
  select ranked.cat,ranked.pos,s.id,s.title,s.artist,s.album_art_url,s.spotify_url,coalesce(onm.owners,'Dono não identificado'),ranked.amount,ranked.value
    from ranked join public.songs s on s.id=ranked.song_id and s.game_id=p_game_id left join owner_names onm on onm.song_id=s.id
   where ranked.pos<=5 order by case ranked.cat when 'rating_best' then 1 when 'rating_worst' then 2 when 'love' then 3 else 4 end,ranked.pos,s.title;
end;
$function$;
revoke all on function public.get_song_reaction_rankings(uuid) from public, authenticated;
grant execute on function public.get_song_reaction_rankings(uuid) to anon;

drop function if exists public.admin_get_song_reaction_rankings(uuid,text);
create function public.admin_get_song_reaction_rankings(p_game_id uuid,p_password text)
returns table(reaction text,ranking_position integer,song_id uuid,title text,artist text,album_art_url text,spotify_url text,owner_player_names text,reaction_count bigint,average_rating numeric)
language plpgsql security definer set search_path to 'public','extensions','pg_temp'
as $function$
begin
  if not public.verify_admin(p_game_id,p_password) then raise exception 'Senha administrativa inválida'; end if;
  return query select * from public.get_song_reaction_rankings(p_game_id);
end;
$function$;
revoke all on function public.admin_get_song_reaction_rankings(uuid,text) from public, authenticated;
grant execute on function public.admin_get_song_reaction_rankings(uuid,text) to anon;

create or replace function public.get_game_extra_rankings(p_game_id uuid)
returns jsonb
language plpgsql security definer set search_path to 'public','extensions','pg_temp'
as $function$
declare v_result jsonb;
begin
  if not exists(select 1 from public.games g where g.id=p_game_id and g.song_rankings_revealed) then raise exception 'Os rankings ainda não foram revelados'; end if;
  with artists as (
    select min(trim(s.artist)) artist,count(*)::int song_count
      from public.songs s where s.game_id=p_game_id and nullif(trim(s.artist),'') is not null
      group by lower(trim(s.artist))
  ), ranked_artists as (
    select artist,song_count,row_number() over(order by song_count desc,artist)::int rank from artists
  ), reactors as (
    select p.id player_id,p.name,p.avatar_emoji,count(sr.id)::int reaction_count
      from public.players p join public.song_reactions sr on sr.player_id=p.id and sr.game_id=p_game_id and sr.reaction in ('love','hate')
      where p.game_id=p_game_id and not p.is_admin_owner group by p.id,p.name,p.avatar_emoji
  ), ranked_reactors as (
    select *,row_number() over(order by reaction_count desc,name)::int rank from reactors
  )
  select jsonb_build_object(
    'artists',coalesce((select jsonb_agg(jsonb_build_object('artist',artist,'song_count',song_count,'rank',rank) order by rank,artist) from ranked_artists where rank<=5),'[]'::jsonb),
    'reactors',coalesce((select jsonb_agg(jsonb_build_object('player_id',player_id,'name',name,'avatar_emoji',avatar_emoji,'reaction_count',reaction_count,'rank',rank) order by rank,name) from ranked_reactors where rank<=5),'[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$function$;
revoke all on function public.get_game_extra_rankings(uuid) from public, authenticated;
grant execute on function public.get_game_extra_rankings(uuid) to anon;

