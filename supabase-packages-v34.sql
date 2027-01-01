-- FunRun v34: run after the existing shop and multiplayer updates.
create table if not exists private.funrun_package_effects (
 id bigint generated always as identity primary key,
 room_id uuid not null references public.funrun_rooms(id) on delete cascade,
 user_id uuid not null, kind text not null,
 created_at timestamptz not null default now(), until_at timestamptz not null
);
alter table private.funrun_package_effects enable row level security;
revoke all on private.funrun_package_effects from public,anon,authenticated;
create index if not exists funrun_pkg_effect_idx on private.funrun_package_effects(room_id,user_id,until_at);
create table if not exists private.funrun_coin_adjustments (
 room_id uuid not null references public.funrun_rooms(id) on delete cascade,
 user_id uuid not null, amount integer not null default 0, primary key(room_id,user_id)
);
alter table private.funrun_coin_adjustments enable row level security;
revoke all on private.funrun_coin_adjustments from public,anon,authenticated;
alter table public.funrun_packages drop constraint if exists funrun_packages_outcome_check;
alter table public.funrun_packages add constraint funrun_packages_outcome_check
 check(outcome in ('super_advantage','extreme_advantage','advantage','disadvantage','extreme_disadvantage'));
create or replace function private.funrun_coins(p_room_id uuid,p_user_id uuid) returns integer
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select greatest(0, floor(coalesce((select meters from private.funrun_round_distance where room_id=p_room_id and user_id=p_user_id),0)/10)::integer
 +coalesce((select amount from private.funrun_coin_adjustments where room_id=p_room_id and user_id=p_user_id),0)
 -coalesce((select spent from private.funrun_shop_players where room_id=p_room_id and user_id=p_user_id),0));
$$;
revoke all on function private.funrun_coins(uuid,uuid) from public,anon,authenticated;
create or replace function private.reset_funrun_packages_v34() returns trigger
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 if new.phase='live' and old.phase='lobby' then
  delete from private.funrun_package_effects where room_id=new.id;
  delete from private.funrun_coin_adjustments where room_id=new.id;
 end if;
 return new;
end; $$;
revoke all on function private.reset_funrun_packages_v34() from public,anon,authenticated;
drop trigger if exists funrun_reset_packages_v34 on public.funrun_rooms;
create trigger funrun_reset_packages_v34 after update of phase on public.funrun_rooms for each row execute function private.reset_funrun_packages_v34();

create or replace function public.funrun_claim_package(p_room_id uuid,p_package_id uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.funrun_rooms%rowtype; p public.funrun_packages%rowtype; pos public.funrun_positions%rowtype;
 roll integer; choice integer; v_outcome text; level text; msg text; kind text; secs integer; item_key text; amount integer; choices text[];
begin
 select * into r from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now() for update;
 if not found or not private.is_member(p_room_id) or not coalesce((r.game_options->>'packagesEnabled')::boolean,false)
 or not exists(select 1 from public.funrun_roles where room_id=p_room_id and user_id=auth.uid() and role='runner') then
  raise exception 'Bare spillere på flukt kan åpne pakker i en aktiv runde.';
 end if;
 select * into p from public.funrun_packages where id=p_package_id and room_id=p_room_id for update;
 if not found or p.claimed_at is not null then raise exception 'Pakken er allerede åpnet.'; end if;
 select * into pos from public.funrun_positions where room_id=p_room_id and user_id=auth.uid() and updated_at>now()-interval '20 seconds';
 if not found or private.shop_distance(pos.lat,pos.lng,p.lat,p.lng)>5 then raise exception 'Gå innenfor 5-meterssirkelen først.'; end if;
 insert into private.funrun_shop_players(room_id,user_id) values(p_room_id,auth.uid()) on conflict do nothing;
 roll:=1+floor(random()*100)::integer;
 if roll=1 then
  v_outcome:='super_advantage';level:='Super fordel';item_key:='extra_life';msg:='Du fikk et ekstra liv. Det brukes automatisk når du blir tatt.';
 elsif roll<=6 then
  v_outcome:='extreme_advantage';level:='Ekstrem fordel';choice:=1+floor(random()*3)::integer;
  if choice=1 then amount:=150;msg:='Du fikk 150 koin.';
  elsif choice=2 then
   select array_agg(key) into choices from jsonb_each(private.shop_catalog()) where private.shop_role(key)='runner';
   msg:='Du fikk 3 tilfeldige varer i sekken.';
   for i in 1..3 loop
    item_key:=choices[1+floor(random()*array_length(choices,1))::integer];
    update private.funrun_shop_players set inventory=jsonb_set(inventory,array[item_key],to_jsonb(coalesce((inventory->>item_key)::integer,0)+1)) where room_id=p_room_id and user_id=auth.uid();
   end loop;
   item_key:=null;
  else kind:='hunter_view';secs:=20;msg:='Se alle jegernes nøyaktige posisjoner i 20 sekunder.'; end if;
 elsif roll<=45 then
  v_outcome:='advantage';level:='Fordel';choice:=1+floor(random()*10)::integer;
  case choice
   when 1 then item_key:='decoy';msg:='Du fikk Decoy i sekken.';
   when 2 then item_key:='sixth';msg:='Du fikk Sixth Sense i sekken.';
   when 3 then amount:=50;msg:='Du fikk 50 koin.';
   when 4 then item_key:='camouflage';msg:='Du fikk Camouflage i sekken.';
   when 5 then item_key:='undercover';msg:='Du fikk Undercover i sekken.';
   when 6 then item_key:='gut';msg:='Du fikk Gut Feeling i sekken.';
   when 7 then item_key:='silent';msg:='Du fikk Silent i sekken.';
   when 8 then item_key:='mirror';msg:='Du fikk Mirror i sekken.';
   when 9 then
    select array_agg(key) into choices from jsonb_each(private.shop_catalog()) where private.shop_role(key)='runner';
    item_key:=choices[1+floor(random()*array_length(choices,1))::integer];msg:='Du fikk en tilfeldig vare i sekken.';
   else kind:='hunter_warning';secs:=90;msg:='Du får varsel om jegere i nærheten i 90 sekunder.';
  end case;
 elsif roll<=90 then
  v_outcome:='disadvantage';level:='Ulempe';choice:=1+floor(random()*7)::integer;
  case choice
   when 1 then kind:='gps_exact';secs:=20;msg:='Jegerne kan se posisjonen din i 20 sekunder.';
   when 2 then kind:='gps_name';secs:=30;msg:='Navnet og posisjonen din vises i 30 sekunder.';
   when 3 then kind:='gps_trail';secs:=30;msg:='Jegerne kan se GPS-sporet ditt i 30 sekunder.';
   when 4 then kind:='shop_lock';secs:=180;msg:='Shoppen er låst i 180 sekunder.';
   when 5 then amount:=-80;msg:='Du mistet opptil 80 koin.';
   when 6 then kind:='gps_pings3';secs:=30;msg:='Jegerne får tre GPS-glimt med 10 sekunders mellomrom.';
   else kind:='bag_lock';secs:=60;msg:='Sekken er låst i 60 sekunder.';
  end case;
 else
  v_outcome:='extreme_disadvantage';level:='Ekstrem ulempe';choice:=1+floor(random()*7)::integer;
  case choice
   when 1 then kind:='gps_exact';secs:=60;msg:='Jegerne ser posisjonen din i 60 sekunder.';
   when 2 then kind:='all_exact';secs:=15;msg:='Alle løperne vises i 15 sekunder.';
   when 3 then kind:='gps_trail';secs:=60;msg:='Jegerne kan se GPS-sporet ditt i 60 sekunder.';
   when 4 then amount:=-150;msg:='Du mistet opptil 150 koin.';
   when 5 then kind:='both_lock';secs:=180;msg:='Shop og sekk er låst i 180 sekunder.';
   when 6 then kind:='gps_pings5';secs:=60;msg:='Jegerne får fem GPS-glimt over 60 sekunder.';
   else kind:='gps_name';secs:=45;msg:='Navnet og posisjonen din vises i 45 sekunder.';
  end case;
 end if;
 if item_key is not null then
  update private.funrun_shop_players set inventory=jsonb_set(inventory,array[item_key],to_jsonb(coalesce((inventory->>item_key)::integer,0)+1)) where room_id=p_room_id and user_id=auth.uid();
 end if;
 if amount is not null then
  if amount<0 then amount:=-least(-amount,private.funrun_coins(p_room_id,auth.uid())); end if;
  insert into private.funrun_coin_adjustments values(p_room_id,auth.uid(),amount) on conflict(room_id,user_id) do update set amount=private.funrun_coin_adjustments.amount+excluded.amount;
 end if;
 if kind='all_exact' then
  insert into private.funrun_package_effects(room_id,user_id,kind,until_at)
   select p_room_id,user_id,'gps_exact',now()+make_interval(secs=>secs) from public.funrun_roles where room_id=p_room_id and role='runner';
 elsif kind is not null then
  insert into private.funrun_package_effects(room_id,user_id,kind,until_at) values(p_room_id,auth.uid(),kind,now()+make_interval(secs=>secs));
 end if;
 update public.funrun_packages set claimed_at=now(),claimed_by=auth.uid(),outcome=v_outcome where id=p_package_id;
 return jsonb_build_object('level',level,'effect',msg,'outcome',v_outcome);
end; $$;

create or replace function public.funrun_shop_state(p_room_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare earned integer; spent integer; inv jsonb; result jsonb; effects jsonb; fake jsonb; role_name text;
begin
 if not private.is_member(p_room_id) or not exists(select 1 from public.funrun_rooms where id=p_room_id and phase='live') then raise exception 'Shoppen er bare tilgjengelig i en aktiv runde.'; end if;
 select role into role_name from public.funrun_roles where room_id=p_room_id and user_id=auth.uid();
 select floor(coalesce((select meters from private.funrun_round_distance where room_id=p_room_id and user_id=auth.uid()),0)/10)::integer into earned;
 select s.spent,s.inventory into spent,inv from private.funrun_shop_players s where s.room_id=p_room_id and s.user_id=auth.uid();
 select coalesce(jsonb_agg(jsonb_build_object('index',shop_index,'lat',lat,'lng',lng,'sale',sale_item) order by shop_index),'[]'::jsonb) into result from private.funrun_shops where room_id=p_room_id;
 select coalesce(jsonb_agg(jsonb_build_object('item',item,'until',until_at)),'[]'::jsonb) into effects from private.funrun_item_effects where room_id=p_room_id and user_id=auth.uid() and until_at>now() and not used and item<>'fakepackage';
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'lat',lat,'lng',lng)),'[]'::jsonb) into fake from private.funrun_item_effects where room_id=p_room_id and item='fakepackage' and until_at>now() and not used;
 return jsonb_build_object('coins',private.funrun_coins(p_room_id,auth.uid()),'inventory',coalesce(inv,'{}'::jsonb),'catalog',private.shop_catalog(),'shops',result,'effects',effects,'fakepackages',fake,'role',role_name,
 'locks',coalesce((select jsonb_agg(kind) from private.funrun_package_effects where room_id=p_room_id and user_id=auth.uid() and until_at>now()),'[]'::jsonb),'reveal_until',(select reveal_until from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid()));
end; $$;

create or replace function public.funrun_shop_buy(p_room_id uuid,p_shop_index integer,p_item text,p_quantity integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare sh private.funrun_shops%rowtype; pos public.funrun_positions%rowtype; pl private.funrun_shop_players%rowtype; price integer; earned integer; role_name text;
begin
 if p_item is null or p_quantity is null or p_quantity not between 1 and 100 or not(private.shop_catalog() ? p_item) then raise exception 'Ugyldig kjøp.'; end if;
 perform 1 from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now() for update;
 if not found or not private.is_member(p_room_id) then raise exception 'Runden er ikke aktiv.'; end if;
 if exists(select 1 from private.funrun_package_effects where room_id=p_room_id and user_id=auth.uid() and kind in ('shop_lock','both_lock') and until_at>now()) then raise exception 'Shoppen er midlertidig låst.'; end if;
 select role into role_name from public.funrun_roles where room_id=p_room_id and user_id=auth.uid();
 if role_name is null or role_name not in ('hunter','runner') or private.shop_role(p_item) not in (role_name,'both') then raise exception 'Varen passer ikke rollen din.'; end if;
 select * into sh from private.funrun_shops where room_id=p_room_id and shop_index=p_shop_index;
 if not found then raise exception 'Fant ikke shoppen.'; end if;
 select * into pos from public.funrun_positions where room_id=p_room_id and user_id=auth.uid() and updated_at>now()-interval '30 seconds';
 if not found or private.shop_distance(pos.lat,pos.lng,sh.lat,sh.lng)>10 then raise exception 'Gå inn i shop-sirkelen først.'; end if;
 price:=(private.shop_catalog()->>p_item)::integer;
 if sh.sale_item=p_item then price:=ceil(price*0.5)::integer; end if;
 insert into private.funrun_shop_players(room_id,user_id) values(p_room_id,auth.uid()) on conflict do nothing;
 select * into pl from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid() for update;
 select floor(coalesce((select meters from private.funrun_round_distance where room_id=p_room_id and user_id=auth.uid()),0)/10)::integer into earned;
 if private.funrun_coins(p_room_id,auth.uid())<price*p_quantity then raise exception 'Du har ikke nok koin.'; end if;
 update private.funrun_shop_players set spent=spent+price*p_quantity, inventory=jsonb_set(inventory,array[p_item],to_jsonb(coalesce((inventory->>p_item)::integer,0)+p_quantity)) where room_id=p_room_id and user_id=auth.uid();
 return public.funrun_shop_state(p_room_id);
end; $$;

create or replace function public.funrun_use_item(p_room_id uuid,p_item text,p_target uuid default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare pl private.funrun_shop_players%rowtype; pos public.funrun_positions%rowtype; role_name text; n integer; secs integer; chosen text; choices text[]; msg text;
begin
 perform 1 from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now() for update;
 if not found or not private.is_member(p_room_id) then raise exception 'Runden er ikke aktiv.'; end if;
 if exists(select 1 from private.funrun_package_effects where room_id=p_room_id and user_id=auth.uid() and kind in ('bag_lock','both_lock') and until_at>now()) then raise exception 'Sekken er midlertidig låst.'; end if;
 select role into role_name from public.funrun_roles where room_id=p_room_id and user_id=auth.uid();
 if role_name is null or role_name not in ('hunter','runner') or p_item is null or coalesce(private.shop_role(p_item),'') not in (role_name,'both') then raise exception 'Varen passer ikke rollen din.'; end if;
 select * into pl from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid() for update;
 n:=coalesce((pl.inventory->>p_item)::integer,0);
 if n<1 then raise exception 'Du har ikke denne varen.'; end if;
 select * into pos from public.funrun_positions where room_id=p_room_id and user_id=auth.uid() and updated_at>now()-interval '30 seconds';
 if not found then raise exception 'Vent på GPS-posisjonen din.'; end if;
 if p_item in ('gpsglimt','lastseen') and (p_target is null or not exists(select 1 from public.funrun_roles where room_id=p_room_id and user_id=p_target and role='runner')) then raise exception 'Velg en aktiv løper først.'; end if;
 update private.funrun_shop_players set inventory=jsonb_set(inventory,array[p_item],to_jsonb(n-1)) where room_id=p_room_id and user_id=auth.uid();
 chosen:=p_item;
 if p_item='mystery' then
  if random()<0.20 then return jsonb_build_object('effect','Mysteriepakken ga ingenting.','state',public.funrun_shop_state(p_room_id)); end if;
  select array_agg(key) into choices from jsonb_each(private.shop_catalog()) where key<>'mystery' and private.shop_role(key)=role_name;
  chosen:=choices[1+floor(random()*array_length(choices,1))::integer];
  update private.funrun_shop_players set inventory=jsonb_set(inventory,array[chosen],to_jsonb(coalesce((inventory->>chosen)::integer,0)+1)) where room_id=p_room_id and user_id=auth.uid();
  return jsonb_build_object('effect','Mysteriepakken ga en ny vare i sekken.','state',public.funrun_shop_state(p_room_id));
 end if;
 secs:=case when p_item in ('proximity','warning','sixth') then 60 when p_item in ('camouflage','undercover','falsetrail','silent','mirror') then 30 when p_item in ('scanner','track','nuke') then 15 when p_item in ('gpsglimt','reveal','decoy') then 10 when p_item='fakepackage' then 3600 when p_item='echo' then 7 else 5 end;
 insert into private.funrun_item_effects(room_id,user_id,item,target_id,until_at,lat,lng)
 values(p_room_id,auth.uid(),p_item,p_target,now()+make_interval(secs=>secs),pos.lat,pos.lng);
 msg:=case when p_item='fakepackage' then 'Falsk pakke er plassert på din nåværende posisjon.' else 'Varen er aktivert.' end;
 return jsonb_build_object('effect',msg,'state',public.funrun_shop_state(p_room_id));
end; $$;

create or replace function public.funrun_get_visible_positions(p_room_id uuid)
returns table(user_id uuid,lat double precision,lng double precision,updated_at timestamptz)
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.funrun_rooms%rowtype; p record; x record; h record; o public.funrun_positions%rowtype;
 normal boolean; allowed boolean; exact_pos boolean; la double precision; ln double precision; hidden boolean; disguise text; nearest uuid; dist double precision;
begin
 if not private.is_member(p_room_id) or not private.is_hunter(p_room_id) then return; end if;
 select * into r from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now();
 if not found then return; end if;
 select * into o from public.funrun_positions q where q.room_id=p_room_id and q.user_id=auth.uid() and q.updated_at>now()-interval '30 seconds';
 normal:=(r.reveal_every_minutes=0 or coalesce(r.reveal_until>now(),false)) and coalesce(r.game_options->>'positionDisplay','names')<>'area';
 select q.user_id into nearest from public.funrun_positions q join public.funrun_roles rr on rr.room_id=q.room_id and rr.user_id=q.user_id and rr.role='runner'
 where q.room_id=p_room_id and q.updated_at>now()-interval '20 seconds'
 order by private.shop_distance(o.lat,o.lng,q.lat,q.lng) nulls last limit 1;
 for p in select q.* from public.funrun_positions q join public.funrun_roles rr on rr.room_id=q.room_id and rr.user_id=q.user_id and rr.role='runner'
  where q.room_id=p_room_id and q.updated_at>now()-interval '20 seconds' loop
  allowed:=normal; exact_pos:=coalesce(r.game_options->>'positionPrecision','approx')='exact'; 
  select z.item into disguise from private.funrun_item_effects z where z.room_id=p_room_id and z.user_id=p.user_id and z.until_at>now() and not z.used
   and z.item in ('decoy','camouflage','falsetrail','silent','undercover','mirror') order by z.created_at desc limit 1;
  hidden:=false; la:=p.lat; ln:=p.lng;
  for x in select * from private.funrun_item_effects e where e.room_id=p_room_id and e.user_id=auth.uid() and e.until_at>now() and not e.used loop
   if (x.item in ('ping','radar') and p.user_id=nearest)
    or x.item in ('reveal','nuke','track')
    or (x.item='echo' and (extract(epoch from now()-x.created_at)<2 or extract(epoch from now()-x.created_at)>=5))
    or (x.item='scanner' and o.user_id is not null and private.shop_distance(o.lat,o.lng,p.lat,p.lng)<=150)
    or (x.item in ('gpsglimt','lastseen','fakepackage') and x.target_id=p.user_id) then
    allowed:=true;
    if x.item='gpsglimt' then exact_pos:=true; end if;
   end if;
  end loop;
  if exists(select 1 from private.funrun_package_effects e where e.room_id=p_room_id and e.user_id=p.user_id and e.until_at>now()
    and (e.kind in ('gps_exact','gps_name','gps_trail') or
     (e.kind='gps_pings3' and mod(floor(extract(epoch from now()-e.created_at))::integer,10)<3) or
     (e.kind='gps_pings5' and mod(floor(extract(epoch from now()-e.created_at))::integer,12)<3))) then
   allowed:=true; exact_pos:=true;
  end if;
  if not allowed then continue; end if;
  if disguise='silent' then continue; end if;
  if exists(select 1 from private.funrun_item_effects e where e.room_id=p_room_id and e.user_id=auth.uid() and e.until_at>now() and not e.used and (e.item='track' or (e.item='lastseen' and e.target_id=p.user_id))) then
   select z.lat,z.lng into h from private.funrun_position_history z where z.room_id=p_room_id and z.user_id=p.user_id and z.recorded_at<now()-interval '8 seconds' order by z.recorded_at desc limit 1;
   if found then la:=h.lat;ln:=h.lng; end if;
  end if;
  if disguise in ('decoy','camouflage','falsetrail') then la:=la+0.001; ln:=ln+0.001; exact_pos:=false; end if;
  if not exact_pos then la:=round(la::numeric,3)::double precision;ln:=round(ln::numeric,3)::double precision; end if;
  if exists(select 1 from private.funrun_item_effects e where e.room_id=p_room_id and e.user_id=auth.uid() and e.until_at>now() and not e.used and e.item='radar') then la:=round(la::numeric,3)::double precision;ln:=round(ln::numeric,3)::double precision; end if;
  user_id:=p.user_id;lat:=la;lng:=ln;updated_at:=p.updated_at;
  if not exists(select 1 from private.funrun_package_effects e where e.room_id=p_room_id and e.user_id=p.user_id and e.kind='gps_name' and e.until_at>now()) and (disguise='undercover' or coalesce(r.game_options->>'positionDisplay','names')='dots') then user_id:=md5(p.user_id::text||p_room_id::text)::uuid; end if;
  return next;
  if exists(select 1 from private.funrun_package_effects e where e.room_id=p_room_id and e.user_id=p.user_id and e.kind='gps_trail' and e.until_at>now()) then
   for h in select z.* from private.funrun_position_history z where z.room_id=p_room_id and z.user_id=p.user_id and z.recorded_at>now()-interval '60 seconds' order by z.recorded_at desc limit 8 loop
    user_id:=md5(p.user_id::text||h.recorded_at::text)::uuid;lat:=h.lat;lng:=h.lng;updated_at:=p.updated_at;return next;
   end loop;
  end if;
  if disguise='mirror' then user_id:=md5(p.user_id::text||'mirror'||p_room_id::text)::uuid;lat:=la+0.001;lng:=ln-0.001;return next; end if;
 end loop;
end; $$;

create or replace function public.funrun_confirm_tag(p_request_id uuid)
returns void
language plpgsql security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_request public.funrun_tag_requests%rowtype;
  v_mode text;
  v_runner_count integer;
begin
  select * into v_request from public.funrun_tag_requests q where q.id=p_request_id for update;
  if not found or v_request.target_id<>auth.uid() or v_request.status<>'pending' then raise exception 'Denne bekreftelsen er ikke lenger aktiv.'; end if;
  select r.mode into v_mode from public.funrun_rooms r where r.id=v_request.room_id and r.phase='live' for update;
  if not found then raise exception 'Runden er ikke aktiv.'; end if;
  if not exists(select 1 from public.funrun_roles r where r.room_id=v_request.room_id and r.user_id=v_request.hunter_id and r.role='hunter') then raise exception 'Jegeren har endret seg. Be om ny bekreftelse.'; end if;
  if not exists(select 1 from public.funrun_roles r where r.room_id=v_request.room_id and r.user_id=v_request.target_id and r.role='runner') then raise exception 'Du er ikke lenger på flukt.'; end if;
  if exists(select 1 from private.funrun_shop_players where room_id=v_request.room_id and user_id=v_request.target_id and coalesce((inventory->>'extra_life')::integer,0)>0) then
    update private.funrun_shop_players set inventory=jsonb_set(inventory,'{extra_life}',to_jsonb((inventory->>'extra_life')::integer-1)) where room_id=v_request.room_id and user_id=v_request.target_id;
    update public.funrun_tag_requests set status='handled',handled_at=now() where id=p_request_id;
    return;
  end if;
  if v_mode='tag' then
    update public.funrun_roles set role='runner' where room_id=v_request.room_id and user_id=v_request.hunter_id;
    update public.funrun_roles set role='hunter' where room_id=v_request.room_id and user_id=v_request.target_id;
  elsif v_mode in ('infection','checkpoints') then
    update public.funrun_roles set role='hunter' where room_id=v_request.room_id and user_id=v_request.target_id;
    select count(*) into v_runner_count from public.funrun_roles r where r.room_id=v_request.room_id and r.role='runner';
    if v_runner_count=0 then
      update public.funrun_rooms set phase='finished',winner='hunter' where id=v_request.room_id;
      delete from public.funrun_positions where room_id=v_request.room_id;
    end if;
  else
    update public.funrun_roles set role='out' where room_id=v_request.room_id and user_id=v_request.target_id;
    delete from public.funrun_positions where room_id=v_request.room_id and user_id=v_request.target_id;
    select count(*) into v_runner_count from public.funrun_roles r where r.room_id=v_request.room_id and r.role='runner';
    if v_runner_count=0 then
      update public.funrun_rooms set phase='finished',winner='hunter' where id=v_request.room_id;
      delete from public.funrun_positions where room_id=v_request.room_id;
    end if;
  end if;
  update public.funrun_tag_requests set status='handled',handled_at=now() where id=p_request_id;
end;
$$;


create or replace function public.funrun_package_hunter_view(p_room_id uuid)
returns table(user_id uuid,lat double precision,lng double precision,updated_at timestamptz)
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 if not private.is_member(p_room_id) or not exists(select 1 from public.funrun_rooms where id=p_room_id and phase='live' and ends_at>now())
 or not exists(select 1 from public.funrun_roles where room_id=p_room_id and user_id=auth.uid() and role='runner')
 or not exists(select 1 from private.funrun_package_effects where room_id=p_room_id and user_id=auth.uid() and kind='hunter_view' and until_at>now()) then return; end if;
 return query select p.user_id,p.lat,p.lng,p.updated_at from public.funrun_positions p join public.funrun_roles r on r.room_id=p.room_id and r.user_id=p.user_id and r.role='hunter' where p.room_id=p_room_id and p.updated_at>now()-interval '20 seconds';
end; $$;
revoke all on function public.funrun_package_hunter_view(uuid) from public,anon;
grant execute on function public.funrun_package_hunter_view(uuid) to authenticated;

revoke all on function public.funrun_claim_package(uuid,uuid) from public,anon;
grant execute on function public.funrun_claim_package(uuid,uuid) to authenticated;
