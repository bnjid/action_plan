-- MISSION 30 · Supabase setup
-- Paste this entire file into Supabase > SQL Editor > New query, then click Run.
create extension if not exists pgcrypto;

create table if not exists public.m30_rooms (
  id uuid primary key default gen_random_uuid(),
  room_code text not null unique,
  status text not null default 'lobby' check (status in ('lobby','playing','finished')),
  current_question integer not null default 0,
  paused boolean not null default false,
  scores jsonb not null default '{"A":0,"B":0}'::jsonb,
  created_at timestamptz not null default now()
);

alter table public.m30_rooms drop column if exists judge_pin_hash;

create table if not exists public.m30_judge_secrets (
  room_id uuid primary key references public.m30_rooms(id) on delete cascade,
  pin_hash text not null
);

create table if not exists public.m30_players (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.m30_rooms(id) on delete cascade,
  display_name text not null,
  team text not null check (team in ('A','B')),
  turn_order integer not null,
  online boolean not null default true,
  joined_at timestamptz not null default now(),
  unique(room_id, display_name),
  unique(room_id, team, turn_order)
);

create table if not exists public.m30_question_keys (
  question_index integer primary key check (question_index between 0 and 29),
  correct_answer text not null
);
insert into public.m30_question_keys(question_index,correct_answer) values
(0,'15'),
(1,'9'),
(2,'2'),
(3,'24'),
(4,'9'),
(5,'1'),
(6,'15'),
(7,'20'),
(8,'2'),
(9,'11'),
(10,'65'),
(11,'55'),
(12,'1'),
(13,'72'),
(14,'12'),
(15,'2'),
(16,'54'),
(17,'80'),
(18,'1'),
(19,'58'),
(20,'400'),
(21,'355'),
(22,'2'),
(23,'360'),
(24,'80'),
(25,'1'),
(26,'377'),
(27,'450'),
(28,'1'),
(29,'255')
on conflict(question_index) do update set correct_answer=excluded.correct_answer;

create table if not exists public.m30_answers (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.m30_rooms(id) on delete cascade,
  player_id uuid not null references public.m30_players(id) on delete cascade,
  question_index integer not null,
  answer text not null,
  is_correct boolean not null,
  points integer not null default 0,
  created_at timestamptz not null default now(),
  unique(room_id, player_id, question_index)
);

alter table public.m30_rooms enable row level security;
alter table public.m30_judge_secrets enable row level security;
alter table public.m30_players enable row level security;
alter table public.m30_answers enable row level security;
alter table public.m30_question_keys enable row level security;

drop policy if exists "room realtime read" on public.m30_rooms;
create policy "room realtime read" on public.m30_rooms for select to anon, authenticated using (true);
drop policy if exists "players realtime read" on public.m30_players;
create policy "players realtime read" on public.m30_players for select to anon, authenticated using (true);
drop policy if exists "answers realtime read" on public.m30_answers;
create policy "answers realtime read" on public.m30_answers for select to anon, authenticated using (true);

create or replace function public.m30_create_room()
returns jsonb language plpgsql security definer set search_path=public, extensions as $function$
declare v_code text; v_id uuid;
begin
 loop
   v_code := upper(substr(encode(gen_random_bytes(5),'hex'),1,6));
   exit when not exists(select 1 from m30_rooms where room_code=v_code);
 end loop;
 insert into m30_rooms(room_code) values(v_code) returning id into v_id;
 return jsonb_build_object('room_id',v_id,'room_code',v_code);
end $function$;

create or replace function public.m30_join_room(p_room_code text,p_name text,p_team text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_room m30_rooms%rowtype; v_player uuid; v_count int;
begin
 select * into v_room from m30_rooms where room_code=upper(trim(p_room_code)) and status='lobby' for update;
 if not found then raise exception 'Room tidak ditemukan atau permainan sudah dimulai'; end if;
 if p_team not in ('A','B') then raise exception 'Tim tidak valid'; end if;
 if length(trim(coalesce(p_name,'')))<2 or length(trim(p_name))>24 then raise exception 'Nama harus 2-24 karakter'; end if;
 if exists(select 1 from m30_players where room_id=v_room.id and lower(display_name)=lower(trim(p_name))) then raise exception 'Nama sudah digunakan di room ini'; end if;
 select count(*) into v_count from m30_players where room_id=v_room.id and team=p_team;
 if v_count>=10 then raise exception 'Tim sudah penuh (maksimal 10 pemain)'; end if;
 insert into m30_players(room_id,display_name,team,turn_order) values(v_room.id,trim(p_name),p_team,v_count+1) returning id into v_player;
 return jsonb_build_object('player_id',v_player,'room_id',v_room.id,'team',p_team,'turn_order',v_count+1);
end $$;

create or replace function public.m30_join_game(p_name text,p_team text)
returns jsonb language plpgsql security definer set search_path=public as $function$
declare v_room m30_rooms%rowtype; v_player m30_players%rowtype; v_count int;
begin
 if p_team not in ('A','B') then raise exception 'Pilihan tim tidak valid'; end if;
 if length(trim(coalesce(p_name,'')))<2 or length(trim(p_name))>24 then raise exception 'Nama harus 2-24 karakter'; end if;
 insert into m30_rooms(room_code) values('ARENA30') on conflict(room_code) do nothing;
 select * into v_room from m30_rooms where room_code='ARENA30' for update;
 if v_room.status='finished' then
   delete from m30_answers where room_id=v_room.id;
   delete from m30_players where room_id=v_room.id;
   update m30_rooms set status='lobby',current_question=0,paused=false,scores='{"A":0,"B":0}'::jsonb where id=v_room.id returning * into v_room;
 end if;
 -- Allow a participant to reconnect with the same name and team, including after refresh.
 select * into v_player from m30_players
 where room_id=v_room.id and lower(display_name)=lower(trim(p_name)) and team=p_team;
 if found then
   return jsonb_build_object('player_id',v_player.id,'room_id',v_room.id,'room_code',v_room.room_code,'team',v_player.team,'turn_order',v_player.turn_order,'reconnected',true);
 end if;
 if v_room.status<>'lobby' then raise exception 'Permainan sudah dimulai. Peserta baru tidak dapat bergabung sampai sesi selesai.'; end if;
 if exists(select 1 from m30_players where room_id=v_room.id and lower(display_name)=lower(trim(p_name))) then
   raise exception 'Nama ini sudah terdaftar pada tim lain. Pilih tim yang sama seperti saat pertama bergabung.';
 end if;
 select count(*) into v_count from m30_players where room_id=v_room.id and team=p_team;
 if v_count>=10 then raise exception 'Tim sudah penuh (maksimal 10 pemain).'; end if;
 insert into m30_players(room_id,display_name,team,turn_order) values(v_room.id,trim(p_name),p_team,v_count+1) returning id into v_player.id;
 return jsonb_build_object('player_id',v_player.id,'room_id',v_room.id,'room_code',v_room.room_code,'team',p_team,'turn_order',v_count+1,'reconnected',false);
end $function$;
grant execute on function public.m30_join_game(text,text) to anon, authenticated;

create or replace function public.m30_start_game(p_room_code text)
returns jsonb language plpgsql security definer set search_path=public as $function$
declare v_room m30_rooms%rowtype; v_a int; v_b int;
begin
 select * into v_room from m30_rooms where room_code=upper(trim(p_room_code)) for update;
 if not found or v_room.status<>'lobby' then raise exception 'Room tidak tersedia untuk dimulai'; end if;
 select count(*) into v_a from m30_players where room_id=v_room.id and team='A';
 select count(*) into v_b from m30_players where room_id=v_room.id and team='B';
 if v_a=0 or v_b=0 then raise exception 'Kedua tim harus memiliki anggota'; end if;
 if v_a<>v_b then raise exception 'Jumlah anggota kedua tim harus sama sebelum mulai'; end if;
 update m30_rooms set status='playing',current_question=0,paused=false where id=v_room.id;
 return jsonb_build_object('ok',true);
end $function$;

create or replace function public.m30_judge_action(p_room_code text,p_pin text,p_action text,p_payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path=public, extensions as $$
declare v_room m30_rooms%rowtype; v_newscore jsonb;
begin
 select * into v_room from m30_rooms where room_code=upper(trim(p_room_code)) for update;
 if not found or not exists(select 1 from m30_judge_secrets where room_id=v_room.id and pin_hash=encode(digest(p_pin,'sha256'),'hex')) then raise exception 'Room/PIN juri tidak valid'; end if;
 if p_action='start' then
   if (select count(*) from m30_players where room_id=v_room.id and team='A')=0 or
      (select count(*) from m30_players where room_id=v_room.id and team='B')=0 then raise exception 'Kedua tim harus memiliki anggota'; end if;
   if (select count(*) from m30_players where room_id=v_room.id and team='A')<>(select count(*) from m30_players where room_id=v_room.id and team='B') then raise exception 'Jumlah anggota kedua tim harus sama'; end if;
   update m30_rooms set status='playing',current_question=0,paused=false where id=v_room.id;
 elsif p_action='pause' then update m30_rooms set paused=true where id=v_room.id;
 elsif p_action='resume' then update m30_rooms set paused=false where id=v_room.id;
 elsif p_action='next' then
   update m30_rooms set current_question=least(current_question+1,29),paused=false where id=v_room.id;
 elsif p_action='finish' then update m30_rooms set status='finished',paused=true where id=v_room.id;
 elsif p_action='score' then
   if p_payload->>'team' not in ('A','B') then raise exception 'Tim tidak valid'; end if;
   v_newscore:=jsonb_set(v_room.scores,array[p_payload->>'team'],to_jsonb(greatest(0,coalesce((v_room.scores->>(p_payload->>'team'))::int,0)+(p_payload->>'delta')::int)));
   update m30_rooms set scores=v_newscore where id=v_room.id;
 else raise exception 'Aksi juri tidak dikenal'; end if;
 return jsonb_build_object('ok',true);
end $$;

drop function if exists public.m30_submit_answer(text,uuid,integer,text,boolean);

create or replace function public.m30_submit_answer(p_room_code text,p_player_id uuid,p_question_index integer,p_answer text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_room m30_rooms%rowtype; v_player m30_players%rowtype; v_pts int:=0; v_next jsonb; v_expected text; v_is_correct boolean; v_team_count int; v_expected_order int; v_expected_team text;
begin
 select * into v_room from m30_rooms where room_code=upper(trim(p_room_code)) for update;
 if not found or v_room.status<>'playing' then raise exception 'Permainan belum aktif'; end if;
 if v_room.paused then raise exception 'Jawaban sedang dikunci juri'; end if;
 if p_question_index<>v_room.current_question then raise exception 'Soal sudah berganti'; end if;
 select * into v_player from m30_players where id=p_player_id and room_id=v_room.id;
 if not found then raise exception 'Peserta tidak valid'; end if;
 v_expected_team := case when (p_question_index % 2)=0 then 'A' else 'B' end;
 select count(*) into v_team_count from m30_players where room_id=v_room.id and team=v_expected_team;
 if v_team_count=0 then raise exception 'Anggota tim belum tersedia'; end if;
 v_expected_order := ((p_question_index / 2) % v_team_count)+1;
 if v_player.team<>v_expected_team or v_player.turn_order<>v_expected_order then raise exception 'Belum giliran peserta ini'; end if;
 if exists(select 1 from m30_answers where room_id=v_room.id and player_id=p_player_id and question_index=p_question_index) then raise exception 'Jawaban sudah dikirim'; end if;
 select correct_answer into v_expected from m30_question_keys where question_index=p_question_index;
 v_is_correct := trim(p_answer)=v_expected;
 if v_is_correct then v_pts:=10; end if;
 insert into m30_answers(room_id,player_id,question_index,answer,is_correct,points) values(v_room.id,p_player_id,p_question_index,left(p_answer,200),v_is_correct,v_pts);
 v_next:=v_room.scores;
 if v_pts>0 then
   v_next:=jsonb_set(v_room.scores,array[v_player.team],to_jsonb(coalesce((v_room.scores->>v_player.team)::int,0)+v_pts));
 end if;
 if p_question_index=29 then
   update m30_rooms set scores=v_next,status='finished',paused=true where id=v_room.id;
 else
   update m30_rooms set scores=v_next,current_question=current_question+1 where id=v_room.id;
 end if;
 return jsonb_build_object('ok',true,'correct',v_is_correct,'points',v_pts,'finished',p_question_index=29);
end $$;

grant execute on function public.m30_create_room() to anon, authenticated;
grant execute on function public.m30_start_game(text) to anon, authenticated;
grant execute on function public.m30_join_room(text,text,text) to anon, authenticated;
grant execute on function public.m30_submit_answer(text,uuid,integer,text) to anon, authenticated;
grant execute on function public.m30_join_room(text,text,text) to anon, authenticated;

do $$ begin
 alter publication supabase_realtime add table public.m30_rooms;
exception when duplicate_object then null;
when undefined_object then null;
end $$;
do $$ begin
 alter publication supabase_realtime add table public.m30_players;
exception when duplicate_object then null;
when undefined_object then null;
end $$;
do $$ begin
 alter publication supabase_realtime add table public.m30_answers;
exception when duplicate_object then null;
when undefined_object then null;
end $$;
