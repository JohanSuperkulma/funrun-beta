-- FunRun: empty the shop catalog. Existing inventory is preserved.
create or replace function public.funrun_shop_state(p_room_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare earned integer; spent integer; inv jsonb; result jsonb;
begin
 if not private.is_member(p_room_id) or not exists(select 1 from public.funrun_rooms where id=p_room_id and phase='live') then
  raise exception 'Shoppen er bare tilgjengelig i en aktiv runde.';
 end if;
 select floor(coalesce((select meters from private.funrun_round_distance where room_id=p_room_id and user_id=auth.uid()),0)/10)::integer into earned;
 select s.spent,s.inventory into spent,inv from private.funrun_shop_players s where s.room_id=p_room_id and s.user_id=auth.uid();
 select coalesce(jsonb_agg(jsonb_build_object('index',shop_index,'lat',lat,'lng',lng,'sale',sale_item,'stock',stock) order by shop_index),'[]'::jsonb)
 into result from private.funrun_shops where room_id=p_room_id;
 return jsonb_build_object('coins',earned-coalesce(spent,0),'inventory',coalesce(inv,'{}'::jsonb),'catalog','{}'::jsonb,'shops',result,
  'reveal_until',(select reveal_until from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid()));
end; $$;


create or replace function public.funrun_shop_buy(p_room_id uuid,p_shop_index integer,p_item text,p_quantity integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 raise exception 'Shoppen har ingen varer akkurat nå.';
end; $$;
revoke all on function public.funrun_shop_state(uuid),public.funrun_shop_buy(uuid,integer,text,integer) from public,anon;
grant execute on function public.funrun_shop_state(uuid),public.funrun_shop_buy(uuid,integer,text,integer) to authenticated;
