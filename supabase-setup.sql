-- Checkout of the Day: leaderboards
-- Run once in Supabase SQL editor.

create extension if not exists pgcrypto with schema extensions;

-- ---------- reference data ----------
create table if not exists checkout (
  score int primary key,
  min_darts int not null,           -- 0 = bogey
  pro text[] not null               -- accepted pro routes, e.g. 'T20 T20 Bull'
);
create table if not exists puzzle (
  day int primary key,              -- puzzle #1 = 2026-12-11
  targets int[] not null
);
create table if not exists ally_day (
  day date primary key,
  score int not null,
  who text not null,
  match text not null,              -- e.g. 'against Gian van Veen'
  route text not null               -- the route the player hit, e.g. 'T20 T18 Bull'
);

-- ---------- players and scores ----------
create table if not exists player (
  id uuid primary key default gen_random_uuid(),
  token_hash text not null,
  nick text not null,
  created_at timestamptz not null default now()
);
create unique index if not exists player_nick_ci on player (lower(nick));

create table if not exists daily_score (
  player_id uuid not null references player(id) on delete cascade,
  day int not null references puzzle(day),
  points int not null check (points between 0 and 100),
  ms int not null check (ms >= 0),
  rounds jsonb not null,
  created_at timestamptz not null default now(),
  primary key (player_id, day)
);
create table if not exists ally_score (
  player_id uuid not null references player(id) on delete cascade,
  day date not null references ally_day(day),
  points int not null check (points between 0 and 30),
  ms int not null check (ms >= 0),
  darts text[] not null,
  created_at timestamptz not null default now(),
  primary key (player_id, day)
);

-- Nobody reads or writes tables directly; everything goes through the functions below.
alter table checkout enable row level security;
alter table puzzle enable row level security;
alter table ally_day enable row level security;
alter table player enable row level security;
alter table daily_score enable row level security;
alter table ally_score enable row level security;
revoke all on checkout, puzzle, ally_day, player, daily_score, ally_score from anon, authenticated;

-- ---------- helpers ----------
create or replace function dart_val(d text) returns int language sql immutable as $$
  select case
    when d = 'Bull' then 50
    when d = '25' then 25
    when d ~ '^[SDT]([1-9]|1[0-9]|20)$' then (position(left(d,1) in 'SDT')) * substr(d,2)::int
    else null end
$$;
create or replace function dart_dbl(d text) returns boolean language sql immutable as $$
  select d = 'Bull' or d ~ '^D([1-9]|1[0-9]|20)$'
$$;
-- route key: setup darts sorted (order-free) + last dart
create or replace function route_key(r text[]) returns text language sql immutable as $$
  select coalesce((select string_agg(x, ',' order by x) from unnest(r[1:array_length(r,1)-1]) x), '') || '|' || r[array_length(r,1)]
$$;

create or replace function auth_player(p_id uuid, p_token text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists(select 1 from player where id = p_id and token_hash = encode(digest(p_token, 'sha256'), 'hex'))
$$;

-- ---------- public functions ----------
create or replace function register(p_nick text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare v_nick text := btrim(p_nick); v_token text := encode(gen_random_bytes(24), 'hex'); v_id uuid;
begin
  if v_nick !~ '^[A-Za-z0-9ÆØÅæøåÄÖÜäöüé _.\-]{3,16}$' then
    return json_build_object('error', 'Nickname must be 3–16 letters, numbers, spaces or _ . -');
  end if;
  if exists(select 1 from player where lower(nick) = lower(v_nick)) then
    return json_build_object('error', 'That nickname is taken');
  end if;
  insert into player(nick, token_hash) values (v_nick, encode(digest(v_token, 'sha256'), 'hex')) returning id into v_id;
  return json_build_object('id', v_id, 'token', v_token, 'nick', v_nick);
end $$;

create or replace function board_day(p_day int, p_id uuid default null) returns json
language sql stable security definer set search_path = public as $$
  with r as (
    select s.player_id, p.nick, s.points, s.ms,
           rank() over (order by s.points desc, s.ms asc) as rk,
           count(*) over () as n
    from daily_score s join player p on p.id = s.player_id where s.day = p_day
  ), me as (select * from r where player_id = p_id)
  select json_build_object(
    'total', coalesce((select max(n) from r), 0),
    'top', coalesce((select json_agg(json_build_object('rank', rk, 'nick', nick, 'points', points, 'ms', ms, 'me', player_id = p_id) order by rk, nick) from (select * from r order by rk, nick limit 10) t), '[]'::json),
    'me', (select json_build_object('rank', rk, 'points', points, 'ms', ms,
            'beat', case when n > 1 then round(100.0 * (select count(*) from r r2 where (r2.points, -r2.ms) < (me.points, -me.ms)) / (n - 1)) else 100 end) from me)
  )
$$;

create or replace function board_week(p_day int, p_id uuid default null) returns json
language sql stable security definer set search_path = public as $$
  with wk as (
    -- puzzle day -> date; ISO week Monday..Sunday
    select date_trunc('week', date '2026-12-10' + p_day)::date as mon
  ), days as (
    select d.day from puzzle d, wk where date '2026-12-10' + d.day between wk.mon and wk.mon + 6
  ), agg as (
    select s.player_id, p.nick, sum(s.points)::int as points, sum(s.ms)::bigint as ms, count(*) as played
    from daily_score s join player p on p.id = s.player_id where s.day in (select day from days)
    group by s.player_id, p.nick
  ), r as (select *, rank() over (order by points desc, ms asc) as rk, count(*) over () as n from agg)
  select json_build_object(
    'total', coalesce((select max(n) from r), 0),
    'top', coalesce((select json_agg(json_build_object('rank', rk, 'nick', nick, 'points', points, 'played', played, 'me', player_id = p_id) order by rk, nick) from (select * from r order by rk, nick limit 10) t), '[]'::json),
    'me', (select json_build_object('rank', rk, 'points', points, 'played', played) from r where player_id = p_id)
  )
$$;

create or replace function board_vm(p_id uuid default null) returns json
language sql stable security definer set search_path = public as $$
  with agg as (
    select s.player_id, p.nick, sum(s.points)::int as points, count(*) as played, sum(s.ms)::bigint as ms
    from ally_score s join player p on p.id = s.player_id group by s.player_id, p.nick
  ), r as (select *, rank() over (order by points desc, ms asc) as rk, count(*) over () as n from agg)
  select json_build_object(
    'total', coalesce((select max(n) from r), 0),
    'top', coalesce((select json_agg(json_build_object('rank', rk, 'nick', nick, 'points', points, 'played', played, 'me', player_id = p_id) order by rk, nick) from (select * from r order by rk, nick limit 10) t), '[]'::json),
    'me', (select json_build_object('rank', rk, 'points', points, 'played', played) from r where player_id = p_id)
  )
$$;

-- Daily five. p_rounds: [{"darts":["T20","T20","Bull"],"tries":0,"res":"p"}, ...] (5 items)
create or replace function submit_daily(p_id uuid, p_token text, p_day int, p_rounds jsonb, p_ms int) returns json
language plpgsql security definer set search_path = public as $$
declare v_targets int[]; v_total int := 0; i int; r jsonb; v_t int; v_min int; v_pro text[];
        v_darts text[]; v_tries int; v_res text; v_pts int; v_sum int; v_pro_hit boolean;
begin
  if not auth_player(p_id, p_token) then return json_build_object('error', 'unknown player'); end if;
  select targets into v_targets from puzzle where day = p_day;
  if v_targets is null then return json_build_object('error', 'no puzzle'); end if;
  if p_day > (current_date - date '2026-12-10') + 1 then return json_build_object('error', 'future puzzle'); end if;
  if jsonb_typeof(p_rounds) <> 'array' or jsonb_array_length(p_rounds) <> 5 then return json_build_object('error', 'bad rounds'); end if;
  if p_ms < 2500 then return json_build_object('error', 'too fast'); end if;
  for i in 1..5 loop
    r := p_rounds -> (i - 1);
    v_t := v_targets[i];
    select min_darts, pro into v_min, v_pro from checkout where score = v_t;
    v_darts := coalesce(array(select jsonb_array_elements_text(r -> 'darts')), array[]::text[]);
    v_tries := greatest(0, least(20, coalesce((r ->> 'tries')::int, 0)));
    v_res := coalesce(r ->> 'res', 'r');
    v_pts := 0;
    if v_res in ('r', 't') then
      v_pts := 0;
    elsif v_min = 0 then
      -- bogey: only scores when the player called "no checkout" (no darts)
      if coalesce(array_length(v_darts, 1), 0) = 0 then v_pts := greatest(0, 20 - 2 * v_tries); end if;
    else
      if array_length(v_darts, 1) between 1 and 3 then
        select sum(dart_val(d)) into v_sum from unnest(v_darts) d;
        if v_sum = v_t and dart_dbl(v_darts[array_length(v_darts, 1)]) and not exists(select 1 from unnest(v_darts) d where dart_val(d) is null) then
          v_pro_hit := exists(select 1 from unnest(v_pro) pr where route_key(string_to_array(pr, ' ')) = route_key(v_darts));
          v_pts := 10 + case when array_length(v_darts, 1) = v_min then 5 else 0 end + case when v_pro_hit then 5 else 0 end - 2 * v_tries;
          v_pts := greatest(0, v_pts);
        end if;
      end if;
    end if;
    v_total := v_total + v_pts;
  end loop;
  insert into daily_score(player_id, day, points, ms, rounds) values (p_id, p_day, v_total, p_ms, p_rounds)
  on conflict (player_id, day) do nothing;
  return json_build_object('points', (select points from daily_score where player_id = p_id and day = p_day), 'board', board_day(p_day, p_id));
end $$;

-- Today's Ally Pally bonus without the route (the route is revealed after submitting)
create or replace function get_ally(p_day date) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('day', day, 'score', score, 'who', who, 'match', match) from ally_day where day = p_day
$$;

create or replace function submit_ally(p_id uuid, p_token text, p_day date, p_darts text[], p_left int, p_ms int, p_res text) returns json
language plpgsql security definer set search_path = public as $$
declare a ally_day; v_route text[]; v_pts int := 0; v_kind text := 'none'; v_sum int;
begin
  if not auth_player(p_id, p_token) then return json_build_object('error', 'unknown player'); end if;
  select * into a from ally_day where day = p_day;
  if a is null then return json_build_object('error', 'no bonus'); end if;
  if p_day > current_date + 1 or p_day < current_date - 1 then return json_build_object('error', 'bonus only counts on the day'); end if;
  v_route := string_to_array(a.route, ' ');
  if p_res not in ('r', 't') and coalesce(array_length(p_darts, 1), 0) between 1 and 3 then
    select sum(dart_val(d)) into v_sum from unnest(p_darts) d;
    if v_sum = a.score and dart_dbl(p_darts[array_length(p_darts, 1)]) then
      if p_darts = v_route then v_kind := 'exact'; v_pts := 10 + greatest(0, least(20, p_left));
      elsif route_key(p_darts) = route_key(v_route) then v_kind := 'order'; v_pts := 5 + greatest(0, least(20, p_left));
      else v_kind := 'other';
      end if;
    end if;
  end if;
  insert into ally_score(player_id, day, points, ms, darts) values (p_id, p_day, v_pts, greatest(0, p_ms), coalesce(p_darts, array[]::text[]))
  on conflict (player_id, day) do nothing;
  return json_build_object('points', (select points from ally_score where player_id = p_id and day = p_day),
    'kind', v_kind, 'route', a.route, 'who', a.who, 'score', a.score, 'board', board_vm(p_id));
end $$;

-- Lock everything down, then open only the public functions to the website's anon key
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function register(text), board_day(int, uuid), board_week(int, uuid), board_vm(uuid),
  submit_daily(uuid, text, int, jsonb, int), get_ally(date), submit_ally(uuid, text, date, text[], int, int, text) to anon, authenticated;
insert into checkout(score,min_darts,pro) values
(2,1,array['D1']),
(3,2,array['S1 D1']),
(4,1,array['D2']),
(5,2,array['S1 D2']),
(6,1,array['D3']),
(7,2,array['S3 D2']),
(8,1,array['D4']),
(9,2,array['S1 D4']),
(10,1,array['D5']),
(11,2,array['S3 D4']),
(12,1,array['D6']),
(13,2,array['S5 D4']),
(14,1,array['D7']),
(15,2,array['S7 D4']),
(16,1,array['D8']),
(17,2,array['S1 D8','S9 D4']),
(18,1,array['D9']),
(19,2,array['S3 D8']),
(20,1,array['D10']),
(21,2,array['S5 D8']),
(22,1,array['D11']),
(23,2,array['S7 D8']),
(24,1,array['D12']),
(25,2,array['S9 D8','S17 D4']),
(26,1,array['D13']),
(27,2,array['S11 D8']),
(28,1,array['D14']),
(29,2,array['S13 D8']),
(30,1,array['D15']),
(31,2,array['S15 D8']),
(32,1,array['D16']),
(33,2,array['S1 D16']),
(34,1,array['D17']),
(35,2,array['S3 D16']),
(36,1,array['D18']),
(37,2,array['S5 D16']),
(38,1,array['D19']),
(39,2,array['S7 D16']),
(40,1,array['D20']),
(41,2,array['S9 D16','S1 D20']),
(42,2,array['S10 D16','S2 D20']),
(43,2,array['S3 D20','S11 D16']),
(44,2,array['S12 D16','S4 D20']),
(45,2,array['S13 D16','S5 D20']),
(46,2,array['S6 D20','S14 D16']),
(47,2,array['S15 D16','S7 D20']),
(48,2,array['S16 D16']),
(49,2,array['S17 D16','S9 D20']),
(50,1,array['Bull']),
(51,2,array['S19 D16','S11 D20']),
(52,2,array['S20 D16','S12 D20']),
(53,2,array['S13 D20']),
(54,2,array['S14 D20']),
(55,2,array['S15 D20']),
(56,2,array['S16 D20']),
(57,2,array['S17 D20']),
(58,2,array['S18 D20']),
(59,2,array['S19 D20']),
(60,2,array['S20 D20']),
(61,2,array['T15 D8','25 D18']),
(62,2,array['T10 D16']),
(63,2,array['T13 D12']),
(64,2,array['T16 D8']),
(65,2,array['25 D20','T19 D4']),
(66,2,array['T10 D18','T16 D9']),
(67,2,array['T17 D8']),
(68,2,array['T20 D4','T16 D10']),
(69,2,array['T19 D6','T15 D12']),
(70,2,array['T18 D8','T10 D20']),
(71,2,array['T13 D16']),
(72,2,array['T16 D12']),
(73,2,array['T19 D8']),
(74,2,array['T14 D16']),
(75,2,array['T17 D12','25 Bull']),
(76,2,array['T20 D8']),
(77,2,array['T19 D10','T15 D16']),
(78,2,array['T18 D12']),
(79,2,array['T19 D11','T13 D20']),
(80,2,array['T20 D10','T16 D16']),
(81,2,array['T19 D12','T15 D18']),
(82,2,array['Bull D16','T14 D20']),
(83,2,array['T17 D16']),
(84,2,array['T20 D12']),
(85,2,array['T15 D20']),
(86,2,array['T18 D16']),
(87,2,array['T17 D18']),
(88,2,array['T16 D20','T20 D14']),
(89,2,array['T19 D16']),
(90,2,array['T20 D15','T18 D18']),
(91,2,array['T17 D20']),
(92,2,array['T20 D16']),
(93,2,array['T19 D18']),
(94,2,array['T18 D20']),
(95,2,array['T19 D19','T15 Bull']),
(96,2,array['T20 D18']),
(97,2,array['T19 D20']),
(98,2,array['T20 D19']),
(99,3,array['T19 S10 D16']),
(100,2,array['T20 D20']),
(101,2,array['T17 Bull']),
(102,3,array['T20 S10 D16']),
(103,3,array['T20 S3 D20','T19 S6 D20']),
(104,2,array['T18 Bull']),
(105,3,array['T20 S5 D20']),
(106,3,array['T20 S6 D20']),
(107,2,array['T19 Bull']),
(108,3,array['T20 S16 D16']),
(109,3,array['T20 S9 D20']),
(110,2,array['T20 Bull']),
(111,3,array['T20 S11 D20']),
(112,3,array['T20 S12 D20']),
(113,3,array['T20 S13 D20']),
(114,3,array['T20 S14 D20']),
(115,3,array['T20 S15 D20']),
(116,3,array['T20 S16 D20']),
(117,3,array['T20 S17 D20']),
(118,3,array['T20 S18 D20']),
(119,3,array['T19 T12 D13','T20 S9 Bull']),
(120,3,array['T20 S20 D20']),
(121,3,array['T20 T11 D14','T17 T10 D20']),
(122,3,array['T18 T20 D4','T18 S18 Bull']),
(123,3,array['T19 T16 D9','T20 S13 Bull']),
(124,3,array['T20 T16 D8','T20 S14 Bull']),
(125,3,array['25 T20 D20','T20 T19 D4']),
(126,3,array['T19 T19 D6','T19 S19 Bull']),
(127,3,array['T20 T17 D8']),
(128,3,array['T18 T14 D16','T20 T20 D4']),
(129,3,array['T19 T16 D12','T20 T19 D6']),
(130,3,array['T20 T20 D5','T20 S20 Bull']),
(131,3,array['T20 T13 D16']),
(132,3,array['T20 T16 D12','Bull Bull D16']),
(133,3,array['T20 T19 D8']),
(134,3,array['T20 T14 D16']),
(135,3,array['T20 T17 D12','25 T20 Bull']),
(136,3,array['T20 T20 D8']),
(137,3,array['T20 T19 D10','T17 T18 D16']),
(138,3,array['T20 T18 D12']),
(139,3,array['T20 T13 D20','T19 T14 D20']),
(140,3,array['T20 T20 D10']),
(141,3,array['T20 T19 D12']),
(142,3,array['T20 T14 D20']),
(143,3,array['T20 T17 D16']),
(144,3,array['T20 T20 D12']),
(145,3,array['T20 T15 D20']),
(146,3,array['T20 T18 D16']),
(147,3,array['T20 T17 D18']),
(148,3,array['T20 T20 D14']),
(149,3,array['T20 T19 D16']),
(150,3,array['T20 T18 D18','T20 T20 D15']),
(151,3,array['T20 T17 D20']),
(152,3,array['T20 T20 D16']),
(153,3,array['T20 T19 D18']),
(154,3,array['T20 T18 D20']),
(155,3,array['T20 T19 D19']),
(156,3,array['T20 T20 D18']),
(157,3,array['T20 T19 D20']),
(158,3,array['T20 T20 D19']),
(159,0,array[]::text[]),
(160,3,array['T20 T20 D20']),
(161,3,array['T20 T17 Bull']),
(162,0,array[]::text[]),
(163,0,array[]::text[]),
(164,3,array['T20 T18 Bull']),
(165,0,array[]::text[]),
(166,0,array[]::text[]),
(167,3,array['T20 T19 Bull']),
(168,0,array[]::text[]),
(169,0,array[]::text[]),
(170,3,array['T20 T20 Bull']);
insert into puzzle(day,targets) values
(-30,array[10,66,128,158,145]),
(-29,array[13,92,117,132,142]),
(-28,array[17,78,106,133,139]),
(-27,array[21,64,125,135,136]),
(-26,array[24,90,114,136,133]),
(-25,array[28,76,104,137,130]),
(-24,array[32,62,123,139,127]),
(-23,array[35,88,112,140,123]),
(-22,array[39,74,101,142,170]),
(-21,array[43,100,120,143,167]),
(-20,array[46,85,109,144,164]),
(-19,array[50,71,129,146,161]),
(-18,array[54,97,118,147,158]),
(-17,array[57,83,107,149,155]),
(-16,array[2,69,126,150,152]),
(-15,array[6,95,115,151,149]),
(-14,array[9,81,104,153,145]),
(-13,array[13,67,123,154,142]),
(-12,array[17,93,113,156,139]),
(-11,array[20,79,102,157,136]),
(-10,array[24,65,121,158,133]),
(-9,array[28,90,110,132,130]),
(-8,array[31,76,129,133,127]),
(-7,array[35,62,118,135,124]),
(-6,array[39,88,108,136,121]),
(-5,array[42,74,127,138,167]),
(-4,array[46,100,116,139,164]),
(-3,array[50,86,105,140,161]),
(-2,array[53,72,124,142,158]),
(-1,array[57,98,113,143,155]),
(0,array[2,89,125,157,151]),
(1,array[5,75,114,131,160]),
(2,array[9,61,103,132,157]),
(3,array[12,87,123,134,153]),
(4,array[16,73,112,135,150]),
(5,array[20,98,101,137,147]),
(6,array[23,84,120,138,144]),
(7,array[27,70,109,139,141]),
(8,array[31,96,128,141,138]),
(9,array[34,82,118,142,135]),
(10,array[38,68,107,144,132]),
(11,array[42,94,126,145,129]),
(12,array[45,80,115,146,126]),
(13,array[49,66,104,148,122]),
(14,array[53,92,123,149,134]),
(15,array[56,78,113,151,161]),
(16,array[60,63,102,152,138]),
(17,array[5,89,121,153,160]),
(18,array[8,75,110,155,157]),
(19,array[12,61,129,156,154]),
(20,array[16,87,118,158,151]),
(21,array[19,73,107,131,148]),
(22,array[23,99,127,132,144]),
(23,array[27,85,116,134,141]),
(24,array[30,71,105,135,138]),
(25,array[34,97,124,137,135]),
(26,array[38,83,113,138,132]),
(27,array[41,68,102,140,129]),
(28,array[45,94,122,141,126]),
(29,array[49,80,111,142,123]),
(30,array[52,66,130,144,170]),
(31,array[56,92,119,145,148]),
(32,array[60,78,108,147,125]),
(33,array[4,64,127,148,160]),
(34,array[8,90,117,149,157]),
(35,array[11,76,106,151,154]),
(36,array[15,62,125,152,166]),
(37,array[19,88,114,154,165]),
(38,array[22,73,103,155,165]),
(39,array[26,99,122,156,163]),
(40,array[30,85,111,158,163]),
(41,array[33,71,101,131,163]),
(42,array[37,97,120,133,162]),
(43,array[41,83,109,134,162]),
(44,array[44,69,128,136,159]),
(45,array[48,95,117,137,159]),
(46,array[52,81,106,138,169]),
(47,array[55,67,126,140,169]),
(48,array[59,93,115,141,169]),
(49,array[4,78,104,143,168]),
(50,array[7,64,123,144,168]),
(51,array[11,90,112,145,166]),
(52,array[15,76,101,147,166]),
(53,array[18,62,120,148,165]),
(54,array[22,88,110,150,165]),
(55,array[26,74,129,151,163]),
(56,array[29,100,118,152,163]),
(57,array[33,86,107,154,136]),
(58,array[37,72,126,155,132]),
(59,array[40,98,115,157,129]),
(60,array[44,83,105,158,126]),
(61,array[48,69,124,132,123]),
(62,array[51,95,113,133,170]),
(63,array[55,81,102,134,167]),
(64,array[59,67,121,136,164]),
(65,array[3,93,110,137,161]),
(66,array[7,79,130,139,158]),
(67,array[11,65,119,140,154]),
(68,array[14,91,108,141,151]),
(69,array[18,77,127,143,148]),
(70,array[21,63,116,144,145]),
(71,array[25,88,105,146,142]),
(72,array[29,74,124,147,139]),
(73,array[32,100,114,148,136]),
(74,array[36,86,103,150,133]),
(75,array[40,72,122,151,130]),
(76,array[43,98,111,153,126]),
(77,array[47,84,130,154,123]),
(78,array[51,70,119,156,170]),
(79,array[54,96,109,157,167]),
(80,array[58,82,128,158,164]),
(81,array[3,68,117,132,161]),
(82,array[6,94,106,133,158]),
(83,array[10,79,125,135,155]),
(84,array[14,65,114,136,152]),
(85,array[17,91,103,137,148]),
(86,array[21,77,123,139,145]),
(87,array[25,63,112,140,142]),
(88,array[28,89,101,142,139]),
(89,array[32,75,120,143,136]),
(90,array[36,61,109,144,133]),
(91,array[39,87,128,146,130]),
(92,array[43,73,118,147,127]),
(93,array[47,99,107,149,124]),
(94,array[50,84,126,150,170]),
(95,array[54,70,115,151,167]),
(96,array[58,96,104,153,164]),
(97,array[2,82,123,154,161]),
(98,array[6,68,113,156,168]),
(99,array[10,94,102,157,166]),
(100,array[13,80,121,131,166]),
(101,array[17,66,110,132,165]),
(102,array[20,92,129,133,165]),
(103,array[24,78,118,135,165]),
(104,array[28,64,107,136,163]),
(105,array[31,89,127,138,163]),
(106,array[35,75,116,139,162]),
(107,array[39,61,105,140,162]),
(108,array[42,87,124,142,159]),
(109,array[46,73,113,143,159]),
(110,array[50,99,102,145,159]),
(111,array[53,85,122,146,169]),
(112,array[57,71,111,147,169]),
(113,array[2,97,130,149,168]),
(114,array[5,83,119,150,168]),
(115,array[9,69,108,152,166]),
(116,array[13,94,127,153,166]),
(117,array[16,80,116,155,165]),
(118,array[20,66,106,156,165]),
(119,array[24,92,125,157,143]),
(120,array[27,78,114,131,140]),
(121,array[31,64,103,132,136]),
(122,array[35,90,122,134,133]),
(123,array[38,76,111,135,130]),
(124,array[42,62,101,136,127]),
(125,array[46,88,120,138,124]),
(126,array[49,74,109,139,121]),
(127,array[53,99,128,141,170]),
(128,array[57,85,117,142,148]),
(129,array[60,71,106,143,125]),
(130,array[5,97,126,145,152]),
(131,array[9,83,115,146,155]),
(132,array[12,69,104,148,152]),
(133,array[16,95,123,149,134]),
(134,array[19,81,112,151,146]),
(135,array[23,67,101,152,143]),
(136,array[27,93,120,153,140]),
(137,array[30,79,110,155,137]),
(138,array[34,64,129,156,134]),
(139,array[38,90,118,158,131]),
(140,array[41,76,107,131,127]),
(141,array[45,62,126,132,124]),
(142,array[49,88,115,134,121]),
(143,array[52,74,105,135,157]),
(144,array[56,100,124,137,135]),
(145,array[60,86,113,138,152]),
(146,array[4,72,102,139,149]),
(147,array[8,98,121,141,156]),
(148,array[12,84,110,142,153]),
(149,array[15,69,129,144,149]),
(150,array[19,95,119,145,146]),
(151,array[23,81,108,147,143]),
(152,array[26,67,127,148,140]),
(153,array[30,93,116,149,137]),
(154,array[34,79,105,151,134]),
(155,array[37,65,124,152,131]),
(156,array[41,91,114,154,128]),
(157,array[45,77,103,155,125]),
(158,array[48,63,122,156,121]),
(159,array[52,89,111,158,169]),
(160,array[56,74,130,131,169]),
(161,array[59,100,119,133,168]),
(162,array[4,86,109,134,168]),
(163,array[8,72,128,135,166]),
(164,array[11,98,117,137,166]),
(165,array[15,84,106,138,166]),
(166,array[19,70,125,140,165]),
(167,array[22,96,114,141,165]),
(168,array[26,82,103,143,163]),
(169,array[29,68,123,144,163]),
(170,array[33,94,112,145,162]),
(171,array[37,79,101,147,162]),
(172,array[40,65,120,148,162]),
(173,array[44,91,109,150,159]),
(174,array[48,77,128,151,159]),
(175,array[51,63,118,152,169]),
(176,array[55,89,107,154,169]),
(177,array[59,75,126,155,168]),
(178,array[3,61,115,157,168]),
(179,array[7,87,104,158,166]),
(180,array[11,73,123,131,166]),
(181,array[14,99,112,133,150]),
(182,array[18,84,102,134,147]),
(183,array[22,70,121,136,144]),
(184,array[25,96,110,137,141]),
(185,array[29,82,129,138,137]),
(186,array[33,68,118,140,134]),
(187,array[36,94,107,141,131]),
(188,array[40,80,127,143,128]),
(189,array[44,66,116,144,125]),
(190,array[47,92,105,146,122]),
(191,array[51,78,124,147,140]),
(192,array[55,64,113,148,146]),
(193,array[58,89,102,150,123]),
(194,array[3,75,122,151,150]),
(195,array[7,61,111,153,156]),
(196,array[10,87,130,154,153]),
(197,array[14,73,119,155,150]),
(198,array[18,99,108,157,147]),
(199,array[21,85,127,158,144]),
(200,array[25,71,116,132,141]),
(201,array[28,97,106,133,138]),
(202,array[32,83,125,134,135]),
(203,array[36,69,114,136,131]),
(204,array[39,94,103,137,128]),
(205,array[43,80,122,139,125]),
(206,array[47,66,111,140,122]),
(207,array[50,92,101,142,155]),
(208,array[54,78,120,143,133]),
(209,array[58,64,109,144,160]),
(210,array[2,90,128,146,160]),
(211,array[6,76,117,147,157]),
(212,array[10,62,106,149,153]),
(213,array[13,88,125,150,121]),
(214,array[17,74,115,151,147]),
(215,array[21,100,104,153,144]),
(216,array[24,85,123,154,141]),
(217,array[28,71,112,156,138]),
(218,array[32,97,101,157,135]),
(219,array[35,83,120,158,132]),
(220,array[39,69,110,132,129]),
(221,array[43,95,129,133,159]),
(222,array[46,81,118,135,159]),
(223,array[50,67,107,136,169]),
(224,array[54,93,126,138,169]),
(225,array[57,79,115,139,168]),
(226,array[2,65,105,140,168]),
(227,array[6,90,124,142,168]),
(228,array[9,76,113,143,166]),
(229,array[13,62,102,145,166]),
(230,array[17,88,121,146,165]),
(231,array[20,74,110,147,165]),
(232,array[24,100,129,149,163]),
(233,array[28,86,119,150,163]),
(234,array[31,72,108,152,163]),
(235,array[35,98,127,153,162]),
(236,array[38,84,116,154,162]),
(237,array[42,70,105,156,159]),
(238,array[46,95,124,157,159]),
(239,array[49,81,114,131,169]),
(240,array[53,67,103,132,169]),
(241,array[57,93,122,134,168]),
(242,array[60,79,111,135,160]),
(243,array[5,65,130,136,157]),
(244,array[9,91,119,138,154]),
(245,array[12,77,109,139,151]),
(246,array[16,63,128,141,148]),
(247,array[20,89,117,142,145]),
(248,array[23,75,106,143,142]),
(249,array[27,100,125,145,138]),
(250,array[31,86,114,146,135]),
(251,array[34,72,103,148,132]),
(252,array[38,98,123,149,129]),
(253,array[42,84,112,150,126]),
(254,array[45,70,101,152,123]),
(255,array[49,96,120,153,170]),
(256,array[53,82,109,155,167]),
(257,array[56,68,128,156,164]),
(258,array[60,94,118,157,160]),
(259,array[5,80,107,131,157]),
(260,array[8,65,126,132,154]),
(261,array[12,91,115,134,151]),
(262,array[16,77,104,135,148]),
(263,array[19,63,123,137,145]),
(264,array[23,89,112,138,142]),
(265,array[27,75,102,139,140]),
(266,array[30,61,121,141,136]),
(267,array[34,87,110,142,132]),
(268,array[37,73,129,144,122]),
(269,array[41,99,118,145,126]),
(270,array[45,85,107,146,123]),
(271,array[48,70,127,148,170]),
(272,array[52,96,116,149,167]),
(273,array[56,82,105,151,164]),
(274,array[59,68,124,152,161]),
(275,array[4,94,113,153,158]),
(276,array[8,80,102,155,154]),
(277,array[11,66,122,156,151]),
(278,array[15,92,111,158,148]),
(279,array[19,78,130,131,145]),
(280,array[22,64,119,133,142]),
(281,array[26,90,108,134,139]),
(282,array[30,75,127,135,163]),
(283,array[33,61,116,137,162]),
(284,array[37,87,106,138,162]),
(285,array[41,73,125,140,159]),
(286,array[44,99,114,141,159]),
(287,array[48,85,103,142,169]),
(288,array[52,71,122,144,169]),
(289,array[55,97,111,145,169]),
(290,array[59,83,101,147,168]),
(291,array[4,69,120,148,168]),
(292,array[7,95,109,149,166]),
(293,array[11,80,128,151,166]),
(294,array[15,66,117,152,165]),
(295,array[18,92,106,154,165]),
(296,array[22,78,125,155,165]),
(297,array[26,64,115,157,163]),
(298,array[29,90,104,158,163]),
(299,array[33,76,123,131,162]),
(300,array[36,62,112,133,162]),
(301,array[40,88,101,134,159]),
(302,array[44,74,120,136,159]),
(303,array[47,100,110,137,169]),
(304,array[51,85,129,138,167]),
(305,array[55,71,118,140,164]),
(306,array[58,97,107,141,161]),
(307,array[3,83,126,143,158]),
(308,array[7,69,115,144,155]),
(309,array[10,95,105,145,152]),
(310,array[14,81,124,147,149]),
(311,array[18,67,113,148,146]),
(312,array[21,93,102,150,142]),
(313,array[25,79,121,151,139]),
(314,array[29,65,110,153,136]),
(315,array[32,90,129,154,133]),
(316,array[36,76,119,155,130]),
(317,array[40,62,108,157,127]),
(318,array[43,88,127,158,124]),
(319,array[47,74,116,132,121]),
(320,array[51,100,105,133,142]),
(321,array[54,86,124,134,164]),
(322,array[58,72,114,136,161]),
(323,array[3,98,103,137,158]),
(324,array[6,84,122,139,155]),
(325,array[10,70,111,140,152]),
(326,array[14,95,130,141,149]),
(327,array[17,81,119,143,146]),
(328,array[21,67,108,144,143]),
(329,array[25,93,128,146,140]),
(330,array[28,79,117,147,136]),
(331,array[32,65,106,149,133]),
(332,array[36,91,125,150,130]),
(333,array[39,77,114,151,127]),
(334,array[43,63,103,153,124]),
(335,array[46,89,123,154,121]),
(336,array[50,75,112,156,129]),
(337,array[54,100,101,157,127]),
(338,array[57,86,120,158,134]),
(339,array[2,72,109,132,158]),
(340,array[6,98,128,133,155]),
(341,array[9,84,118,135,152]),
(342,array[13,70,107,136,149]),
(343,array[17,96,126,137,146]),
(344,array[20,82,115,139,165]),
(345,array[24,68,104,140,163]),
(346,array[28,94,123,142,163]),
(347,array[31,80,112,143,162]),
(348,array[35,66,102,144,162]),
(349,array[39,91,121,146,159]),
(350,array[42,77,110,147,159]),
(351,array[46,63,129,149,159]),
(352,array[50,89,118,150,169]),
(353,array[53,75,107,152,169]),
(354,array[57,61,127,153,168]),
(355,array[2,87,116,154,168]),
(356,array[5,73,105,156,166]),
(357,array[9,99,124,157,166]),
(358,array[13,85,113,131,166]),
(359,array[16,71,102,132,165]),
(360,array[20,96,121,133,165]),
(361,array[24,82,111,135,163]),
(362,array[27,68,130,136,163]),
(363,array[31,94,119,138,162]),
(364,array[35,80,108,139,162]),
(365,array[38,66,127,140,128]),
(366,array[42,92,116,142,125]),
(367,array[45,78,106,143,121]),
(368,array[49,64,125,145,153]),
(369,array[53,90,114,146,131]),
(370,array[56,76,103,148,158]),
(371,array[60,61,122,149,135]),
(372,array[5,87,111,150,156]),
(373,array[8,73,101,152,153]),
(374,array[12,99,120,153,150]),
(375,array[16,85,109,155,147]),
(376,array[19,71,128,156,143]),
(377,array[23,97,117,157,140]),
(378,array[27,83,106,131,137]),
(379,array[30,69,125,132,134]),
(380,array[34,95,115,134,131]),
(381,array[38,81,104,135,128]),
(382,array[41,66,123,136,125]),
(383,array[45,92,112,138,122]),
(384,array[49,78,101,139,140]),
(385,array[52,64,120,141,158]),
(386,array[56,90,110,142,145]),
(387,array[60,76,129,144,122]),
(388,array[4,62,118,145,156]),
(389,array[8,88,107,146,153]),
(390,array[12,74,126,148,150]),
(391,array[15,100,115,149,147]),
(392,array[19,86,104,151,144]),
(393,array[23,71,124,152,141]),
(394,array[26,97,113,153,137]),
(395,array[30,83,102,155,134]),
(396,array[34,69,121,156,131]),
(397,array[37,95,110,158,128]),
(398,array[41,81,129,131,125]),
(399,array[45,67,119,132,122]),
(400,array[48,93,108,134,127]);
