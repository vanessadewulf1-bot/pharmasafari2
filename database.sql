create table public.safari_duos (token uuid primary key, team text not null, game integer not null check(game between 0 and 4), players text[] not null default '{}', base integer not null default 0 check(base between 0 and 1000), bonus integer not null default 0 check(bonus between 0 and 100), seconds integer not null default 0, finished boolean not null default false, unique(team,game));
alter table public.safari_duos enable row level security;
revoke all on public.safari_duos from anon, authenticated;

alter table public.safari_duos add column if not exists start_at timestamptz not null default now();

-- Atomic team cap; use a fresh staging database.
create table public.safari_windows(id uuid primary key, opened_at timestamptz not null, used boolean not null default false);
alter table public.safari_windows enable row level security;
revoke all on public.safari_windows from anon, authenticated;
create or replace function public.safari_create_team(entries jsonb, window_id uuid) returns void language plpgsql set search_path=public as $$
begin
 perform pg_advisory_xact_lock(781234);
 update safari_windows set used=true where id=window_id and not used and opened_at > clock_timestamp()-interval '40 seconds';
 if not found then raise exception 'Window expired or used'; end if;
 if (select count(distinct team) from safari_duos)>=12 then raise exception 'Team limit reached'; end if;
 insert into safari_duos(token,team,game,start_at) select token,team,game,start_at from jsonb_to_recordset(entries) as x(token uuid,team text,game integer,start_at timestamptz);
end; $$;
revoke all on function public.safari_create_team(jsonb,uuid) from public,anon,authenticated;
grant execute on function public.safari_create_team(jsonb,uuid) to service_role;

alter table public.safari_duos add column provisional boolean not null default false;
create table public.safari_reviews(token uuid primary key references safari_duos(token), result jsonb not null, status text not null default 'pending', received_at timestamptz not null default now());
alter table public.safari_reviews enable row level security;
revoke all on public.safari_reviews from anon,authenticated;
create function public.safari_queue_review(session_token uuid,result jsonb) returns void language sql set search_path=public as $$ insert into safari_reviews(token,result) values(session_token,result) on conflict(token) do nothing; $$;
create function public.safari_decide_review(session_token uuid,decision text) returns void language plpgsql set search_path=public as $$
declare r jsonb;
begin
 if decision not in ('approved','rejected') then raise exception 'Invalid decision'; end if;
 update safari_reviews set status=decision where token=session_token and status='pending' returning result into r;
 if not found then raise exception 'Review not pending'; end if;
 if decision='approved' then update safari_duos set finished=true,provisional=false,base=(r->>'base')::int,bonus=(r->>'bonus')::int,seconds=(r->>'seconds')::int where token=session_token and (not finished or provisional); end if;
end; $$;
revoke all on function public.safari_queue_review(uuid,jsonb), public.safari_decide_review(uuid,text) from public,anon,authenticated;
grant execute on function public.safari_queue_review(uuid,jsonb), public.safari_decide_review(uuid,text) to service_role;

-- V7: provisional checkpoints, automatically finalized after submission grace.
alter table public.safari_duos add column checkpoint jsonb;

create function public.safari_checkpoint(session_token uuid,result jsonb) returns void language sql set search_path=public as $$
 update safari_duos set checkpoint=result where token=session_token and not finished and clock_timestamp() between start_at and start_at+interval '210 seconds' and cardinality(players)=2;
$$;
create function public.safari_finalize_expired() returns void language sql set search_path=public as $$
 update safari_duos set finished=true,provisional=true,base=coalesce((checkpoint->>'base')::int,0),bonus=coalesce((checkpoint->>'bonus')::int,0),seconds=coalesce((checkpoint->>'seconds')::int,150) where not finished and cardinality(players)=2 and clock_timestamp()>start_at+interval '240 seconds' and not exists(select 1 from safari_reviews r where r.token=safari_duos.token and r.status='pending');
$$;
revoke all on function public.safari_checkpoint(uuid,jsonb),public.safari_finalize_expired() from public,anon,authenticated;
grant execute on function public.safari_checkpoint(uuid,jsonb),public.safari_finalize_expired() to service_role;

-- V8: atomic final submission; database clock is authoritative.
create function public.safari_submit(session_token uuid,result jsonb) returns void language plpgsql set search_path=public as $$
begin
 update safari_duos set finished=true,provisional=false,base=(result->>'base')::int,bonus=(result->>'bonus')::int,seconds=(result->>'seconds')::int where token=session_token and not finished and cardinality(players)=2 and clock_timestamp() between start_at and start_at+interval '240 seconds';
 if not found and not exists(select 1 from safari_duos where token=session_token and finished and not provisional) then
 perform safari_queue_review(session_token,result);
 end if;
end; $$;
revoke all on function public.safari_submit(uuid,jsonb) from public,anon,authenticated;
grant execute on function public.safari_submit(uuid,jsonb) to service_role;

create or replace function public.safari_join(team_name text,game_id integer,player_names text[],session_token uuid,started timestamptz) returns boolean language plpgsql set search_path=public as $$ begin perform pg_advisory_xact_lock(781234); if exists(select 1 from safari_duos where team=team_name and game=game_id) then return false; end if; if not exists(select 1 from safari_duos where team=team_name) and (select count(distinct team) from safari_duos)>=12 then return false; end if; insert into safari_duos(token,team,game,players,start_at) values(session_token,team_name,game_id,player_names,started); return true; end; $$; revoke all on function public.safari_join(text,integer,text[],uuid,timestamptz) from public,anon,authenticated; grant execute on function public.safari_join(text,integer,text[],uuid,timestamptz) to service_role;
