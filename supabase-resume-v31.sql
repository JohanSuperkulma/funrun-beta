-- FunRun v31. Allow any member to advance the server clock when due.
-- The server checks the actual time and membership before changing a round.
create or replace function public.funrun_advance_round(p_room_id uuid)
returns void
language plpgsql security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_room public.funrun_rooms%rowtype;
  v_runners integer;
begin
  select * into v_room from public.funrun_rooms r where r.id=p_room_id for update;
  if not found or not private.is_member(p_room_id) or v_room.phase<>'live' or v_room.started_at>now() then return; end if;
  delete from public.funrun_positions where room_id=p_room_id and updated_at<now()-interval '20 seconds';
  if v_room.ends_at<=now() then
    select count(*) into v_runners from public.funrun_roles r where r.room_id=p_room_id and r.role='runner';
    update public.funrun_rooms set phase='finished',winner=case when v_runners=0 then 'hunter' else 'runners' end where id=p_room_id;
    delete from public.funrun_positions where room_id=p_room_id;
  elsif v_room.reveal_every_minutes>0 and v_room.next_reveal_at<=now() then
    update public.funrun_rooms set reveal_until=now()+make_interval(secs=>v_room.reveal_seconds),
      next_reveal_at=now()+make_interval(mins=>v_room.reveal_every_minutes) where id=p_room_id;
  end if;
end;
$$;
revoke all on function public.funrun_advance_round(uuid) from public,anon;
grant execute on function public.funrun_advance_round(uuid) to authenticated;
