-- クロエの編集（変更箱）だけをなくして、見るだけに戻す。
-- 消えるのは、クロエの変更依頼と変更履歴だけ。端末の中の品物、家族の品物、今の接続と鍵はそのまま残る。
begin;
drop function if exists public.chloe_command(jsonb);
drop function if exists public.chloe_command_status(jsonb);
drop function if exists public.chloe_set_edit(text,boolean);
drop function if exists public.chloe_next(text);
drop function if exists public.chloe_done(text,text,text,text,jsonb,bigint);
drop function if exists public.chloe_history(text);
drop function if exists public.chloe_undo(text,text);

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

drop function if exists chloe.add_undo(uuid,text,text,jsonb,boolean);
drop function if exists chloe.tidy(uuid);
drop function if exists chloe.caller_id();
drop function if exists chloe.view(chloe.commands);
drop table if exists chloe.commands;
alter table chloe.connections drop column if exists can_edit;
commit;
notify pgrst, 'reload schema';
select '見るだけに戻しました' as "結果";
