-- Move-to-another-device codes. Safe to run once on top of supabase-setup.sql.
create table if not exists player_token (
  token_hash text primary key,
  player_id uuid not null references player(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table player_token enable row level security;
revoke all on player_token from anon, authenticated;
insert into player_token(token_hash, player_id) select token_hash, id from player on conflict do nothing;
alter table player add column if not exists code text unique;

create or replace function auth_player(p_id uuid, p_token text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists(select 1 from player_token where player_id = p_id and token_hash = encode(digest(p_token, 'sha256'), 'hex'))
$$;

create or replace function new_code() returns text
language plpgsql volatile set search_path = public, extensions as $$
declare a text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; b bytea; c text; i int;
begin
  loop
    b := gen_random_bytes(8); c := '';
    for i in 0..7 loop c := c || substr(a, (get_byte(b, i) % 32) + 1, 1); end loop;
    exit when not exists(select 1 from player where code = c);
  end loop;
  return c;
end $$;

create or replace function register(p_nick text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare v_nick text := btrim(p_nick); v_token text := encode(gen_random_bytes(24), 'hex'); v_id uuid; v_hash text;
begin
  if v_nick !~ '^[A-Za-z0-9ÆØÅæøåÄÖÜäöüé _.\-]{3,16}$' then
    return json_build_object('error', 'Nickname must be 3–16 letters, numbers, spaces or _ . -');
  end if;
  if exists(select 1 from player where lower(nick) = lower(v_nick)) then
    return json_build_object('error', 'That nickname is taken');
  end if;
  v_hash := encode(digest(v_token, 'sha256'), 'hex');
  insert into player(nick, token_hash, code) values (v_nick, v_hash, new_code()) returning id into v_id;
  insert into player_token(token_hash, player_id) values (v_hash, v_id);
  return json_build_object('id', v_id, 'token', v_token, 'nick', v_nick);
end $$;

create or replace function my_code(p_id uuid, p_token text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare v_code text;
begin
  if not auth_player(p_id, p_token) then return json_build_object('error', 'unknown player'); end if;
  select code into v_code from player where id = p_id;
  if v_code is null then v_code := new_code(); update player set code = v_code where id = p_id; end if;
  return json_build_object('code', v_code);
end $$;

create or replace function claim_code(p_code text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare v_code text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g')); p player; v_token text := encode(gen_random_bytes(24), 'hex');
begin
  if length(v_code) <> 8 then return json_build_object('error', 'Codes have 8 letters and numbers'); end if;
  select * into p from player where code = v_code;
  if p is null then return json_build_object('error', 'Code not found'); end if;
  insert into player_token(token_hash, player_id) values (encode(digest(v_token, 'sha256'), 'hex'), p.id);
  return json_build_object('id', p.id, 'token', v_token, 'nick', p.nick);
end $$;

revoke execute on function new_code() from public, anon, authenticated;
grant execute on function my_code(uuid, text), claim_code(text) to anon, authenticated;
