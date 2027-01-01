-- FunRun v34 package visibility and warnings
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
   allowed:=true;exact_pos:=true;disguise:=null;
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
   for h in select z.* from private.funrun_position_history z where z.room_id=p_room_id and z.user_id=p.user_id
    and z.recorded_at>greatest(now()-interval '60 seconds',(select min(e.created_at) from private.funrun_package_effects e where e.room_id=p_room_id and e.user_id=p.user_id and e.kind='gps_trail' and e.until_at>now()))
    order by z.recorded_at desc limit 8 loop
    user_id:=md5(p.user_id::text||h.recorded_at::text)::uuid;lat:=h.lat;lng:=h.lng;updated_at:=p.updated_at;return next;
   end loop;
  end if;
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
 if role_name='runner' and exists(select 1 from private.funrun_package_effects where room_id=p_room_id and user_id=auth.uid() and kind='hunter_warning' and until_at>now()) then
  if exists(select 1 from public.funrun_positions q join public.funrun_roles r on r.room_id=q.room_id and r.user_id=q.user_id
    where q.room_id=p_room_id and r.role='hunter' and q.updated_at>now()-interval '20 seconds' and private.shop_distance(own.lat,own.lng,q.lat,q.lng)<=50) then
   messages:=messages||jsonb_build_array('En jeger er innenfor 50 meter.');
  else messages:=messages||jsonb_build_array('Ingen registrert jeger innenfor 50 meter.'); end if;
 end if;
 return messages;
end; $$;