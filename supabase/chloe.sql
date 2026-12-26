-- 買い物リスト：「クロエとの接続」のサーバー側（第1段階：見るだけ）。
-- Supabase の SQL Editor に全部貼り付けて Run を1回押す。もう一度流しても、今の接続は切れない。
-- 先に schema.sql を流してある必要はない。schema.sql の表（家族の品物など）には一切さわらない。
-- 元に戻すときは chloe-remove.sql を流す。
--
-- ・接続を許可した端末が送ってきたリストの写しを、外から直接さわれない場所（chloe スキーマ）に置く。
-- ・読み書きは下の chloe_* 関数だけから行う。鍵は、そのままでは保存せず、照合用に変換した値だけを置く。
-- ・鍵は2種類。端末用（写しを送る・止める）と、クロエ用（写しを読むだけ）。

begin;

create schema if not exists chloe;
revoke all on schema chloe from public, anon, authenticated;

create table if not exists chloe.connections (
  id uuid primary key default gen_random_uuid(),
  app_hash bytea not null unique,   -- 端末用の鍵
  key_hash bytea not null unique,   -- クロエ用の鍵
  revision bigint not null default 0,
  items jsonb not null default '[]',
  app_version text,
  created_at timestamptz not null default now(),
  synced_at timestamptz,            -- 端末が最後に写しを送った日時
  read_at timestamptz               -- クロエが最後に読んだ日時
);
alter table chloe.connections enable row level security;
revoke all on all tables in schema chloe from public, anon, authenticated;

-- ===== 内側だけで使う関数 =====

-- 鍵は長い乱数なので、変換した値から元の鍵は割り出せない
create or replace function chloe.hash(p text) returns bytea
language sql immutable set search_path = '' as $$
  select sha256(convert_to(coalesce(p, ''), 'UTF8'))
$$;
create or replace function chloe.new_key(p_prefix text) returns text
language sql volatile set search_path = '' as $$
  select p_prefix || replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '')
$$;

-- ===== アプリから呼ぶ関数（端末用の鍵） =====

create or replace function public.chloe_connect() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare a text := chloe.new_key('app_'); k text := chloe.new_key('chloe_');
begin
  -- 作っただけで一度も写しが届かなかった接続は、1日で消す
  delete from chloe.connections where synced_at is null and created_at < now() - interval '1 day';
  if (select count(*) from chloe.connections) >= 50 then return jsonb_build_object('error', 'full'); end if;
  insert into chloe.connections (app_hash, key_hash) values (chloe.hash(a), chloe.hash(k));
  return jsonb_build_object('token', a, 'key', k);
end $$;

-- クロエ用の鍵を作り直す。前の鍵はすぐ使えなくなる
create or replace function public.chloe_rekey(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare k text := chloe.new_key('chloe_');
begin
  update chloe.connections set key_hash = chloe.hash(k), read_at = null where app_hash = chloe.hash(p_token);
  if not found then return jsonb_build_object('error', 'token'); end if;
  return jsonb_build_object('key', k);
end $$;

-- 写しを送る。決めた項目だけを取り出して保存する。
-- 送った順と届いた順が入れ替わっても、古い内容で上書きしない（p_revision が大きいときだけ保存）
create or replace function public.chloe_push(p_token text, p_revision bigint, p_items jsonb, p_version text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare c chloe.connections;
begin
  select * into c from chloe.connections where app_hash = chloe.hash(p_token) for update;
  if not found then return jsonb_build_object('error', 'token'); end if;
  if p_revision is null or p_items is null or jsonb_typeof(p_items) <> 'array' then
    return jsonb_build_object('error', 'items');
  end if;
  if jsonb_array_length(p_items) > 1000 then return jsonb_build_object('error', 'full'); end if;
  if p_revision > c.revision then
    update chloe.connections set
      revision = p_revision,
      app_version = left(p_version, 30),
      synced_at = now(),
      items = (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', left(i->>'id', 40),
                 'list', case when i->>'list' = 'family' then 'family' else 'personal' end,
                 'name', left(i->>'name', 200),
                 'category', left(i->>'category', 20),
                 'created_at', left(i->>'created_at', 40)) order by n), '[]')
               from jsonb_array_elements(p_items) with ordinality as t(i, n))
      where id = c.id returning * into c;
  end if;
  return jsonb_build_object('ok', true, 'revision', c.revision, 'synced_at', c.synced_at, 'read_at', c.read_at);
end $$;

-- 接続を止める。写しと鍵をサーバーから消す
create or replace function public.chloe_disconnect(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  delete from chloe.connections where app_hash = chloe.hash(p_token);
  return jsonb_build_object('ok', true);
end $$;

-- ===== クロエが呼ぶ関数（クロエ用の鍵。見るだけ） =====

-- 鍵は x-chloe-key ヘッダーで受け取る（ヘッダーを付けられないときだけ p_key）
create or replace function public.chloe_read(p_key text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c chloe.connections;
  k text := coalesce(nullif(current_setting('request.headers', true), '')::json->>'x-chloe-key', p_key);
begin
  update chloe.connections set read_at = now() where key_hash = chloe.hash(btrim(k)) returning * into c;
  if not found then return jsonb_build_object('error', 'key'); end if;
  return jsonb_build_object('revision', c.revision, 'synced_at', c.synced_at, 'now', now(),
    'personal', (select coalesce(jsonb_agg(i - 'list' order by n), '[]')
                 from jsonb_array_elements(c.items) with ordinality as t(i, n) where i->>'list' = 'personal'),
    'family', (select coalesce(jsonb_agg(i - 'list' order by n), '[]')
               from jsonb_array_elements(c.items) with ordinality as t(i, n) where i->>'list' = 'family'));
end $$;

revoke all on all functions in schema chloe from public, anon, authenticated;
do $$
declare f text;
begin
  foreach f in array array['chloe_connect()', 'chloe_rekey(text)', 'chloe_push(text,bigint,jsonb,text)',
    'chloe_disconnect(text)', 'chloe_read(text)']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;

commit;

notify pgrst, 'reload schema';

-- 最後にこの1行が「できました」と出れば完了
select 'できました' as "結果";
