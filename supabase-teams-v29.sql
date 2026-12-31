-- FunRun v29. Run once after the existing FunRun updates.
create table if not exists private.funrun_team_choices (
 room_id uuid not null, user_id uuid not null, role text not null check(role in ('hunter','runner')),
 primary key(room_id,user_id),
 foreign key(room_id,user_id) references public.funrun_members(room_id,user_id) on delete cascade
);
alter table private.funrun_team_choices enable row level security;
revoke all on private.funrun_team_choices from public,anon,authenticated;

create or replace function public.funrun_set_team_mode(p_room_id uuid,p_mode text,p_count integer)
returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 if p_mode is null or p_mode not in ('random','manual') or p_count is null or p_count not between 1 and 99 then raise exception 'Ugyldig lagoppsett.'; end if;
 update public.funrun_rooms set game_options=jsonb_set(jsonb_set(coalesce(game_options,'{}'::jsonb),'{teamMode}',to_jsonb(p_mode)),'{hunterCount}',to_jsonb(p_count))
 where id=p_room_id and host_id=auth.uid() and phase='lobby';
 if not found then raise exception 'Bare verten kan endre lagoppsettet i lobbyen.'; end if;
end; $$;
revoke all on function public.funrun_set_team_mode(uuid,text,integer) from public,anon;
grant execute on function public.funrun_set_team_mode(uuid,text,integer) to authenticated;

create or replace function public.funrun_team_choices(p_room_id uuid)
returns table(user_id uuid,role text)
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 if not private.is_member(p_room_id) then raise exception 'Du er ikke i lobbyen.'; end if;
 return query select c.user_id,c.role from private.funrun_team_choices c where c.room_id=p_room_id;
end; $$;

create or replace function public.funrun_choose_team(p_room_id uuid,p_user_id uuid,p_role text)
returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.funrun_rooms%rowtype;
begin
 select * into r from public.funrun_rooms where id=p_room_id for update;
 if not found or r.phase<>'lobby' or not private.is_member(p_room_id) or coalesce(r.game_options->>'teamMode','random')<>'manual' then raise exception 'Manuelt lagvalg er ikke aktivt.'; end if;
 if auth.uid()<>r.host_id and auth.uid()<>p_user_id then raise exception 'Du kan bare velge ditt eget lag.'; end if;
 if not exists(select 1 from public.funrun_members where room_id=p_room_id and user_id=p_user_id) then raise exception 'Spilleren er ikke i lobbyen.'; end if;
 if p_role is null or p_role not in ('hunter','runner','none') then raise exception 'Ugyldig lag.'; end if;
 if p_role='none' then delete from private.funrun_team_choices where room_id=p_room_id and user_id=p_user_id;
 else insert into private.funrun_team_choices values(p_room_id,p_user_id,p_role)
 on conflict(room_id,user_id) do update set role=excluded.role; end if;
end; $$;
revoke all on function public.funrun_team_choices(uuid),public.funrun_choose_team(uuid,uuid,text) from public,anon;
grant execute on function public.funrun_team_choices(uuid),public.funrun_choose_team(uuid,uuid,text) to authenticated;
create or replace function public.funrun_start_round(p_room_id uuid)
returns void
language plpgsql security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_room public.funrun_rooms%rowtype;
  v_count integer;
  v_hunter uuid;
  v_hunters integer;
  v_mode text;
  v_start timestamptz;
  v_now timestamptz := now();
begin
  select * into v_room from public.funrun_rooms r where r.id = p_room_id for update;
  if not found or v_room.host_id <> auth.uid() or v_room.phase <> 'lobby' then
    raise exception 'Bare verten kan starte lobbyen.';
  end if;
  select count(*) into v_count from public.funrun_members m where m.room_id = p_room_id;
  if v_count < 2 then raise exception 'Minst to spillere må være med.'; end if;
  if jsonb_array_length(coalesce(v_room.game_options->'zone','[]'::jsonb)) < 3 then
    raise exception 'Tegn et spilleområde med minst tre punkter først.';
  end if;
  if v_room.mode = 'checkpoints'
    and jsonb_array_length(coalesce(v_room.game_options->'checkpoints','[]'::jsonb))
      < least(10,greatest(1,coalesce((v_room.game_options->>'checkpointCount')::integer,3))) then
    raise exception 'Plasser alle kontrollpunktene før start.';
  end if;
  v_mode:=coalesce(v_room.game_options->>'teamMode','random');
  delete from public.funrun_roles where room_id=p_room_id;
  if v_mode='manual' then
    if (select count(*) from private.funrun_team_choices c join public.funrun_members m on m.room_id=c.room_id and m.user_id=c.user_id where c.room_id=p_room_id)<>v_count
      or not exists(select 1 from private.funrun_team_choices where room_id=p_room_id and role='hunter')
      or not exists(select 1 from private.funrun_team_choices where room_id=p_room_id and role='runner') then
      raise exception 'Velg lag for alle. Det må være minst én jeger og én som gjemmer seg.';
    end if;
    insert into public.funrun_roles(room_id,user_id,role)
    select m.room_id,m.user_id,c.role from public.funrun_members m join private.funrun_team_choices c using(room_id,user_id) where m.room_id=p_room_id;
  else
    begin v_hunters:=coalesce((v_room.game_options->>'hunterCount')::integer,1);
    exception when others then raise exception 'Ugyldig antall jegere.'; end;
    if v_hunters<1 or v_hunters>=v_count then raise exception 'Velg minst én jeger og én som gjemmer seg.'; end if;
    insert into public.funrun_roles(room_id,user_id,role)
    select p_room_id,draw.user_id,case when draw.n<=v_hunters then 'hunter' else 'runner' end
    from (select m.user_id,row_number() over(order by random()) n from public.funrun_members m where m.room_id=p_room_id) draw;
  end if;
  delete from public.funrun_positions where room_id = p_room_id;
  delete from public.funrun_checkpoint_visits where room_id = p_room_id;
  update public.funrun_packages set claimed_at=null,claimed_by=null,outcome=null where room_id=p_room_id;
  v_start := v_now + make_interval(secs => v_room.headstart_seconds);
  update public.funrun_rooms r set phase='live',started_at=v_start,
    ends_at=v_start+make_interval(mins=>r.duration_minutes),
    reveal_until=case when r.reveal_every_minutes=0 then null else v_start+make_interval(secs=>r.reveal_seconds) end,
    next_reveal_at=case when r.reveal_every_minutes=0 then null else v_start+make_interval(mins=>r.reveal_every_minutes) end,
    winner=null where r.id=p_room_id;
end;
$$;

revoke all on function public.funrun_start_round(uuid) from public,anon;
grant execute on function public.funrun_start_round(uuid) to authenticated;
