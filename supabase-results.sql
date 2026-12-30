-- Run once in Supabase SQL Editor after supabase-upgrade.sql.
-- Adds round distance totals, results and a host-controlled return to the lobby.
create table if not exists private.funrun_round_distance (
  room_id uuid not null,
  user_id uuid not null,
  meters double precision not null default 0 check (meters >= 0),
  primary key (room_id,user_id),
  foreign key (room_id,user_id) references public.funrun_members(room_id,user_id) on delete cascade
);
revoke all on private.funrun_round_distance from public, anon, authenticated;

create or replace function private.track_round_distance()
returns trigger language plpgsql security definer
set search_path = pg_catalog, public, private, pg_temp as $$
declare
  d double precision;
  dt double precision;
begin
  if not exists(select 1 from public.funrun_rooms where id=new.room_id and phase='live') then return new; end if;
  if tg_op='UPDATE' then
    dt := extract(epoch from (new.updated_at-old.updated_at));
    d := 12742000 * asin(sqrt(least(1.0, greatest(0.0,
      power(sin(radians(new.lat-old.lat)/2),2)
      + cos(radians(new.lat)) * cos(radians(old.lat)) * power(sin(radians(new.lng-old.lng)/2),2)
    ))));
    if dt>0 and dt<=30 and d<=dt*12 then
      insert into private.funrun_round_distance(room_id,user_id,meters) values(new.room_id,new.user_id,d)
      on conflict(room_id,user_id) do update set meters=private.funrun_round_distance.meters+excluded.meters;
    end if;
  end if;
  return new;
end;
$$;
revoke all on function private.track_round_distance() from public, anon, authenticated;
drop trigger if exists funrun_track_round_distance on public.funrun_positions;
create trigger funrun_track_round_distance after insert or update on public.funrun_positions
for each row execute function private.track_round_distance();

create or replace function public.funrun_round_results(p_room_id uuid)
returns table(user_id uuid,display_name text,tags bigint,caught bigint,packages bigint,checkpoints bigint,meters double precision,points bigint)
language plpgsql stable security definer
set search_path = pg_catalog, public, private, pg_temp as $$
begin
  if not private.is_member(p_room_id) or not exists(select 1 from public.funrun_rooms where id=p_room_id and phase='finished') then
    raise exception 'Resultatene er ikke tilgjengelige.';
  end if;
  return query
  with stats as (
    select m.user_id,m.display_name,
      (select count(*) from public.funrun_tag_requests t where t.room_id=p_room_id and t.hunter_id=m.user_id and t.status='handled') as tags,
      (select count(*) from public.funrun_tag_requests t where t.room_id=p_room_id and t.target_id=m.user_id and t.status='handled') as caught,
      (select count(*) from public.funrun_packages p where p.room_id=p_room_id and p.claimed_by=m.user_id) as packages,
      (select count(*) from public.funrun_checkpoint_visits c where c.room_id=p_room_id and c.user_id=m.user_id) as checkpoints,
      coalesce(d.meters,0) as meters
    from public.funrun_members m left join private.funrun_round_distance d on d.room_id=m.room_id and d.user_id=m.user_id
    where m.room_id=p_room_id
  )
  select s.user_id,s.display_name,s.tags,s.caught,s.packages,s.checkpoints,s.meters,
    (s.tags*100+s.checkpoints*100+s.packages*25)::bigint
  from stats s order by (s.tags*100+s.checkpoints*100+s.packages*25) desc,s.meters desc,s.display_name;
end;
$$;

create or replace function public.funrun_return_to_lobby(p_room_id uuid)
returns void language plpgsql security definer
set search_path = pg_catalog, public, private, pg_temp as $$
begin
  perform 1 from public.funrun_rooms where id=p_room_id and host_id=auth.uid() and phase='finished' for update;
  if not found then raise exception 'Bare verten kan starte en ny lobby etter runden.'; end if;
  update public.funrun_rooms set phase='lobby',winner=null,started_at=null,ends_at=null,reveal_until=null,next_reveal_at=null where id=p_room_id;
  delete from public.funrun_positions where room_id=p_room_id;
  delete from public.funrun_tag_requests where room_id=p_room_id;
  delete from public.funrun_roles where room_id=p_room_id;
  delete from public.funrun_checkpoint_visits where room_id=p_room_id;
  update public.funrun_packages set claimed_at=null,claimed_by=null,outcome=null where room_id=p_room_id;
  delete from private.funrun_round_distance where room_id=p_room_id;
end;
$$;
revoke all on function public.funrun_round_results(uuid) from public, anon;
revoke all on function public.funrun_return_to_lobby(uuid) from public, anon;
grant execute on function public.funrun_round_results(uuid) to authenticated;
grant execute on function public.funrun_return_to_lobby(uuid) to authenticated;
