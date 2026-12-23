-- 1-кезең: мұғалімнің өз тесттері, жеке қарқын, үй тапсырмасы
create table private.test(id bigint generated always as identity primary key, title text not null, qs jsonb not null, upd timestamptz not null default now());
alter table private.test enable row level security;
alter table private.room add column mode text not null default 'live' check (mode in ('live','self','home')),
  add column due timestamptz, add column show boolean not null default true;
alter table private.player add column at timestamptz; -- жеке қарқында: ашық тұрған сұрақтың басталған уақыты
create index ans_player on private.ans(player);

-- әр оқушыға бөлек, бірақ тұрақты араластыру
create function private.perm(p_seed text, n int) returns int[] language sql immutable set search_path='' as $$
  select array_agg(i order by md5(p_seed||':'||i)) from generate_series(0,n-1) i $$;
-- «x» белгісі бар сұрақтың нұсқалары араласпайды (мысалы, «барлығы дұрыс»)
create function private.oper(p_player uuid, p_idx int, q jsonb) returns int[] language sql immutable set search_path='' as $$
  select case when q ? 'x' then array(select generate_series(0,jsonb_array_length(q->'o')-1)) else private.perm(p_player||'o'||p_idx, jsonb_array_length(q->'o')) end $$;

create function private.okqs(p_qs jsonb) returns boolean language plpgsql immutable set search_path='' as $$
declare q jsonb;
begin
  if jsonb_typeof(p_qs) is distinct from 'array' or length(p_qs::text)>200000 then return false; end if;
  if jsonb_array_length(p_qs) not between 1 and 60 then return false; end if;
  for q in select * from jsonb_array_elements(p_qs) loop
    if jsonb_typeof(q->'o') is distinct from 'array' or jsonb_typeof(q->'a') is distinct from 'number' or coalesce(q->>'q','')='' then return false; end if;
    if jsonb_array_length(q->'o') not between 2 and 5 or (q->>'a')::numeric not in (0,1,2,3,4) or (q->>'a')::int>=jsonb_array_length(q->'o') then return false; end if;
  end loop;
  return true;
end $$;

create or replace function private.tick(p_id bigint) returns private.room language plpgsql set search_path='' as $$
declare r private.room; t timestamptz := clock_timestamp();
begin
  select * into r from private.room where id=p_id;
  if r.mode<>'live' then
    if r.status<>'done' and r.due<=t then update private.room set status='done' where id=p_id returning * into r; end if;
    return r;
  end if;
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

create or replace function private.base(r private.room) returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('code',r.code,'title',r.title,'n',jsonb_array_length(r.qs),'secs',r.secs,'idx',r.idx,'mode',r.mode,'show',r.show,
    'due',(extract(epoch from r.due)*1000)::bigint,
    'now',(extract(epoch from clock_timestamp())*1000)::bigint,'at',(extract(epoch from r.q_at)*1000)::bigint,'end',(extract(epoch from r.q_end)*1000)::bigint,
    'ph',case when r.status<>'run' then r.status when r.mode<>'live' then 'run' when clock_timestamp()<r.q_at then 'ready' when clock_timestamp()<r.q_end+interval '700 milliseconds' then 'ask' else 'show' end) $$;

-- оқушының өз қарқынындағы күйі: gate (дайын), ask (сұрақ ашық), fin (бәрін бітірді), done (мұғалім жапты)
create function private.selfst(p_id uuid, r private.room, b jsonb) returns jsonb language plpgsql set search_path='' as $$
declare p private.player; n int := jsonb_array_length(r.qs); pos int; oi int; q jsonb; pm int[]; late boolean := false; me record;
begin
  select * into p from private.player where id=p_id for update;
  select count(*) into pos from private.ans where player=p_id;
  oi := (private.perm(p_id||'q',n))[pos+1];
  if r.status='run' and p.at is not null and r.secs>0 and clock_timestamp()>p.at+make_interval(secs=>r.secs)+interval '700 milliseconds' then
    insert into private.ans(player,room,idx,choice,ok,pts,ms) values(p_id,r.id,oi,-1,false,0,r.secs*1000) on conflict do nothing;
    update private.player set at=null where id=p_id; p.at := null; late := true; pos := pos+1;
  end if;
  b := b || jsonb_build_object('idx',pos,'name',p.name,'late',late,'np',(select count(*) from private.player where room=r.id));
  if r.status='done' or pos>=n then
    select * into me from private.board(r.id) x where x.id=p_id;
    b := b || jsonb_build_object('ph',case when r.status='done' then 'done' else 'fin' end,'pts',me.pts,'oks',me.ok);
    if r.mode='self' then
      b := b || jsonb_build_object('rk',me.rk,'top',(select coalesce(jsonb_agg(jsonb_build_object('n',t.name,'p',t.pts,'me',t.id=p_id) order by t.rk,t.ms),'[]') from (select * from private.board(r.id) order by rk,ms limit 5) t));
    end if;
    if r.status='done' or r.show then
      b := b || jsonb_build_object('rev',(select jsonb_agg(e.q || jsonb_build_object('mine',x.choice) order by e.i)
        from jsonb_array_elements(r.qs) with ordinality e(q,i) left join private.ans x on x.player=p_id and x.idx=e.i-1));
    end if;
    return b;
  end if;
  if p.at is null then return b || '{"ph":"gate"}'; end if;
  q := r.qs->oi; pm := private.oper(p_id,oi,q);
  return b || jsonb_build_object('ph','ask','at',(extract(epoch from p.at)*1000)::bigint,
    'end',case when r.secs>0 then (extract(epoch from p.at)*1000)::bigint+r.secs*1000 end,
    'q',(q-'a'-'w') || jsonb_build_object('o',(select jsonb_agg(q->'o'->k order by z) from unnest(pm) with ordinality u(k,z))));
end $$;

create or replace function public.s_state(p_id uuid, p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; b jsonb; me record; a private.ans;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok);
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  if p.seen < clock_timestamp()-interval '4 seconds' then update private.player set seen=clock_timestamp() where id=p_id; end if;
  r := private.tick(p.room); b := private.base(r);
  if r.mode<>'live' and r.status<>'lobby' then return private.selfst(p_id,r,b); end if;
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

-- жеке қарқын: келесі сұрақты ашу
create function public.s_next(p_id uuid, p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; k int;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok) for update;
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  r := private.tick(p.room);
  select count(*) into k from private.ans where player=p_id;
  if r.mode<>'live' and r.status='run' and p.at is null and k<jsonb_array_length(r.qs) then update private.player set at=clock_timestamp() where id=p_id; end if;
  return public.s_state(p_id,p_tok);
end $$;

create or replace function public.s_answer(p_id uuid, p_tok text, p_idx int, p_choice int) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; t timestamptz; el float; good boolean; np int; na int; oi int; q jsonb; pm int[]; pp int;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok);
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  select * into r from private.room where id=p.room;
  if r.mode<>'live' then
    select * into p from private.player where id=p_id for update;
    r := private.tick(p.room); t := clock_timestamp();
    select count(*) into na from private.ans where player=p_id;
    if na>p_idx then return jsonb_build_object('ok',false,'why','twice'); end if;
    if r.status<>'run' or na<>p_idx or p.at is null or (r.secs>0 and t>p.at+make_interval(secs=>r.secs)+interval '700 milliseconds') then return jsonb_build_object('ok',false,'why','late'); end if;
    oi := (private.perm(p_id||'q',jsonb_array_length(r.qs)))[p_idx+1]; q := r.qs->oi; pm := private.oper(p_id,oi,q);
    if p_choice is null or p_choice<0 or p_choice>=array_length(pm,1) then raise exception 'choice' using errcode='22023'; end if;
    good := (q->>'a')::int = pm[p_choice+1]; el := greatest(0,extract(epoch from t-p.at));
    pp := case when not good then 0 when r.secs>0 and r.mode='self' then 500+round(500*(1-least(1,el/r.secs)))::int else 1000 end;
    insert into private.ans(player,room,idx,choice,ok,pts,ms) values(p_id,r.id,oi,pm[p_choice+1],good,pp,least(el*1000,2000000000)::int);
    update private.player set at=null, seen=t where id=p_id;
    if not r.show then return jsonb_build_object('ok',true); end if;
    return jsonb_build_object('ok',true,'right',good,'gain',pp,'a',array_position(pm,(q->>'a')::int)-1,'w',q->>'w','pts',(select sum(x.pts) from private.ans x where x.player=p_id));
  end if;
  select * into r from private.room where id=p.room for update;
  t := clock_timestamp();
  if r.status<>'run' or r.idx<>p_idx or t<r.q_at or t>r.q_end+interval '700 milliseconds' then return jsonb_build_object('ok',false,'why','late'); end if;
  if p_choice is null or p_choice<0 or p_choice>=jsonb_array_length(r.qs->p_idx->'o') then raise exception 'choice' using errcode='22023'; end if;
  el := greatest(0,extract(epoch from t-r.q_at)); good := (r.qs->p_idx->>'a')::int = p_choice;
  insert into private.ans(player,room,idx,choice,ok,pts,ms) values(p_id,r.id,p_idx,p_choice,good,
    case when good then 500+round(500*(1-least(1,el/r.secs)))::int else 0 end, (el*1000)::int) on conflict do nothing;
  if not found then return jsonb_build_object('ok',false,'why','twice'); end if;
  select count(*) into np from private.player where room=r.id and seen>t-interval '15 seconds';
  select count(*) into na from private.ans where room=r.id and idx=p_idx;
  if na>=np and r.q_end>t then update private.room set q_end=t+interval '300 milliseconds' where id=r.id and q_end>t+interval '300 milliseconds'; end if;
  return jsonb_build_object('ok',true);
end $$;

create or replace function public.s_join(p_code text, p_name text, p_id uuid, p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.room; nm text := regexp_replace(trim(coalesce(p_name,'')),'\s+',' ','g'); c int;
begin
  if length(coalesce(p_tok,'')) not between 16 and 64 then raise exception 'tok' using errcode='22023'; end if;
  if char_length(nm) not between 2 and 24 then raise exception 'name' using errcode='22023'; end if;
  select * into r from private.room where code=p_code and status<>'done' order by id desc limit 1 for update;
  if found then r := private.tick(r.id); end if;
  if r.id is null or r.status='done' then raise exception 'code' using errcode='P0002'; end if;
  select count(*) into c from private.player where room=r.id;
  if c>=(case when r.mode='home' then 200 else 80 end) then raise exception 'full' using errcode='53400'; end if;
  if exists(select 1 from private.player where room=r.id and lower(name)=lower(nm)) then raise exception 'taken' using errcode='23505'; end if;
  insert into private.player(id,room,name,tok_hash) values(p_id,r.id,nm,private.h(p_tok));
  return jsonb_build_object('ok',true,'name',nm,'title',r.title);
end $$;

drop function public.s_t_open(text,text,jsonb,int);
create function public.s_t_open(p_tok text, p_title text, p_qs jsonb, p_secs int, p_mode text default 'live', p_due timestamptz default null, p_show boolean default true) returns jsonb
language plpgsql security definer set search_path='' as $$
declare c text; rid bigint;
begin
  perform private.guard(p_tok);
  if p_mode not in ('live','self','home') or not private.okqs(p_qs) or p_secs is null or not (p_secs between 10 and 300 or (p_secs=0 and p_mode<>'live')) then raise exception 'bad' using errcode='22023'; end if;
  if p_mode='home' and (p_due is null or p_due<clock_timestamp()+interval '1 minute' or p_due>clock_timestamp()+interval '90 days') then raise exception 'due' using errcode='22023'; end if;
  for i in 1..30 loop
    c := lpad((100000+floor(random()*900000))::int::text,6,'0');
    exit when not exists(select 1 from private.room where code=c);
  end loop;
  insert into private.room(code,title,qs,secs,mode,due,show,status) values(c,left(coalesce(p_title,''),60),p_qs,p_secs,p_mode,
    case when p_mode='home' then p_due end,coalesce(p_show,true),case when p_mode='home' then 'run' else 'lobby' end) returning id into rid;
  return jsonb_build_object('id',rid,'code',c);
end $$;

create or replace function public.s_t_state(p_tok text, p_room bigint) returns jsonb language plpgsql security definer set search_path='' as $$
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
       'c',(select count(*) from private.ans a where a.player=t.id),
       'did',exists(select 1 from private.ans a where a.player=t.id and a.idx=r.idx),
       'g',case when b->>'ph'='show' then (select a.pts from private.ans a where a.player=t.id and a.idx=r.idx) end) order by t.rk,t.ms,t.name),'[]') from private.board(r.id, case when b->>'ph'='ask' then r.idx else -1 end) t));
end $$;

create or replace function public.s_t_do(p_tok text, p_room bigint, p_act text, p_arg text default null) returns jsonb language plpgsql security definer set search_path='' as $$
declare t timestamptz; r private.room;
begin
  perform private.guard(p_tok);
  select * into r from private.room where id=p_room for update;
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  t := clock_timestamp();
  if p_act='start' and r.status='lobby' then
    if not exists(select 1 from private.player where room=p_room) then raise exception 'empty' using errcode='22023'; end if;
    if r.mode='live' then update private.room set status='run',idx=0,q_at=t+interval '4 seconds',q_end=t+interval '4 seconds'+make_interval(secs=>r.secs) where id=p_room;
    else update private.room set status='run' where id=p_room; end if;
  elsif p_act='next' and r.mode='live' and r.status='run' and p_arg=r.idx::text then
    if t<r.q_at or (t>=r.q_end and t<r.q_end+interval '1700 milliseconds') then null; -- екі рет басып қою
    elsif t<r.q_end then update private.room set q_end=t where id=p_room;
    else update private.room set q_end=least(q_end,t-interval '6 seconds') where id=p_room; end if;
  elsif p_act='stop' then update private.room set status='done' where id=p_room;
  elsif p_act='kick' then delete from private.player where id=p_arg::uuid and room=p_room;
  elsif p_act='delete' then delete from private.room where id=p_room;
  end if;
  return jsonb_build_object('ok',true);
end $$;

create or replace function public.s_t_rooms(p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  perform private.guard(p_tok);
  perform private.tick(id) from private.room where status<>'done' and due<=clock_timestamp();
  return (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'code',r.code,'title',r.title,'status',r.status,'made',r.made,'mode',r.mode,'due',r.due,
    'np',(select count(*) from private.player p where p.room=r.id),'win',(select b.name from private.board(r.id) b order by b.rk,b.ms limit 1)) order by r.id desc),'[]')
    from (select * from private.room order by id desc limit 40) r);
end $$;

/* ---- тесттер қоры ---- */
create function public.s_t_tests(p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  perform private.guard(p_tok);
  return (select coalesce(jsonb_agg(jsonb_build_object('id',id,'title',title,'n',jsonb_array_length(qs),'upd',upd) order by upd desc),'[]') from private.test);
end $$;
create function public.s_t_test(p_tok text, p_id bigint) returns jsonb language plpgsql security definer set search_path='' as $$
declare j jsonb;
begin
  perform private.guard(p_tok);
  select jsonb_build_object('id',id,'title',title,'qs',qs) into j from private.test where id=p_id;
  if j is null then raise exception 'gone' using errcode='P0002'; end if; return j;
end $$;
create function public.s_t_test_save(p_tok text, p_id bigint, p_title text, p_qs jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare k bigint; ti text := left(trim(coalesce(p_title,'')),60);
begin
  perform private.guard(p_tok);
  if ti='' or not private.okqs(p_qs) then raise exception 'bad' using errcode='22023'; end if;
  if p_id is null then insert into private.test(title,qs) values(ti,p_qs) returning id into k;
  else update private.test set title=ti,qs=p_qs,upd=now() where id=p_id returning id into k;
    if k is null then raise exception 'gone' using errcode='P0002'; end if; end if;
  return jsonb_build_object('id',k);
end $$;
create function public.s_t_test_del(p_tok text, p_id bigint) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  perform private.guard(p_tok); delete from private.test where id=p_id; return jsonb_build_object('ok',true);
end $$;

revoke execute on all functions in schema private from public, anon, authenticated;
do $$ declare f record; begin
  for f in select p.oid::regprocedure s from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 's\_%' loop
    execute format('revoke execute on function %s from public, authenticated',f.s); execute format('grant execute on function %s to anon',f.s);
  end loop; end $$;
