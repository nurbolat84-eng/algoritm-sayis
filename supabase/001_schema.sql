-- Алгоритм даласы: онлайн сайыс
-- Дұрыс жауаптар мен мұғалім құпиясөзі тек private схемада, оқушы браузеріне берілмейді.
create extension if not exists pgcrypto with schema extensions;
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table private.cfg(id int primary key default 1 check (id=1), teacher_hash text not null);
create table private.sess(tok_hash text primary key, exp timestamptz not null);
create table private.room(
  id bigint generated always as identity primary key,
  code text not null, status text not null default 'lobby' check (status in ('lobby','run','done')),
  title text not null default '', qs jsonb not null, secs int not null,
  idx int not null default -1, q_at timestamptz, q_end timestamptz, made timestamptz not null default now());
create unique index room_open_code on private.room(code) where status<>'done';
create index room_code on private.room(code, id desc);
create table private.player(
  id uuid primary key, room bigint not null references private.room(id) on delete cascade,
  name text not null, tok_hash text not null, seen timestamptz not null default now(), made timestamptz not null default now());
create unique index player_name on private.player(room, lower(name));
create table private.ans(
  player uuid not null references private.player(id) on delete cascade, room bigint not null references private.room(id) on delete cascade,
  idx int not null, choice int not null, ok boolean not null, pts int not null, ms int not null, primary key(player, idx));
create index ans_room on private.ans(room, idx);
alter table private.cfg enable row level security; alter table private.sess enable row level security;
alter table private.room enable row level security; alter table private.player enable row level security;
alter table private.ans enable row level security;

create function private.h(t text) returns text language sql immutable set search_path='' as
$$ select encode(extensions.digest(coalesce(t,''),'sha256'),'hex') $$;

create function private.guard(p_tok text) returns void language plpgsql set search_path='' as $$
begin
  if not exists(select 1 from private.sess where tok_hash=private.h(p_tok) and exp>clock_timestamp()) then
    raise exception 'auth' using errcode='28P01'; end if;
end $$;

-- уақыт біткенде келесі сұраққа өзі өтеді: сұрақ -> 6 секунд нәтиже -> келесі сұрақ (3 секунд дайындық)
create function private.tick(p_id bigint) returns private.room language plpgsql set search_path='' as $$
declare r private.room; t timestamptz := clock_timestamp();
begin
  select * into r from private.room where id=p_id;
  if r.status='run' and t >= r.q_end + interval '6 seconds' then
    select * into r from private.room where id=p_id for update;
    if r.status='run' and t >= r.q_end + interval '6 seconds' then
      if r.idx+1 >= jsonb_array_length(r.qs) then
        update private.room set status='done' where id=p_id returning * into r;
      else
        update private.room set idx=idx+1, q_at=t+interval '3 seconds', q_end=t+interval '3 seconds'+make_interval(secs=>secs)
          where id=p_id returning * into r;
      end if;
    end if;
  end if;
  return r;
end $$;

-- дұрыс жауап: 500 + жылдамдық үшін 500-ге дейін
-- p_skip: әлі ашық тұрған сұрақ, оның ұпайы уақыт біткенше көрінбейді
create function private.board(p_room bigint, p_skip int default -1) returns table(id uuid, name text, pts bigint, ok bigint, ms bigint, rk bigint, seen timestamptz)
language sql stable set search_path='' as $$
  select p.id, p.name, coalesce(sum(a.pts),0)::bigint, count(*) filter (where a.ok), coalesce(sum(a.ms) filter (where a.ok),0)::bigint,
    rank() over (order by coalesce(sum(a.pts),0) desc), p.seen
  from private.player p left join private.ans a on a.player=p.id and a.idx<>p_skip where p.room=p_room group by p.id $$;

create function private.base(r private.room) returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('code',r.code,'title',r.title,'n',jsonb_array_length(r.qs),'secs',r.secs,'idx',r.idx,
    'now',(extract(epoch from clock_timestamp())*1000)::bigint,'at',(extract(epoch from r.q_at)*1000)::bigint,'end',(extract(epoch from r.q_end)*1000)::bigint,
    'ph',case when r.status<>'run' then r.status when clock_timestamp()<r.q_at then 'ready' when clock_timestamp()<r.q_end+interval '700 milliseconds' then 'ask' else 'show' end) $$;

create function private.ques(r private.room, p_ph text) returns jsonb language sql stable set search_path='' as $$
  select case when p_ph='ask' then (r.qs->r.idx) - 'a' - 'w' when p_ph='show' then r.qs->r.idx end $$;

/* ---- оқушы ---- */
create function public.s_join(p_code text, p_name text, p_id uuid, p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.room; nm text := regexp_replace(trim(coalesce(p_name,'')),'\s+',' ','g'); c int;
begin
  if length(coalesce(p_tok,'')) not between 16 and 64 then raise exception 'tok' using errcode='22023'; end if;
  if char_length(nm) not between 2 and 24 then raise exception 'name' using errcode='22023'; end if;
  select * into r from private.room where code=p_code and status<>'done' order by id desc limit 1 for update;
  if not found then raise exception 'code' using errcode='P0002'; end if;
  select count(*) into c from private.player where room=r.id;
  if c>=80 then raise exception 'full' using errcode='53400'; end if;
  if exists(select 1 from private.player where room=r.id and lower(name)=lower(nm)) then raise exception 'taken' using errcode='23505'; end if;
  insert into private.player(id,room,name,tok_hash) values(p_id,r.id,nm,private.h(p_tok));
  return jsonb_build_object('ok',true,'name',nm);
end $$;

create function public.s_state(p_id uuid, p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; b jsonb; me record; a private.ans;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok);
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  if p.seen < clock_timestamp()-interval '4 seconds' then update private.player set seen=clock_timestamp() where id=p_id; end if;
  r := private.tick(p.room); b := private.base(r);
  select * into a from private.ans where player=p_id and idx=r.idx;
  b := b || jsonb_build_object('q',private.ques(r,b->>'ph'),'mine',a.choice,'name',p.name,'np',(select count(*) from private.player where room=r.id));
  if b->>'ph' in ('show','done') then
    select * into me from private.board(r.id) x where x.id=p_id;
    b := b || jsonb_build_object('gain',coalesce(a.pts,0),'okk',coalesce(a.ok,false),'pts',me.pts,'rk',me.rk,'oks',me.ok,
      'top',(select coalesce(jsonb_agg(jsonb_build_object('n',t.name,'p',t.pts,'me',t.id=p_id) order by t.rk,t.ms),'[]') from (select * from private.board(r.id) order by rk,ms limit 5) t));
  end if;
  if r.status='done' then
    b := b || jsonb_build_object('rev',(select jsonb_agg(e.q || jsonb_build_object('mine',x.choice) order by e.i)
      from jsonb_array_elements(r.qs) with ordinality e(q,i) left join private.ans x on x.player=p_id and x.idx=e.i-1));
  end if;
  return b;
end $$;

create function public.s_answer(p_id uuid, p_tok text, p_idx int, p_choice int) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; t timestamptz; el float; good boolean; np int; na int;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok);
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  select * into r from private.room where id=p.room for update;
  t := clock_timestamp();
  if r.status<>'run' or r.idx<>p_idx or t<r.q_at or t>r.q_end+interval '700 milliseconds' then return jsonb_build_object('ok',false,'why','late'); end if;
  if p_choice is null or p_choice<0 or p_choice>=jsonb_array_length(r.qs->p_idx->'o') then raise exception 'choice' using errcode='22023'; end if;
  el := greatest(0,extract(epoch from t-r.q_at)); good := (r.qs->p_idx->>'a')::int = p_choice;
  insert into private.ans(player,room,idx,choice,ok,pts,ms) values(p_id,r.id,p_idx,p_choice,good,
    case when good then 500+round(500*(1-least(1,el/r.secs)))::int else 0 end, (el*1000)::int) on conflict do nothing;
  if not found then return jsonb_build_object('ok',false,'why','twice'); end if;
  -- бәрі жауап берсе, күтпейміз
  select count(*) into np from private.player where room=r.id and seen>t-interval '15 seconds';
  select count(*) into na from private.ans where room=r.id and idx=p_idx;
  if na>=np and r.q_end>t then update private.room set q_end=t+interval '300 milliseconds' where id=r.id and q_end>t+interval '300 milliseconds'; end if;
  return jsonb_build_object('ok',true);
end $$;

/* ---- мұғалім ---- */
create function public.s_t_login(p_pw text) returns jsonb language plpgsql security definer set search_path='' as $$
declare k text := encode(extensions.gen_random_bytes(24),'hex');
begin
  if not exists(select 1 from private.cfg where teacher_hash=extensions.crypt(trim(coalesce(p_pw,'')),teacher_hash)) then
    perform pg_sleep(1); raise exception 'auth' using errcode='28P01'; end if;
  delete from private.sess where exp<now();
  insert into private.sess values(private.h(k),now()+interval '12 hours');
  return jsonb_build_object('tok',k);
end $$;

create function public.s_t_passwd(p_tok text, p_new text) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  perform private.guard(p_tok);
  if char_length(trim(coalesce(p_new,'')))<8 then raise exception 'short' using errcode='22023'; end if;
  update private.cfg set teacher_hash=extensions.crypt(trim(p_new),extensions.gen_salt('bf',10)) where id=1;
  delete from private.sess where tok_hash<>private.h(p_tok);
  return jsonb_build_object('ok',true);
end $$;

create function public.s_t_open(p_tok text, p_title text, p_qs jsonb, p_secs int) returns jsonb language plpgsql security definer set search_path='' as $$
declare c text; rid bigint; q jsonb;
begin
  perform private.guard(p_tok);
  if p_secs not between 10 and 120 or jsonb_typeof(p_qs)<>'array' or jsonb_array_length(p_qs) not between 1 and 40 or length(p_qs::text)>60000 then raise exception 'bad' using errcode='22023'; end if;
  for q in select * from jsonb_array_elements(p_qs) loop
    if jsonb_typeof(q->'o') is distinct from 'array' or jsonb_array_length(q->'o') not between 2 and 4 or (q->>'a')::int not between 0 and jsonb_array_length(q->'o')-1 or q->>'a' is null then
      raise exception 'bad' using errcode='22023'; end if;
  end loop;
  for i in 1..30 loop
    c := lpad((100000+floor(random()*900000))::int::text,6,'0');
    exit when not exists(select 1 from private.room where code=c);
  end loop;
  insert into private.room(code,title,qs,secs) values(c,left(coalesce(p_title,''),60),p_qs,p_secs) returning id into rid;
  return jsonb_build_object('id',rid,'code',c);
end $$;

create function public.s_t_state(p_tok text, p_room bigint) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.room; b jsonb;
begin
  perform private.guard(p_tok);
  r := private.tick(p_room);
  if r.id is null then raise exception 'gone' using errcode='P0002'; end if;
  b := private.base(r);
  return b || jsonb_build_object('id',r.id,'q',private.ques(r,b->>'ph'),
    'na',(select count(*) from private.ans where room=r.id and idx=r.idx),
    'dist',case when b->>'ph'='show' then (select coalesce(jsonb_object_agg(choice,c),'{}') from (select choice,count(*) c from private.ans where room=r.id and idx=r.idx group by choice) z) end,
    'list',(select coalesce(jsonb_agg(jsonb_build_object('id',t.id,'n',t.name,'p',t.pts,'ok',t.ok,'ms',t.ms,'rk',t.rk,'on',t.seen>clock_timestamp()-interval '15 seconds',
       'did',exists(select 1 from private.ans a where a.player=t.id and a.idx=r.idx),
       'g',case when b->>'ph'='show' then (select a.pts from private.ans a where a.player=t.id and a.idx=r.idx) end) order by t.rk,t.ms,t.name),'[]') from private.board(r.id, case when b->>'ph'='ask' then r.idx else -1 end) t));
end $$;

create function public.s_t_do(p_tok text, p_room bigint, p_act text, p_arg text default null) returns jsonb language plpgsql security definer set search_path='' as $$
declare t timestamptz; r private.room;
begin
  perform private.guard(p_tok);
  select * into r from private.room where id=p_room for update;
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  t := clock_timestamp();
  if p_act='start' and r.status='lobby' then
    if not exists(select 1 from private.player where room=p_room) then raise exception 'empty' using errcode='22023'; end if;
    update private.room set status='run',idx=0,q_at=t+interval '4 seconds',q_end=t+interval '4 seconds'+make_interval(secs=>r.secs) where id=p_room;
  elsif p_act='next' and r.status='run' and p_arg=r.idx::text then
    if t<r.q_at or (t>=r.q_end and t<r.q_end+interval '1700 milliseconds') then null; -- екі рет басып қою
    elsif t<r.q_end then update private.room set q_end=t where id=p_room;
    else update private.room set q_end=least(q_end,t-interval '6 seconds') where id=p_room; end if;
  elsif p_act='stop' then update private.room set status='done' where id=p_room;
  elsif p_act='kick' then delete from private.player where id=p_arg::uuid and room=p_room;
  elsif p_act='delete' then delete from private.room where id=p_room;
  end if;
  return jsonb_build_object('ok',true);
end $$;

create function public.s_t_rooms(p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  perform private.guard(p_tok);
  return (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'code',r.code,'title',r.title,'status',r.status,'made',r.made,
    'np',(select count(*) from private.player p where p.room=r.id),'win',(select b.name from private.board(r.id) b order by b.rk,b.ms limit 1)) order by r.id desc),'[]')
    from (select * from private.room order by id desc limit 30) r);
end $$;

-- соңғы кесте: әр сұрақты неше оқушы дұрыс шешті
create function public.s_t_report(p_tok text, p_room bigint) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  perform private.guard(p_tok);
  return (select coalesce(jsonb_agg(e.q || jsonb_build_object('ok',(select count(*) from private.ans a where a.room=p_room and a.idx=e.i-1 and a.ok),
    'na',(select count(*) from private.ans a where a.room=p_room and a.idx=e.i-1)) order by e.i),'[]')
    from private.room r, jsonb_array_elements(r.qs) with ordinality e(q,i) where r.id=p_room);
end $$;

revoke execute on all functions in schema private from public, anon, authenticated;
do $$ declare f record; begin
  for f in select p.oid::regprocedure s from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 's\_%' loop
    execute format('revoke execute on function %s from public, authenticated',f.s); execute format('grant execute on function %s to anon',f.s);
  end loop; end $$;
