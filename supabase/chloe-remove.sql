-- 「クロエとの接続」のサーバー側を、全部なかったことにする（chloe.sql の取り消し）。
-- 消えるのは、クロエ用の写しと鍵だけ。端末の中の品物と、家族の品物はそのまま残る。
begin;
drop function if exists public.chloe_connect();
drop function if exists public.chloe_rekey(text);
drop function if exists public.chloe_push(text,bigint,jsonb,text);
drop function if exists public.chloe_disconnect(text);
drop function if exists public.chloe_read(text);
drop schema if exists chloe cascade;
commit;
notify pgrst, 'reload schema';
select '消しました' as "結果";
