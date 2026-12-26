-- 買い物リスト：家族共有のサーバー側。
-- Supabase の SQL Editor に全部貼り付けて Run を1回押す。もう一度流しても、入っている品物は消えない。
--
-- ・家族の品物は、外から直接さわれない場所（family スキーマ）に置く。読み書きは下の family_* 関数だけから行う。
-- ・合言葉と端末の鍵は、そのままでは保存せず、照合用に変換した値だけを置く。
-- ・以前の保存先（public.shopping_items）は、外からの読み書きを止める。中のデータは消さない。

begin;

create schema if not exists family;
revoke all on schema family from public, anon, authenticated;

create table if not exists family.settings (
  one boolean primary key default true check (one),
  pepper text not null
);
insert into family.settings (pepper)
  values (gen_random_uuid()::text || gen_random_uuid()::text)
  on conflict do nothing;

create table if not exists family.groups (
  id uuid primary key default gen_random_uuid(),
  pass_hash bytea not null unique,
  created_at timestamptz not null default now()
);

create table if not exists family.members (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references family.groups on delete cascade,
  name text not null,
  token_hash bytea not null unique,
  joined_at timestamptz not null default now()
);
create index if not exists members_group on family.members (group_id);

create table if not exists family.items (
  group_id uuid not null references family.groups on delete cascade,
  id uuid not null,
  name text not null,
  category text not null,
  created_at timestamptz not null default now(),
  primary key (group_id, id)
);

-- 合言葉の間違いと、グループ作成の回数（しばらく受け付けないための記録。1日で消える）
create table if not exists family.attempts (
  at timestamptz not null default now(),
  kind text not null,
  who text not null
);
create index if not exists attempts_at on family.attempts (at);

alter table family.settings enable row level security;
alter table family.groups   enable row level security;
alter table family.members  enable row level security;
alter table family.items    enable row level security;
alter table family.attempts enable row level security;
revoke all on all tables in schema family from public, anon, authenticated;

-- ===== 内側だけで使う関数 =====

-- 全角・半角、大文字・小文字、空白の違いをなくす
create or replace function family.norm(p text) returns text
language sql immutable set search_path = '' as $$
  select lower(regexp_replace(normalize(coalesce(p, ''), NFKC), '\s+', '', 'g'))
$$;

create or replace function family.hash(p text) returns bytea
language sql stable set search_path = '' as $$
  select sha256(convert_to((select pepper from family.settings) || p, 'UTF8'))
$$;

create or replace function family.caller() returns text
language plpgsql stable set search_path = '' as $$
declare h json;
begin
  h := nullif(current_setting('request.headers', true), '')::json;
  return left(coalesce(h->>'cf-connecting-ip', split_part(h->>'x-forwarded-for', ',', 1), '-'), 60);
exception when others then
  return '-';
end $$;

-- 間違いが続いているか（同じ接続元で15分に10回、全体で15分に200回まで）
create or replace function family.too_many() returns boolean
language sql stable set search_path = '' as $$
  select count(*) filter (where who = family.caller()) >= 10 or count(*) >= 200
  from family.attempts
  where kind = 'miss' and at > now() - interval '15 minutes'
$$;

create or replace function family.note(p_kind text) returns void
language sql set search_path = '' as $$
  delete from family.attempts where at < now() - interval '1 day';
  insert into family.attempts (kind, who) values (p_kind, family.caller());
$$;

create or replace function family.group_of(p_token text) returns uuid
language sql stable set search_path = '' as $$
  select group_id from family.members where token_hash = family.hash(coalesce(p_token, ''))
$$;

create or replace function family.enter(p_group uuid, p_name text) returns text
language plpgsql set search_path = '' as $$
declare t text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  insert into family.members (group_id, name, token_hash)
    values (p_group, left(btrim(p_name), 12), family.hash(t));
  return t;
end $$;

-- ===== アプリから呼ぶ関数 =====

create or replace function public.family_list(p_token text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare g uuid := family.group_of(p_token);
begin
  if g is null then return jsonb_build_object('error', 'token'); end if;
  return jsonb_build_object(
    'members', (select coalesce(jsonb_agg(jsonb_build_object('name', m.name,
                  'me', m.token_hash = family.hash(p_token)) order by m.joined_at, m.id), '[]')
                from family.members m where m.group_id = g),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'name', i.name,
                'category', i.category, 'created_at', i.created_at) order by i.created_at desc, i.id), '[]')
              from family.items i where i.group_id = g));
end $$;

create or replace function public.family_create(p_pass text, p_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c text := family.norm(p_pass); g uuid; t text;
begin
  if btrim(coalesce(p_name, '')) = '' then return jsonb_build_object('error', 'name'); end if;
  if char_length(c) not between 4 and 40 then return jsonb_build_object('error', 'pass'); end if;
  if family.too_many() then return jsonb_build_object('error', 'wait'); end if;
  if (select count(*) from family.groups) >= 300
     or (select count(*) from family.attempts where kind = 'create' and who = family.caller()
         and at > now() - interval '1 day') >= 10
  then return jsonb_build_object('error', 'full'); end if;
  insert into family.groups (pass_hash) values (family.hash(c))
    on conflict do nothing returning id into g;
  if g is null then
    perform family.note('miss');
    return jsonb_build_object('error', 'taken');
  end if;
  perform family.note('create');
  t := family.enter(g, p_name);
  return public.family_list(t) || jsonb_build_object('token', t);
end $$;

create or replace function public.family_join(p_pass text, p_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare g uuid; t text;
begin
  if btrim(coalesce(p_name, '')) = '' then return jsonb_build_object('error', 'name'); end if;
  if family.too_many() then return jsonb_build_object('error', 'wait'); end if;
  select id into g from family.groups where pass_hash = family.hash(family.norm(p_pass)) for update;
  if g is null then
    perform family.note('miss');
    return jsonb_build_object('error', 'notfound');
  end if;
  if (select count(*) from family.members where group_id = g) >= 20 then
    return jsonb_build_object('error', 'full');
  end if;
  t := family.enter(g, p_name);
  return public.family_list(t) || jsonb_build_object('token', t);
end $$;

create or replace function public.family_leave(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  delete from family.members where token_hash = family.hash(coalesce(p_token, ''));
  return jsonb_build_object('ok', true);
end $$;

-- 同じ id をもう一度送っても増えない（通信が切れて送り直したときのため）
create or replace function public.family_add(p_token text, p_id uuid, p_name text, p_category text, p_created_at timestamptz default now())
returns jsonb language plpgsql security definer set search_path = '' as $$
declare g uuid := family.group_of(p_token); n text := btrim(coalesce(p_name, ''));
begin
  if g is null then return jsonb_build_object('error', 'token'); end if;
  if p_id is null or char_length(n) not between 1 and 200 then return jsonb_build_object('error', 'name'); end if;
  perform 1 from family.groups where id = g for update;
  if (select count(*) from family.items where group_id = g) >= 300 then
    return jsonb_build_object('error', 'full');
  end if;
  insert into family.items (group_id, id, name, category, created_at)
    values (g, p_id, n, left(coalesce(p_category, '食品'), 20), least(coalesce(p_created_at, now()), now()))
    on conflict do nothing;
  return jsonb_build_object('ok', true);
end $$;

-- 名前とカテゴリを直す。渡さなかったほうは変えない。もう無い品物なら found が false
create or replace function public.family_edit(p_token text, p_id uuid, p_name text default null, p_category text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare g uuid := family.group_of(p_token);
begin
  if g is null then return jsonb_build_object('error', 'token'); end if;
  if char_length(p_name) > 200 then return jsonb_build_object('error', 'name'); end if;
  update family.items set name = coalesce(nullif(btrim(p_name), ''), name),
                          category = coalesce(left(p_category, 20), category)
    where group_id = g and id = p_id;
  return jsonb_build_object('ok', true, 'found', found);
end $$;

create or replace function public.family_remove(p_token text, p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare g uuid := family.group_of(p_token);
begin
  if g is null then return jsonb_build_object('error', 'token'); end if;
  delete from family.items where group_id = g and id = p_id;
  return jsonb_build_object('ok', true, 'found', found);
end $$;

revoke all on all functions in schema family from public, anon, authenticated;
do $$
declare f text;
begin
  foreach f in array array[
    'family_list(text)', 'family_create(text,text)', 'family_join(text,text)', 'family_leave(text)',
    'family_add(text,uuid,text,text,timestamptz)', 'family_edit(text,uuid,text,text)', 'family_remove(text,uuid)']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;

-- ===== 以前の保存先を閉じる（データは残す） =====
do $$
begin
  if to_regclass('public.shopping_items') is not null then
    drop policy if exists "anon full access" on public.shopping_items;
    alter table public.shopping_items enable row level security;
    revoke all on public.shopping_items from public, anon, authenticated;
    if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime'
               and schemaname = 'public' and tablename = 'shopping_items') then
      alter publication supabase_realtime drop table public.shopping_items;
    end if;
  end if;
end $$;

commit;

notify pgrst, 'reload schema';

-- 最後にこの1行が「できました」と出れば完了
select 'できました' as "結果";
