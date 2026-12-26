-- 買い物リスト：「クロエとの接続」のサーバー側（見る・追加する・消す）。
-- Supabase の SQL Editor に全部貼り付けて Run を1回押す。もう一度流しても、今の接続と鍵はそのまま使える。
-- 先に schema.sql を流してある必要はない。schema.sql の表（家族の品物など）には一切さわらない。
-- 元に戻すとき：見るだけに戻すなら chloe-edit-remove.sql、全部なくすなら chloe-remove.sql を流す。
--
-- ・接続を許可した端末が送ってきたリストの写しを、外から直接さわれない場所（chloe スキーマ）に置く。
-- ・読み書きは下の chloe_* 関数だけから行う。鍵は、そのままでは保存せず、照合用に変換した値だけを置く。
-- ・鍵は2種類。端末用（写しを送る・依頼を受け取る・止める）と、クロエ用（写しを読む・依頼を出す）。
-- ・クロエの変更は「変更箱」（chloe.commands）に依頼として入るだけ。品物を実際に変えるのは、つないだ端末のアプリ。
-- ・編集は、アプリで許可するまで受け付けない（can_edit の初めの値は false）。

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
alter table chloe.connections add column if not exists can_edit boolean not null default false;

-- 変更箱（依頼と、その結果。30日たったら消す）
create table if not exists chloe.commands (
  conn uuid not null references chloe.connections on delete cascade,
  request_id text not null,
  seq bigint generated always as identity,
  body jsonb not null,              -- 受け取った依頼（同じ番号で違う内容が来たときに気づくため）
  by_app boolean not null default false,  -- アプリの変更履歴から取り消したもの
  action text not null check (action in ('add', 'remove', 'undo')),
  scope text check (scope in ('personal', 'family')),
  item_id text,
  name text,
  category text,
  item_created_at text,
  reason text,                      -- bought（買えた）か deleted（不要になった）
  target text,                      -- 取り消す依頼の request_id
  status text not null default 'pending' check (status in ('pending', 'applied', 'rejected', 'conflict', 'expired')),
  error text,
  undone_by text,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '7 days',
  done_at timestamptz,
  reported boolean not null default false, -- 端末から結果が届いたか
  after_revision bigint,            -- 反映した時点の写しの版。これより新しい写しが届いたら revision に入れる
  revision bigint,
  primary key (conn, request_id)
);
create index if not exists commands_queue on chloe.commands (conn, status, seq);

alter table chloe.connections enable row level security;
alter table chloe.commands enable row level security;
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

create or replace function chloe.caller_id() returns uuid
language sql stable set search_path = '' as $$
  select id from chloe.connections
  where key_hash = chloe.hash(btrim(nullif(current_setting('request.headers', true), '')::json->>'x-chloe-key'))
$$;

-- 期限の切れた依頼に印をつけ、30日たった履歴を消す
create or replace function chloe.tidy(p_conn uuid) returns void
language sql volatile set search_path = '' as $$
  update chloe.commands set status = 'expired', error = 'expired', done_at = now()
    where conn = p_conn and status = 'pending' and expires_at < now();
  delete from chloe.commands where conn = p_conn and created_at < now() - interval '30 days';
$$;

create or replace function chloe.view(c chloe.commands) returns jsonb
language sql immutable set search_path = '' as $$
  select jsonb_build_object('request_id', c.request_id, 'action', c.action, 'scope', c.scope,
    'item_id', c.item_id, 'name', c.name, 'category', c.category, 'reason', c.reason,
    'target_request_id', c.target, 'status', c.status, 'error', c.error, 'undone', c.undone_by is not null,
    'created_at', c.created_at, 'expires_at', c.expires_at, 'done_at', c.done_at, 'revision', c.revision)
$$;

-- 取り消しの依頼を入れる。取り消せないものは、入れずに理由を返す
create or replace function chloe.add_undo(p_conn uuid, p_request text, p_target text, p_body jsonb, p_app boolean) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare t chloe.commands; n chloe.commands;
begin
  select * into t from chloe.commands where conn = p_conn and request_id = p_target;
  if not found then return jsonb_build_object('error', 'notfound'); end if;
  if t.undone_by is not null then return jsonb_build_object('error', 'already_undone'); end if;
  if t.action = 'undo' or t.status not in ('pending', 'applied') then
    return jsonb_build_object('error', 'not_undoable');
  end if;
  insert into chloe.commands (conn, request_id, body, by_app, action, scope, name, category, target)
    values (p_conn, p_request, p_body, p_app, 'undo', t.scope, t.name, t.category, p_target) returning * into n;
  return chloe.view(n);
end $$;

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
    update chloe.commands set revision = p_revision
      where conn = c.id and status = 'applied' and revision is null and after_revision < p_revision;
  end if;
  return jsonb_build_object('ok', true, 'revision', c.revision, 'synced_at', c.synced_at, 'read_at', c.read_at,
    'can_edit', c.can_edit);
end $$;

-- 編集の許可を切り替える。止めたら、まだ反映していないクロエの依頼も断る
create or replace function public.chloe_set_edit(p_token text, p_on boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c uuid;
begin
  update chloe.connections set can_edit = coalesce(p_on, false) where app_hash = chloe.hash(p_token) returning id into c;
  if not found then return jsonb_build_object('error', 'token'); end if;
  if not coalesce(p_on, false) then
    update chloe.commands set status = 'rejected', error = 'edit_off', done_at = now()
      where conn = c and status = 'pending' and not by_app;
  end if;
  return jsonb_build_object('ok', true, 'can_edit', coalesce(p_on, false));
end $$;

-- いちばん古い、まだ反映していない依頼を1つ受け取る
create or replace function public.chloe_next(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c chloe.connections; n chloe.commands; t chloe.commands;
begin
  select * into c from chloe.connections where app_hash = chloe.hash(p_token);
  if not found then return jsonb_build_object('error', 'token'); end if;
  perform chloe.tidy(c.id);
  select * into n from chloe.commands where conn = c.id and status = 'pending' order by seq limit 1;
  if not found then return jsonb_build_object('can_edit', c.can_edit, 'command', null); end if;
  if n.target is not null then
    select * into t from chloe.commands where conn = c.id and request_id = n.target;
  end if;
  return jsonb_build_object('can_edit', c.can_edit, 'command', chloe.view(n),
    'target', case when t.request_id is null then null
              else chloe.view(t) || jsonb_build_object('item_created_at', t.item_created_at) end);
end $$;

-- 反映した結果を記録する。p_item は、追加した・消した・戻した品物
create or replace function public.chloe_done(p_token text, p_request text, p_status text, p_error text, p_item jsonb, p_revision bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare c uuid; n chloe.commands;
begin
  select id into c from chloe.connections where app_hash = chloe.hash(p_token) for update;
  if not found then return jsonb_build_object('error', 'token'); end if;
  if p_status is null or p_status not in ('applied', 'rejected', 'conflict') then
    return jsonb_build_object('error', 'status');
  end if;
  update chloe.commands set status = p_status, error = left(p_error, 40), done_at = now(), reported = true,
      after_revision = coalesce(p_revision, 0),
      item_id = coalesce(left(p_item->>'id', 40), item_id), name = coalesce(left(p_item->>'name', 200), name),
      category = coalesce(left(p_item->>'category', 20), category),
      item_created_at = coalesce(left(p_item->>'created_at', 40), item_created_at)
    where conn = c and request_id = p_request and not reported returning * into n;
  if found and n.action = 'undo' and p_status = 'applied' then
    update chloe.commands set undone_by = n.request_id where conn = c and request_id = n.target;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- 変更履歴（新しい順、30日分）
create or replace function public.chloe_history(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c uuid;
begin
  select id into c from chloe.connections where app_hash = chloe.hash(p_token);
  if not found then return jsonb_build_object('error', 'token'); end if;
  perform chloe.tidy(c);
  return jsonb_build_object('commands', (select coalesce(jsonb_agg(chloe.view(h) || jsonb_build_object('by_app', h.by_app) order by h.seq desc), '[]')
    from (select * from chloe.commands where conn = c order by seq desc limit 200) h));
end $$;

-- アプリの変更履歴から取り消す（編集の許可を止めていても使える）
create or replace function public.chloe_undo(p_token text, p_target text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c uuid;
begin
  select id into c from chloe.connections where app_hash = chloe.hash(p_token) for update;
  if not found then return jsonb_build_object('error', 'token'); end if;
  return chloe.add_undo(c, 'app-' || gen_random_uuid(), p_target, '{}', true);
end $$;

-- 接続を止める。写しと鍵をサーバーから消す
create or replace function public.chloe_disconnect(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  delete from chloe.connections where app_hash = chloe.hash(p_token);
  return jsonb_build_object('ok', true);
end $$;

-- ===== クロエが呼ぶ関数（クロエ用の鍵） =====

-- 鍵は x-chloe-key ヘッダーで受け取る（ヘッダーを付けられないときだけ p_key）
create or replace function public.chloe_read(p_key text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c chloe.connections;
  k text := coalesce(nullif(current_setting('request.headers', true), '')::json->>'x-chloe-key', p_key);
begin
  update chloe.connections set read_at = now() where key_hash = chloe.hash(btrim(k)) returning * into c;
  if not found then return jsonb_build_object('error', 'key'); end if;
  perform chloe.tidy(c.id);
  return jsonb_build_object('revision', c.revision, 'synced_at', c.synced_at, 'now', now(),
    'personal', (select coalesce(jsonb_agg(i - 'list' order by n), '[]')
                 from jsonb_array_elements(c.items) with ordinality as t(i, n) where i->>'list' = 'personal'),
    'family', (select coalesce(jsonb_agg(i - 'list' order by n), '[]')
               from jsonb_array_elements(c.items) with ordinality as t(i, n) where i->>'list' = 'family'),
    'can_edit', c.can_edit,
    'pending', (select coalesce(jsonb_agg(chloe.view(q) order by q.seq), '[]')
                from chloe.commands q where q.conn = c.id and q.status = 'pending'));
end $$;

-- 変更の依頼を変更箱に入れる。本文のJSONをそのまま受け取る（名前のない引数にすると、PostgREST が本文を丸ごと渡す）。
-- 同じ request_id を送り直しても、依頼は増えない
create or replace function public.chloe_command(jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c chloe.connections; o chloe.commands; i jsonb;
  b jsonb := jsonb_strip_nulls(jsonb_build_object(
    'action', $1->>'action', 'scope', $1->>'scope', 'reason', $1->>'reason', 'item_id', $1->>'item_id',
    'name', nullif(btrim(regexp_replace($1->>'name', '[[:cntrl:]]+', ' ', 'g')), ''),
    'category', $1->>'category', 'target_request_id', $1->>'target_request_id'));
  r text := btrim($1->>'request_id');
begin
  -- 行をつかんでから進む（同じ依頼が同時に2つ来ても、1つにするため）
  select * into c from chloe.connections where id = chloe.caller_id() for update;
  if not found then return jsonb_build_object('error', 'key'); end if;
  if coalesce(r, '') = '' or char_length(r) > 80 then return jsonb_build_object('error', 'invalid', 'field', 'request_id'); end if;
  perform chloe.tidy(c.id);
  select * into o from chloe.commands where conn = c.id and request_id = r;
  if found then
    if o.body <> b then return jsonb_build_object('error', 'request_id_used'); end if;
    return chloe.view(o) || jsonb_build_object('duplicate', true);
  end if;
  if not c.can_edit then return jsonb_build_object('error', 'edit_off'); end if;
  if (select count(*) filter (where status = 'pending') >= 50 or count(*) >= 2000 from chloe.commands where conn = c.id) then
    return jsonb_build_object('error', 'full');
  end if;

  if b->>'action' = 'undo' then
    return chloe.add_undo(c.id, r, b->>'target_request_id', b, false);
  end if;
  if coalesce(b->>'action', '') not in ('add', 'remove') then return jsonb_build_object('error', 'invalid', 'field', 'action'); end if;
  if coalesce(b->>'scope', '') not in ('personal', 'family') then return jsonb_build_object('error', 'invalid', 'field', 'scope'); end if;

  if b->>'action' = 'add' then
    if char_length(coalesce(b->>'name', '')) not between 1 and 200 then return jsonb_build_object('error', 'invalid', 'field', 'name'); end if;
    if coalesce(b->>'category', '食品') not in ('食品', '日用品', 'その他') then return jsonb_build_object('error', 'invalid', 'field', 'category'); end if;
    insert into chloe.commands (conn, request_id, body, action, scope, item_id, name, category)
      values (c.id, r, b, 'add', b->>'scope', gen_random_uuid()::text, b->>'name', coalesce(b->>'category', '食品'))
      returning * into o;
    return chloe.view(o);
  end if;

  if coalesce(b->>'reason', '') not in ('bought', 'deleted') then return jsonb_build_object('error', 'invalid', 'field', 'reason'); end if;
  if coalesce(b->>'item_id', '') = '' then return jsonb_build_object('error', 'invalid', 'field', 'item_id'); end if;
  -- クロエが見ていた品名を控えておき、端末で品名が変わっていたら消さない
  select x into i from jsonb_array_elements(c.items) x where x->>'id' = b->>'item_id' and x->>'list' = b->>'scope' limit 1;
  insert into chloe.commands (conn, request_id, body, action, scope, item_id, name, category, reason, status, error, done_at, reported)
    values (c.id, r, b, 'remove', b->>'scope', left(b->>'item_id', 40), i->>'name', i->>'category', b->>'reason',
      case when i is null then 'conflict' else 'pending' end, case when i is null then 'gone' end,
      case when i is null then now() end, i is null)
    returning * into o;
  return chloe.view(o);
end $$;

-- 依頼の結果を見る
create or replace function public.chloe_command_status(jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c uuid := chloe.caller_id(); o chloe.commands;
begin
  if c is null then return jsonb_build_object('error', 'key'); end if;
  perform chloe.tidy(c);
  select * into o from chloe.commands where conn = c and request_id = btrim($1->>'request_id');
  if not found then return jsonb_build_object('error', 'notfound'); end if;
  return chloe.view(o);
end $$;

revoke all on all functions in schema chloe from public, anon, authenticated;
do $$
declare f text;
begin
  foreach f in array array['chloe_connect()', 'chloe_rekey(text)', 'chloe_push(text,bigint,jsonb,text)',
    'chloe_disconnect(text)', 'chloe_read(text)', 'chloe_set_edit(text,boolean)', 'chloe_next(text)',
    'chloe_done(text,text,text,text,jsonb,bigint)', 'chloe_history(text)', 'chloe_undo(text,text)',
    'chloe_command(jsonb)', 'chloe_command_status(jsonb)']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;

commit;

notify pgrst, 'reload schema';

-- 最後にこの1行が「できました」と出れば完了
select 'できました' as "結果";
