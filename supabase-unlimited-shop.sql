-- FunRun: unlimited shop stock. Run after supabase-shop.sql.
create or replace function public.funrun_shop_buy(p_room_id uuid,p_shop_index integer,p_item text,p_quantity integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare sh private.funrun_shops%rowtype; pos public.funrun_positions%rowtype; pl private.funrun_shop_players%rowtype;
 price integer; earned integer; d double precision; role_name text;
begin
 if p_item is null or p_quantity is null or p_quantity < 1 or not (private.shop_catalog() ? p_item) then raise exception 'Ugyldig kjøp.'; end if;
 -- Serialize purchases with round transitions and other purchases.
 perform 1 from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now() for update;
 if not found or not private.is_member(p_room_id) then raise exception 'Runden er ikke aktiv.'; end if;
 select role into role_name from public.funrun_roles where room_id=p_room_id and user_id=auth.uid();
 if role_name is null or role_name not in ('hunter','runner') then raise exception 'Du kan ikke handle nå.'; end if;
 if (p_item in ('hide','headstart') and role_name<>'runner') or (p_item='reveal' and role_name<>'hunter') then raise exception 'Varen er ikke tilgjengelig for rollen din.'; end if;
 select * into sh from private.funrun_shops where room_id=p_room_id and shop_index=p_shop_index for update;
 if not found then raise exception 'Fant ikke shoppen.'; end if;
 select * into pos from public.funrun_positions where room_id=p_room_id and user_id=auth.uid() and updated_at>now()-interval '30 seconds';
 if not found then raise exception 'GPS-posisjonen mangler.'; end if;
 d:=12742000*asin(sqrt(least(1.0,greatest(0.0,power(sin(radians(pos.lat-sh.lat)/2),2)+cos(radians(pos.lat))*cos(radians(sh.lat))*power(sin(radians(pos.lng-sh.lng)/2),2)))));
 if d>10 then raise exception 'Gå inn i shop-sirkelen først.'; end if;
 price:=(private.shop_catalog()->>p_item)::integer;
 if sh.sale_item=p_item then price:=ceil(price*0.5)::integer; end if;
 insert into private.funrun_shop_players(room_id,user_id) values(p_room_id,auth.uid()) on conflict do nothing;
 select * into pl from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid() for update;
 select floor(coalesce((select meters from private.funrun_round_distance where room_id=p_room_id and user_id=auth.uid()),0)/10)::integer into earned;
 if earned-pl.spent<price::bigint*p_quantity then raise exception 'Du har ikke nok koin.'; end if;
 update private.funrun_shop_players set spent=spent+price*p_quantity,
  inventory=jsonb_set(inventory,array[p_item],to_jsonb(coalesce((inventory->>p_item)::integer,0)+p_quantity))
 where room_id=p_room_id and user_id=auth.uid();
 return public.funrun_shop_state(p_room_id);
end; $$;
revoke all on function public.funrun_shop_buy(uuid,integer,text,integer) from public,anon;
grant execute on function public.funrun_shop_buy(uuid,integer,text,integer) to authenticated;
