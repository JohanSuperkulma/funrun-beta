-- FunRun shop. Run after supabase-upgrade.sql and supabase-results.sql.
create table if not exists private.funrun_shops (
 room_id uuid not null references public.funrun_rooms(id) on delete cascade,
 shop_index integer not null, lat double precision not null, lng double precision not null,
 sale_item text not null, stock jsonb not null, primary key(room_id,shop_index)
);
create table if not exists private.funrun_shop_players (
 room_id uuid not null, user_id uuid not null, spent integer not null default 0 check(spent>=0),
 inventory jsonb not null default '{}'::jsonb, hidden_until timestamptz, reveal_until timestamptz,
 primary key(room_id,user_id), foreign key(room_id,user_id) references public.funrun_members(room_id,user_id) on delete cascade
);
alter table private.funrun_shops enable row level security;
alter table private.funrun_shop_players enable row level security;
revoke all on private.funrun_shops,private.funrun_shop_players from public,anon,authenticated;

create or replace function private.shop_catalog() returns jsonb language sql immutable
set search_path=pg_catalog as $$
 select '{"hide":150,"reveal":120,"shield":100,"headstart":100,"mystery":80}'::jsonb;
$$;
revoke all on function private.shop_catalog() from public,anon,authenticated;

create or replace function private.init_funrun_shops() returns trigger
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare p jsonb; i integer:=0; la double precision; ln double precision; catalog jsonb:=private.shop_catalog();
begin
 if new.phase='live' and old.phase='lobby' then
  delete from private.funrun_shops where room_id=new.id;
  delete from private.funrun_shop_players where room_id=new.id;
  if coalesce((new.game_options->>'shopEnabled')::boolean,false) then
   if coalesce(jsonb_typeof(new.game_options->'shops'),'null')<>'array' or jsonb_array_length(new.game_options->'shops') not between 1 and 4 then
    raise exception 'Plasser 1–4 shopper på kartet før start.';
   end if;
   for p in select value from jsonb_array_elements(new.game_options->'shops') loop
    la:=(p->>'lat')::double precision; ln:=(p->>'lng')::double precision;
    if la is null or ln is null or la not between -90 and 90 or ln not between -180 and 180
       or not private.point_inside_zone(la,ln,new.game_options->'zone') then raise exception 'Shoppen må ligge i spilleområdet.'; end if;
    insert into private.funrun_shops values(new.id,i,la,ln,(array['hide','reveal','shield','headstart','mystery'])[1+floor(random()*5)::integer],
      '{"hide":5,"reveal":5,"shield":5,"headstart":5,"mystery":5}'::jsonb);
    i:=i+1;
   end loop;
  end if;
 end if;
 return new;
end; $$;
revoke all on function private.init_funrun_shops() from public,anon,authenticated;
drop trigger if exists funrun_init_shops on public.funrun_rooms;
create trigger funrun_init_shops after update of phase on public.funrun_rooms for each row execute function private.init_funrun_shops();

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
 return jsonb_build_object('coins',earned-coalesce(spent,0),'inventory',coalesce(inv,'{}'::jsonb),'catalog',private.shop_catalog(),'shops',result,
  'reveal_until',(select reveal_until from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid()));
end; $$;

create or replace function public.funrun_shop_buy(p_room_id uuid,p_shop_index integer,p_item text,p_quantity integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare sh private.funrun_shops%rowtype; pos public.funrun_positions%rowtype; pl private.funrun_shop_players%rowtype;
 price integer; earned integer; d double precision; qty integer; role_name text;
begin
 if p_item is null or p_quantity is null or p_quantity not between 1 and 5 or not (private.shop_catalog() ? p_item) then raise exception 'Ugyldig kjøp.'; end if;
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
 qty:=coalesce((sh.stock->>p_item)::integer,0);
 if qty<p_quantity then raise exception 'Det er for få varer på lager.'; end if;
 price:=(private.shop_catalog()->>p_item)::integer;
 if sh.sale_item=p_item then price:=ceil(price*0.5)::integer; end if;
 insert into private.funrun_shop_players(room_id,user_id) values(p_room_id,auth.uid()) on conflict do nothing;
 select * into pl from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid() for update;
 select floor(coalesce((select meters from private.funrun_round_distance where room_id=p_room_id and user_id=auth.uid()),0)/10)::integer into earned;
 if earned-pl.spent<price*p_quantity then raise exception 'Du har ikke nok koin.'; end if;
 update private.funrun_shops set stock=jsonb_set(stock,array[p_item],to_jsonb(qty-p_quantity)) where room_id=p_room_id and shop_index=p_shop_index;
 update private.funrun_shop_players set spent=spent+price*p_quantity,
  inventory=jsonb_set(inventory,array[p_item],to_jsonb(coalesce((inventory->>p_item)::integer,0)+p_quantity))
 where room_id=p_room_id and user_id=auth.uid();
 return public.funrun_shop_state(p_room_id);
end; $$;

create or replace function public.funrun_shop_use(p_room_id uuid,p_item text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare pl private.funrun_shop_players%rowtype; n integer; role_name text; effect text;
begin
 perform 1 from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now() for update;
 if not found or not private.is_member(p_room_id) then raise exception 'Runden er ikke aktiv.'; end if;
 select role into role_name from public.funrun_roles where room_id=p_room_id and user_id=auth.uid();
 if role_name is null or role_name not in ('hunter','runner') then raise exception 'Du kan ikke bruke varer nå.'; end if;
 select * into pl from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid() for update;
 n:=coalesce((pl.inventory->>p_item)::integer,0);
 if n<1 or not (private.shop_catalog() ? p_item) then raise exception 'Du har ikke denne varen.'; end if;
 if (p_item in ('hide','headstart') and role_name<>'runner') or (p_item='reveal' and role_name<>'hunter') then raise exception 'Varen passer ikke rollen din.'; end if;
 -- Shield stays in inventory until a boundary penalty consumes it.
 if p_item='shield' then raise exception 'Skjold brukes automatisk ved neste sonebrudd.'; end if;
 update private.funrun_shop_players set inventory=jsonb_set(inventory,array[p_item],to_jsonb(n-1))
 where room_id=p_room_id and user_id=auth.uid();
 if p_item in ('hide','headstart') then
  update private.funrun_shop_players set hidden_until=greatest(now(),coalesce(hidden_until,now()))+case when p_item='hide' then interval '15 seconds' else interval '30 seconds' end
  where room_id=p_room_id and user_id=auth.uid(); effect:=case when p_item='hide' then 'Posisjonen din er skjult i 15 sekunder.' else 'Du får 30 sekunder skjult forsprang på kartet.' end;
 elsif p_item='reveal' then
  update private.funrun_shop_players set reveal_until=greatest(now(),coalesce(reveal_until,now()))+interval '10 seconds'
  where room_id=p_room_id and user_id=auth.uid(); effect:='Kartet viser flukterne i 10 sekunder.';
 else
  effect:=(array['shield','mystery','reveal'])[1+floor(random()*3)::integer];
  if effect='reveal' and role_name='runner' then effect:='hide'; end if;
  if effect='mystery' then effect:='headstart'; end if;
  if effect='headstart' and role_name='hunter' then effect:='shield'; end if;
  update private.funrun_shop_players set inventory=jsonb_set(inventory,array[effect],to_jsonb(coalesce((inventory->>effect)::integer,0)+1))
  where room_id=p_room_id and user_id=auth.uid();
  effect:='Mysteriepakken ga en ny vare: '||effect;
 end if;
 return jsonb_build_object('effect',effect,'state',public.funrun_shop_state(p_room_id));
end; $$;

create or replace function public.funrun_get_visible_positions(p_room_id uuid)
returns table(user_id uuid, lat double precision, lng double precision, updated_at timestamptz)
language plpgsql security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_room public.funrun_rooms%rowtype;
  v_display text;
  v_precision text;
  v_reveal boolean;
begin
  if not private.is_member(p_room_id) or not private.is_hunter(p_room_id) then
    raise exception 'Bare en jeger i lobbyen kan se posisjonene.';
  end if;
  select * into v_room from public.funrun_rooms r
  where r.id=p_room_id and r.phase='live' and r.started_at<=now();
  if not found then return; end if;
  select exists(select 1 from private.funrun_shop_players s where s.room_id=p_room_id and s.user_id=auth.uid() and s.reveal_until>now()) into v_reveal;
  if not v_reveal and v_room.reveal_every_minutes>0 and (v_room.reveal_until is null or v_room.reveal_until<=now()) then return; end if;
  v_display := coalesce(v_room.game_options->>'positionDisplay','names');
  v_precision := coalesce(v_room.game_options->>'positionPrecision','approx');
  if v_display='area' and not v_reveal then return; end if;
  return query
    select p.user_id,
      case when v_precision='exact' then p.lat else round(p.lat::numeric,3)::double precision end,
      case when v_precision='exact' then p.lng else round(p.lng::numeric,3)::double precision end,
      p.updated_at
    from public.funrun_positions p
    join public.funrun_roles r on r.room_id=p.room_id and r.user_id=p.user_id and r.role='runner'
    where p.room_id=p_room_id and p.updated_at>now()-interval '20 seconds' and p.user_id<>auth.uid()
      and not exists(select 1 from private.funrun_shop_players s where s.room_id=p_room_id and s.user_id=p.user_id and s.hidden_until>now());
end;
$$;

create or replace function public.funrun_apply_zone_penalty(p_room_id uuid)
returns text
language plpgsql security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_room public.funrun_rooms%rowtype;
  v_position public.funrun_positions%rowtype;
  v_new_role text;
  v_runners integer;
  v_inv jsonb;
begin
  select * into v_room from public.funrun_rooms r where r.id=p_room_id for update;
  if not found or v_room.phase<>'live' or v_room.started_at>now()
    or not private.is_member(p_room_id)
    or not exists(select 1 from public.funrun_roles r where r.room_id=p_room_id and r.user_id=auth.uid() and r.role='runner') then
    raise exception 'Regelen for sonegrensen kan ikke brukes nå.';
  end if;
  select * into v_position from public.funrun_positions p
    where p.room_id=p_room_id and p.user_id=auth.uid() and p.updated_at>now()-interval '20 seconds';
  if not found or private.point_inside_zone(v_position.lat,v_position.lng,v_room.game_options->'zone') then
    raise exception 'GPS viser ikke at du er utenfor spilleområdet.';
  end if;
  select inventory into v_inv from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid() for update;
  if coalesce((v_inv->>'shield')::integer,0)>0 then
    update private.funrun_shop_players set inventory=jsonb_set(inventory,'{shield}',to_jsonb((v_inv->>'shield')::integer-1))
      where room_id=p_room_id and user_id=auth.uid();
    return 'shield';
  end if;
  v_new_role := case when v_room.game_options->>'outsideRule'='hunter' then 'hunter' else 'out' end;
  update public.funrun_roles set role=v_new_role where room_id=p_room_id and user_id=auth.uid();
  if v_new_role='out' then delete from public.funrun_positions where room_id=p_room_id and user_id=auth.uid(); end if;
  select count(*) into v_runners from public.funrun_roles r where r.room_id=p_room_id and r.role='runner';
  if v_runners=0 then
    update public.funrun_rooms set phase='finished',winner='hunter' where id=p_room_id;
    delete from public.funrun_positions where room_id=p_room_id;
  end if;
  return v_new_role;
end;
$$;
revoke all on function public.funrun_shop_state(uuid),public.funrun_shop_buy(uuid,integer,text,integer),public.funrun_shop_use(uuid,text) from public,anon;
grant execute on function public.funrun_shop_state(uuid),public.funrun_shop_buy(uuid,integer,text,integer),public.funrun_shop_use(uuid,text) to authenticated;
