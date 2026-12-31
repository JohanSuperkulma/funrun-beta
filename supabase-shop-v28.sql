-- FunRun shop v28. Run once after the shop and empty-shop updates.
create or replace function private.shop_catalog() returns jsonb language sql immutable
set search_path=pg_catalog as $$ select '{"ping":60,"proximity":100,"pulse":100,"track":125,"lastseen":125,"echo":125,"scanner":175,"heatmap":175,"radar":175,"gpsglimt":250,"reveal":250,"nuke":250,"fakepackage":125,"warning":60,"sixth":100,"gut":100,"decoy":125,"undercover":125,"camouflage":175,"falsetrail":175,"silent":175,"mirror":250,"mystery":80}'::jsonb; $$;
revoke all on function private.shop_catalog() from public,anon,authenticated;
create table if not exists private.funrun_item_effects (
 id bigint generated always as identity primary key,
 room_id uuid not null references public.funrun_rooms(id) on delete cascade,
 user_id uuid not null, item text not null, target_id uuid,
 until_at timestamptz not null, created_at timestamptz not null default now(),
 lat double precision, lng double precision, used boolean not null default false
);
alter table private.funrun_item_effects enable row level security;
revoke all on private.funrun_item_effects from public,anon,authenticated;
create index if not exists funrun_effect_room_idx on private.funrun_item_effects(room_id,user_id,until_at);
create table if not exists private.funrun_position_history (
 room_id uuid not null references public.funrun_rooms(id) on delete cascade,
 user_id uuid not null, lat double precision not null, lng double precision not null,
 recorded_at timestamptz not null default now()
);
alter table private.funrun_position_history enable row level security;
revoke all on private.funrun_position_history from public,anon,authenticated;
create index if not exists funrun_history_room_idx on private.funrun_position_history(room_id,user_id,recorded_at);
create or replace function private.record_shop_position() returns trigger
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 if not exists(select 1 from private.funrun_position_history h where h.room_id=new.room_id and h.user_id=new.user_id and h.recorded_at>now()-interval '8 seconds') then
  insert into private.funrun_position_history(room_id,user_id,lat,lng) values(new.room_id,new.user_id,new.lat,new.lng);
 end if;
 delete from private.funrun_position_history where room_id=new.room_id and recorded_at<now()-interval '3 minutes';
 return new;
end; $$;
revoke all on function private.record_shop_position() from public,anon,authenticated;
drop trigger if exists funrun_record_shop_position on public.funrun_positions;
create trigger funrun_record_shop_position after insert or update on public.funrun_positions for each row execute function private.record_shop_position();
create or replace function private.shop_role(p_item text) returns text language sql immutable set search_path=pg_catalog as $$
 select case when p_item in ('ping','proximity','pulse','track','lastseen','echo','scanner','heatmap','radar','gpsglimt','reveal','nuke','fakepackage') then 'hunter'
 when p_item in ('warning','sixth','gut','decoy','undercover','camouflage','falsetrail','silent','mirror') then 'runner'
 when p_item='mystery' then 'both' else null end;
$$;
revoke all on function private.shop_role(text) from public,anon,authenticated;
create or replace function private.shop_distance(a double precision,b double precision,c double precision,d double precision)
returns double precision language sql immutable set search_path=pg_catalog as $$
 select 12742000 * asin(sqrt(least(1.0, greatest(0.0,
   power(sin(radians(c-a)/2),2) + cos(radians(a)) * cos(radians(c)) * power(sin(radians(d-b)/2),2)
 ))));
$$;
revoke all on function private.shop_distance(double precision,double precision,double precision,double precision) from public,anon,authenticated;
create or replace function private.init_funrun_shops() returns trigger
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare p jsonb; i integer:=0; la double precision; ln double precision; choices text[]; role_name text;
begin
 if new.phase='live' and old.phase='lobby' then
  delete from private.funrun_shops where room_id=new.id;
  delete from private.funrun_shop_players where room_id=new.id;
  delete from private.funrun_item_effects where room_id=new.id;
  delete from private.funrun_position_history where room_id=new.id;
  if coalesce((new.game_options->>'shopEnabled')::boolean,false) then
   if coalesce(jsonb_typeof(new.game_options->'shops'),'null')<>'array' or jsonb_array_length(new.game_options->'shops') not between 1 and 4 then
    raise exception 'Plasser 1–4 shopper på kartet før start.';
   end if;
   select array_agg(key) into choices from jsonb_each(private.shop_catalog());
   for p in select value from jsonb_array_elements(new.game_options->'shops') loop
    la:=(p->>'lat')::double precision; ln:=(p->>'lng')::double precision;
    if la is null or ln is null or la not between -90 and 90 or ln not between -180 and 180 or not private.point_inside_zone(la,ln,new.game_options->'zone') then raise exception 'Shoppen må ligge i spilleområdet.'; end if;
    insert into private.funrun_shops values(new.id,i,la,ln,choices[1+floor(random()*array_length(choices,1))::integer],'{}'::jsonb);
    i:=i+1;
   end loop;
  end if;
 end if;
 return new;
end; $$;
revoke all on function private.init_funrun_shops() from public,anon,authenticated;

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
 return jsonb_build_object('coins',greatest(0,earned-coalesce(spent,0)),'inventory',coalesce(inv,'{}'::jsonb),'catalog',private.shop_catalog(),'shops',result,'effects',effects,'fakepackages',fake,'role',role_name,
 'reveal_until',(select reveal_until from private.funrun_shop_players where room_id=p_room_id and user_id=auth.uid()));
end; $$;
create or replace function public.funrun_shop_buy(p_room_id uuid,p_shop_index integer,p_item text,p_quantity integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare sh private.funrun_shops%rowtype; pos public.funrun_positions%rowtype; pl private.funrun_shop_players%rowtype; price integer; earned integer; role_name text;
begin
 if p_item is null or p_quantity is null or p_quantity not between 1 and 100 or not(private.shop_catalog() ? p_item) then raise exception 'Ugyldig kjøp.'; end if;
 perform 1 from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now() for update;
 if not found or not private.is_member(p_room_id) then raise exception 'Runden er ikke aktiv.'; end if;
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
 if earned-pl.spent<price*p_quantity then raise exception 'Du har ikke nok koin.'; end if;
 update private.funrun_shop_players set spent=spent+price*p_quantity, inventory=jsonb_set(inventory,array[p_item],to_jsonb(coalesce((inventory->>p_item)::integer,0)+p_quantity)) where room_id=p_room_id and user_id=auth.uid();
 return public.funrun_shop_state(p_room_id);
end; $$;
create or replace function public.funrun_use_item(p_room_id uuid,p_item text,p_target uuid default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare pl private.funrun_shop_players%rowtype; pos public.funrun_positions%rowtype; role_name text; n integer; secs integer; chosen text; choices text[]; msg text;
begin
 perform 1 from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now() for update;
 if not found or not private.is_member(p_room_id) then raise exception 'Runden er ikke aktiv.'; end if;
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
  if disguise='undercover' or coalesce(r.game_options->>'positionDisplay','names')='dots' then user_id:=md5(p.user_id::text||p_room_id::text)::uuid; end if;
  return next;
  if disguise='mirror' then user_id:=md5(p.user_id::text||'mirror'||p_room_id::text)::uuid;lat:=la+0.001;lng:=ln-0.001;return next; end if;
 end loop;
end; $$;
create or replace function public.funrun_shop_insight(p_room_id uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare role_name text; own public.funrun_positions%rowtype; p record; e record; messages jsonb:='[]'; d double precision; nearest double precision; dx double precision; dy double precision; cnt integer; msg text;
begin
 if not private.is_member(p_room_id) then return messages; end if;
 select role into role_name from public.funrun_roles where room_id=p_room_id and user_id=auth.uid();
 select * into own from public.funrun_positions where room_id=p_room_id and user_id=auth.uid() and updated_at>now()-interval '30 seconds';
 if own.user_id is null then return messages; end if;
 for e in select item from private.funrun_item_effects where room_id=p_room_id and user_id=auth.uid() and until_at>now() and not used loop
  nearest:=null;cnt:=0;dx:=0;dy:=0;
  for p in select q.lat,q.lng from public.funrun_positions q join public.funrun_roles r on r.room_id=q.room_id and r.user_id=q.user_id
   where q.room_id=p_room_id and q.user_id<>auth.uid() and q.updated_at>now()-interval '20 seconds' and r.role=case when role_name='hunter' then 'runner' else 'hunter' end loop
   d:=private.shop_distance(own.lat,own.lng,p.lat,p.lng);
   if nearest is null or d<nearest then nearest:=d;dx:=p.lng-own.lng;dy:=p.lat-own.lat;end if;
   if d<=150 then cnt:=cnt+1;end if;
  end loop;
  msg:=case when e.item in ('proximity','warning','sixth','pulse') then case when nearest<=50 then 'Noen er innenfor 50 meter.' else 'Ingen registrert innenfor 50 meter.' end
   when e.item='gut' then case when nearest is null then 'Ingen jegerposisjon tilgjengelig.' when abs(dx)>abs(dy) then case when dx>0 then 'Jegeren er østover.' else 'Jegeren er vestover.' end else case when dy>0 then 'Jegeren er nordover.' else 'Jegeren er sørover.' end end
   when e.item='heatmap' then 'Antall løpere innen 150 meter: '||cnt
   else null end;
  if msg is not null then messages:=messages||jsonb_build_array(msg);end if;
 end loop;
 return messages;
end; $$;
create or replace function public.funrun_open_fake_package(p_room_id uuid,p_id bigint) returns text
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare f private.funrun_item_effects%rowtype; p public.funrun_positions%rowtype;
begin
 if not private.is_member(p_room_id) or not exists(select 1 from public.funrun_rooms where id=p_room_id and phase='live' and started_at<=now() and ends_at>now())
 or not exists(select 1 from public.funrun_roles where room_id=p_room_id and user_id=auth.uid() and role='runner') then raise exception 'Pakken kan ikke åpnes nå.'; end if;
 select * into f from private.funrun_item_effects where id=p_id and room_id=p_room_id and item='fakepackage' and not used and until_at>now() for update;
 if not found then raise exception 'Pakken finnes ikke lenger.'; end if;
 select * into p from public.funrun_positions where room_id=p_room_id and user_id=auth.uid() and updated_at>now()-interval '20 seconds';
 if not found or private.shop_distance(p.lat,p.lng,f.lat,f.lng)>5 then raise exception 'Du er for langt unna pakken.'; end if;
 update private.funrun_item_effects set used=true where id=p_id;
 insert into private.funrun_item_effects(room_id,user_id,item,target_id,until_at) values(p_room_id,f.user_id,'fakepackage',auth.uid(),now()+interval '5 seconds');
 return 'Pakken var falsk! Jegeren får et kort posisjonsglimt.';
end; $$;
revoke all on function public.funrun_get_visible_positions(uuid),public.funrun_open_fake_package(uuid,bigint),public.funrun_use_item(uuid,text,uuid) from public,anon;
grant execute on function public.funrun_get_visible_positions(uuid),public.funrun_open_fake_package(uuid,bigint),public.funrun_use_item(uuid,text,uuid) to authenticated;

revoke all on function public.funrun_shop_insight(uuid) from public,anon;
grant execute on function public.funrun_shop_insight(uuid) to authenticated;
