-- 「クロエとの接続」のサーバー側を、全部なかったことにする（chloe.sql の取り消し）。
-- 消えるのは、クロエ用の写し・鍵・変更履歴だけ。端末の中の品物と、家族の品物はそのまま残る。
begin;
drop function if exists public.chloe_command(jsonb);
drop function if exists public.chloe_command_status(jsonb);
drop function if exists public.chloe_set_edit(text,boolean);
drop function if exists public.chloe_next(text);
drop function if exists public.chloe_done(text,text,text,text,jsonb,bigint);
drop function if exists public.chloe_history(text);
drop function if exists public.chloe_undo(text,text);
drop function if exists public.chloe_connect();
drop function if exists public.chloe_rekey(text);
drop function if exists public.chloe_push(text,bigint,jsonb,text);
drop function if exists public.chloe_disconnect(text);
drop function if exists public.chloe_read(text);
drop schema if exists chloe cascade;
commit;
notify pgrst, 'reload schema';
select '消しました' as "結果";
