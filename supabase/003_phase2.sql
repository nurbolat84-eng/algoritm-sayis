-- 2-кезең: көмек күштері, серия, қатені түзету, командалар, кейіпкер
alter table private.room add column fun boolean not null default false, add column teams int not null default 0 check (teams between 0 and 4), add column redo boolean not null default false;
alter table private.player add column av int not null default 0, add column team int not null default 0, add column pw jsonb not null default '{}';
alter table private.ans add column st int not null default 0, add column bon int not null default 0, add column fix boolean;

create or replace function private.base(r private.room) returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('code',r.code,'title',r.title,'n',jsonb_array_length(r.qs),'secs',r.secs,'idx',r.idx,'mode',r.mode,'show',r.show,'fun',r.fun,'nt',r.teams,'redo',r.redo,
    'due',(extract(epoch from r.due)*1000)::bigint,
    'now',(extract(epoch from clock_timestamp())*1000)::bigint,'at',(extract(epoch from r.q_at)*1000)::bigint,'end',(extract(epoch from r.q_end)*1000)::bigint,
    'ph',case when r.status<>'run' then r.status when r.mode<>'live' then 'run' when clock_timestamp()<r.q_at then 'ready' when clock_timestamp()<r.q_end+interval '700 milliseconds' then 'ask' else 'show' end) $$;

-- 50/50: дұрысы мен бір қатесі қалады, қалғаны алынады
create function private.cut(p_player uuid, p_idx int, q jsonb) returns int[] language sql immutable set search_path='' as $$
  select coalesce(array_agg(i),'{}') from (select i from generate_series(0,jsonb_array_length(q->'o')-1) i where i<>(q->>'a')::int order by md5(p_player||'c'||p_idx||':'||i) offset 1) z $$;

-- команда ұпайы: кемінде бір жауап берген мүшелерінің орташа ұпайы
create function private.tms(r private.room, p_skip int default -1) returns jsonb language sql stable set search_path='' as $$
  select case when r.teams>0 then (select jsonb_agg(jsonb_build_object('t',z.t,'n',z.n,'p',z.p) order by z.p desc,z.t) from (
    select t, count(p.id) n, coalesce(round(avg(b.pts) filter (where exists(select 1 from private.ans a where a.player=p.id and a.idx<>p_skip))),0) p
    from generate_series(1,r.teams) t left join private.player p on p.room=r.id and p.team=t left join private.board(r.id,p_skip) b on b.id=p.id group by t) z) end $$;

create function private.tops(r private.room, p_me uuid) returns jsonb language sql stable set search_path='' as $$
  select coalesce(jsonb_agg(jsonb_build_object('n',t.name,'p',t.pts,'me',t.id=p_me,'av',p.av,'t',p.team) order by t.rk,t.ms),'[]')
  from (select * from private.board(r.id) order by rk,ms limit 5) t join private.player p on p.id=t.id $$;

-- жеке қарқындағы кезекті сұрақ; бәрі біткен соң, рұқсат болса, қате кеткендері
create function private.cur(p_player uuid, r private.room, out pos int, out oi int, out rd boolean, out lft int) language plpgsql stable set search_path='' as $$
declare n int := jsonb_array_length(r.qs); pm int[]; na int; nf int;
begin
  pm := private.perm(p_player||'q',n); rd := false; lft := 0;
  select count(*), count(fix) into na,nf from private.ans where player=p_player;
  pos := na+nf;
  if r.redo and r.show then select count(*) into lft from private.ans where player=p_player and not ok and fix is null; end if;
  if na<n then oi := pm[na+1];
  elsif lft>0 then rd := true; select a.idx into oi from private.ans a where a.player=p_player and not a.ok and a.fix is null order by array_position(pm,a.idx) limit 1; end if;
end $$;

create or replace function private.selfst(p_id uuid, r private.room, b jsonb) returns jsonb language plpgsql set search_path='' as $$
declare p private.player; n int := jsonb_array_length(r.qs); c record; q jsonb; pm int[]; late boolean := false; me record;
begin
  select * into p from private.player where id=p_id for update;
  c := private.cur(p_id,r);
  if r.status='run' and p.at is not null and r.secs>0 and clock_timestamp()>p.at+make_interval(secs=>r.secs)+interval '700 milliseconds' then
    if c.rd then update private.ans set fix=false where player=p_id and idx=c.oi;
    elsif c.oi is not null then insert into private.ans(player,room,idx,choice,ok,pts,ms) values(p_id,r.id,c.oi,-1,false,0,r.secs*1000) on conflict do nothing; end if;
    update private.player set at=null where id=p_id; p.at := null; late := true; c := private.cur(p_id,r);
  end if;
  b := b || jsonb_build_object('idx',c.pos,'name',p.name,'late',late,'av',p.av,'team',p.team,'rd',c.rd,'lft',c.lft,'used',(select coalesce(jsonb_agg(k),'[]') from jsonb_object_keys(p.pw) k),
    'np',(select count(*) from private.player where room=r.id));
  if r.fun and c.pos between 1 and n then b := b || jsonb_build_object('st',(select st from private.ans where player=p_id and idx=(private.perm(p_id||'q',n))[c.pos])); end if;
  if r.status='done' or c.oi is null then
    select * into me from private.board(r.id) x where x.id=p_id;
    b := b || jsonb_build_object('ph',case when r.status='done' then 'done' else 'fin' end,'pts',me.pts,'oks',me.ok,'fx',(select count(*) from private.ans where player=p_id and fix));
    if r.mode='self' then b := b || jsonb_build_object('rk',me.rk,'top',private.tops(r,p_id),'tms',private.tms(r)); end if;
    if r.status='done' or r.show then
      b := b || jsonb_build_object('rev',(select jsonb_agg(e.q || jsonb_build_object('mine',x.choice) order by e.i)
        from jsonb_array_elements(r.qs) with ordinality e(q,i) left join private.ans x on x.player=p_id and x.idx=e.i-1));
    end if;
    return b;
  end if;
  if p.at is null then return b || '{"ph":"gate"}'; end if;
  q := r.qs->c.oi; pm := private.oper(p_id,c.oi+case when c.rd then 1000 else 0 end,q);
  if not c.rd and p.pw->'half'=to_jsonb(c.oi) then b := b || jsonb_build_object('cut',(select jsonb_agg(array_position(pm,k)-1) from unnest(private.cut(p_id,c.oi,q)) k)); end if;
  return b || jsonb_build_object('ph','ask','at',(extract(epoch from p.at)*1000)::bigint,
    'end',case when r.secs>0 then (extract(epoch from p.at)*1000)::bigint+r.secs*1000 end,
    'act',(select coalesce(jsonb_agg(k),'[]') from jsonb_each(p.pw) e(k,v) where not c.rd and v=to_jsonb(c.oi)),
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
  b := b || jsonb_build_object('q',private.ques(r,b->>'ph'),'mine',a.choice,'name',p.name,'av',p.av,'team',p.team,'used',(select coalesce(jsonb_agg(k),'[]') from jsonb_object_keys(p.pw) k),
    'np',(select count(*) from private.player where room=r.id));
  if b->>'ph'='ask' then
    b := b || jsonb_build_object('act',(select coalesce(jsonb_agg(k),'[]') from jsonb_each(p.pw) e(k,v) where v=to_jsonb(r.idx)));
    if p.pw->'half'=to_jsonb(r.idx) then b := b || jsonb_build_object('cut',to_jsonb(private.cut(p_id,r.idx,r.qs->r.idx))); end if;
  end if;
  if b->>'ph' in ('show','done') then
    select * into me from private.board(r.id) x where x.id=p_id;
    b := b || jsonb_build_object('gain',coalesce(a.pts,0),'okk',coalesce(a.ok,false),'pts',me.pts,'rk',me.rk,'oks',me.ok,'st',coalesce(a.st,0),'bon',coalesce(a.bon,0),'dbl',coalesce(p.pw->'dbl'=to_jsonb(r.idx),false),
      'top',private.tops(r,p_id),'tms',private.tms(r));
  end if;
  if r.status='done' then
    b := b || jsonb_build_object('rev',(select jsonb_agg(e.q || jsonb_build_object('mine',x.choice) order by e.i)
      from jsonb_array_elements(r.qs) with ordinality e(q,i) left join private.ans x on x.player=p_id and x.idx=e.i-1));
  end if;
  return b;
end $$;

create or replace function public.s_next(p_id uuid, p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; c record;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok) for update;
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  r := private.tick(p.room);
  if r.mode<>'live' and r.status='run' and p.at is null then
    c := private.cur(p_id,r);
    if c.oi is not null then update private.player set at=clock_timestamp() where id=p_id; end if;
  end if;
  return public.s_state(p_id,p_tok);
end $$;

-- қатені түзетуден бас тарту
create function public.s_skip(p_id uuid, p_tok text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; c record;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok) for update;
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  r := private.tick(p.room); c := private.cur(p_id,r);
  if r.mode<>'live' and r.status='run' and c.rd then
    update private.ans set fix=false where player=p_id and not ok and fix is null; update private.player set at=null where id=p_id;
  end if;
  return public.s_state(p_id,p_tok);
end $$;

create function public.s_avatar(p_id uuid, p_tok text, p_av int) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if p_av is null or p_av<0 or p_av>47 or p_av%10>7 then raise exception 'bad' using errcode='22023'; end if;
  update private.player set av=p_av where id=p_id and tok_hash=private.h(p_tok);
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  return jsonb_build_object('ok',true);
end $$;

-- көмек күші: әрқайсысы сайыста бір рет, жауап бергенге дейін
create function public.s_power(p_id uuid, p_tok text, p_idx int, p_k text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; c record; k int; q jsonb; ct jsonb; pm int[]; t timestamptz;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok) for update;
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  r := private.tick(p.room); t := clock_timestamp();
  if not r.fun or p_k is null or p_k not in ('half','dbl','shield') then raise exception 'bad' using errcode='22023'; end if;
  if r.status<>'run' then return '{"ok":false,"why":"late"}'; end if;
  if r.mode='live' then
    if r.idx<>p_idx or t<r.q_at or t>r.q_end or exists(select 1 from private.ans where player=p_id and idx=r.idx) then return '{"ok":false,"why":"late"}'; end if;
    k := r.idx;
  else
    c := private.cur(p_id,r);
    if c.rd or c.oi is null or c.pos<>p_idx or p.at is null or (r.secs>0 and t>p.at+make_interval(secs=>r.secs)) then return '{"ok":false,"why":"late"}'; end if;
    k := c.oi;
  end if;
  q := r.qs->k;
  if p_k='half' and jsonb_array_length(q->'o')<3 then return '{"ok":false,"why":"few"}'; end if;
  if p.pw ? p_k and p.pw->p_k<>to_jsonb(k) then return '{"ok":false,"why":"used"}'; end if;
  update private.player set pw=pw||jsonb_build_object(p_k,k) where id=p_id;
  if p_k='half' then
    if r.mode='live' then ct := to_jsonb(private.cut(p_id,k,q));
    else pm := private.oper(p_id,k,q); select jsonb_agg(array_position(pm,x)-1) into ct from unnest(private.cut(p_id,k,q)) x; end if;
  end if;
  return jsonb_build_object('ok',true,'cut',ct);
end $$;

create or replace function public.s_answer(p_id uuid, p_tok text, p_idx int, p_choice int) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; t timestamptz; el float; good boolean; np int; na int; c record; q jsonb; pm int[]; pp int; pst int := 0; nst int := 0; bo int := 0;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok) for update;
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  select * into r from private.room where id=p.room;
  if r.mode<>'live' then
    r := private.tick(p.room); t := clock_timestamp(); c := private.cur(p_id,r);
    if c.pos>p_idx then return jsonb_build_object('ok',false,'why','twice'); end if;
    if r.status<>'run' or c.pos<>p_idx or c.oi is null or p.at is null or (r.secs>0 and t>p.at+make_interval(secs=>r.secs)+interval '700 milliseconds') then return jsonb_build_object('ok',false,'why','late'); end if;
    q := r.qs->c.oi; pm := private.oper(p_id,c.oi+case when c.rd then 1000 else 0 end,q);
    if p_choice is null or p_choice<0 or p_choice>=array_length(pm,1) then raise exception 'choice' using errcode='22023'; end if;
    good := (q->>'a')::int = pm[p_choice+1]; el := greatest(0,extract(epoch from t-p.at));
    if c.rd then
      pp := case when good then 300 else 0 end;
      update private.ans set fix=good, pts=pts+pp where player=p_id and idx=c.oi;
    else
      pp := case when not good then 0 when r.secs>0 and r.mode='self' then 500+round(500*(1-least(1,el/r.secs)))::int else 1000 end;
      if r.fun then
        if p_idx>0 then select st into pst from private.ans where player=p_id and idx=(private.perm(p_id||'q',jsonb_array_length(r.qs)))[p_idx]; end if;
        nst := case when good then coalesce(pst,0)+1 when p.pw->'shield'=to_jsonb(c.oi) then coalesce(pst,0) else 0 end;
        if good then bo := 100*least(4,nst-1); pp := pp*case when p.pw->'dbl'=to_jsonb(c.oi) then 2 else 1 end+bo; end if;
      end if;
      insert into private.ans(player,room,idx,choice,ok,pts,ms,st,bon) values(p_id,r.id,c.oi,pm[p_choice+1],good,pp,least(el*1000,2000000000)::int,nst,bo);
    end if;
    update private.player set at=null, seen=t where id=p_id;
    if not r.show then return jsonb_build_object('ok',true); end if;
    return jsonb_build_object('ok',true,'right',good,'gain',pp,'bon',bo,'st',nst,'rd',c.rd,'lft',(private.cur(p_id,r)).lft,'dbl',good and coalesce(p.pw->'dbl'=to_jsonb(c.oi),false) and not c.rd,
      'a',array_position(pm,(q->>'a')::int)-1,'w',q->>'w','pts',(select sum(x.pts) from private.ans x where x.player=p_id));
  end if;
  select * into r from private.room where id=p.room for update;
  t := clock_timestamp();
  if r.status<>'run' or r.idx<>p_idx or t<r.q_at or t>r.q_end+interval '700 milliseconds' then return jsonb_build_object('ok',false,'why','late'); end if;
  if p_choice is null or p_choice<0 or p_choice>=jsonb_array_length(r.qs->p_idx->'o') then raise exception 'choice' using errcode='22023'; end if;
  el := greatest(0,extract(epoch from t-r.q_at)); good := (r.qs->p_idx->>'a')::int = p_choice;
  pp := case when good then 500+round(500*(1-least(1,el/r.secs)))::int else 0 end;
  if r.fun then
    select st into pst from private.ans where player=p_id and idx=p_idx-1;
    nst := case when good then coalesce(pst,0)+1 when p.pw->'shield'=to_jsonb(p_idx) then coalesce(pst,0) else 0 end;
    if good then bo := 100*least(4,nst-1); pp := pp*case when p.pw->'dbl'=to_jsonb(p_idx) then 2 else 1 end+bo; end if;
  end if;
  insert into private.ans(player,room,idx,choice,ok,pts,ms,st,bon) values(p_id,r.id,p_idx,p_choice,good,pp,(el*1000)::int,nst,bo) on conflict do nothing;
  if not found then return jsonb_build_object('ok',false,'why','twice'); end if;
  select count(*) into np from private.player where room=r.id and seen>t-interval '15 seconds';
  select count(*) into na from private.ans where room=r.id and idx=p_idx;
  if na>=np and r.q_end>t then update private.room set q_end=t+interval '300 milliseconds' where id=r.id and q_end>t+interval '300 milliseconds'; end if;
  return jsonb_build_object('ok',true);
end $$;

drop function public.s_join(text,text,uuid,text);
create function public.s_join(p_code text, p_name text, p_id uuid, p_tok text, p_av int default 0) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.room; nm text := regexp_replace(trim(coalesce(p_name,'')),'\s+',' ','g'); c int; tm int := 0;
begin
  if length(coalesce(p_tok,'')) not between 16 and 64 then raise exception 'tok' using errcode='22023'; end if;
  if char_length(nm) not between 2 and 24 then raise exception 'name' using errcode='22023'; end if;
  select * into r from private.room where code=p_code and status<>'done' order by id desc limit 1 for update;
  if found then r := private.tick(r.id); end if;
  if r.id is null or r.status='done' then raise exception 'code' using errcode='P0002'; end if;
  select count(*) into c from private.player where room=r.id;
  if c>=(case when r.mode='home' then 200 else 80 end) then raise exception 'full' using errcode='53400'; end if;
  if exists(select 1 from private.player where room=r.id and lower(name)=lower(nm)) then raise exception 'taken' using errcode='23505'; end if;
  if r.teams>0 then select t into tm from generate_series(1,r.teams) t order by (select count(*) from private.player where room=r.id and team=t), random() limit 1; end if;
  insert into private.player(id,room,name,tok_hash,team,av) values(p_id,r.id,nm,private.h(p_tok),tm,case when p_av between 0 and 47 and p_av%10<8 then p_av else 0 end);
  return jsonb_build_object('ok',true,'name',nm,'title',r.title);
end $$;

drop function public.s_t_open(text,text,jsonb,int,text,timestamptz,boolean);
create function public.s_t_open(p_tok text, p_title text, p_qs jsonb, p_secs int, p_mode text default 'live', p_due timestamptz default null, p_show boolean default true,
  p_fun boolean default false, p_teams int default 0, p_redo boolean default false) returns jsonb language plpgsql security definer set search_path='' as $$
declare c text; rid bigint;
begin
  perform private.guard(p_tok);
  if p_mode not in ('live','self','home') or not private.okqs(p_qs) or p_secs is null or not (p_secs between 10 and 300 or (p_secs=0 and p_mode<>'live')) or coalesce(p_teams,0) not in (0,2,3,4) then raise exception 'bad' using errcode='22023'; end if;
  if p_mode='home' and (p_due is null or p_due<clock_timestamp()+interval '1 minute' or p_due>clock_timestamp()+interval '90 days') then raise exception 'due' using errcode='22023'; end if;
  for i in 1..30 loop
    c := lpad((100000+floor(random()*900000))::int::text,6,'0');
    exit when not exists(select 1 from private.room where code=c);
  end loop;
  insert into private.room(code,title,qs,secs,mode,due,show,status,fun,teams,redo) values(c,left(coalesce(p_title,''),60),p_qs,p_secs,p_mode,
    case when p_mode='home' then p_due end,coalesce(p_show,true),case when p_mode='home' then 'run' else 'lobby' end,
    p_mode<>'home' and coalesce(p_fun,false),case when p_mode='home' then 0 else coalesce(p_teams,0) end,p_mode<>'live' and coalesce(p_redo,false) and coalesce(p_show,true)) returning id into rid;
  return jsonb_build_object('id',rid,'code',c);
end $$;

create or replace function public.s_t_state(p_tok text, p_room bigint) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.room; b jsonb; sk int;
begin
  perform private.guard(p_tok);
  r := private.tick(p_room);
  if r.id is null then raise exception 'gone' using errcode='P0002'; end if;
  b := private.base(r); sk := case when b->>'ph'='ask' then r.idx else -1 end;
  return b || jsonb_build_object('id',r.id,'q',private.ques(r,b->>'ph'),'tms',private.tms(r,sk),
    'na',(select count(*) from private.ans where room=r.id and idx=r.idx),
    'dist',case when b->>'ph'='show' then (select coalesce(jsonb_object_agg(choice,c),'{}') from (select choice,count(*) c from private.ans where room=r.id and idx=r.idx group by choice) z) end,
    'list',(select coalesce(jsonb_agg(jsonb_build_object('id',t.id,'n',t.name,'p',t.pts,'ok',t.ok,'ms',t.ms,'rk',t.rk,'on',t.seen>clock_timestamp()-interval '15 seconds','av',p.av,'t',p.team,
       'c',(select count(*) from private.ans a where a.player=t.id),'fx',(select count(*) from private.ans a where a.player=t.id and a.fix),
       'st',case when r.fun and r.mode='live' then (select a.st from private.ans a where a.player=t.id and a.idx=r.idx-case when b->>'ph' in ('ask','ready') then 1 else 0 end) end,
       'did',exists(select 1 from private.ans a where a.player=t.id and a.idx=r.idx),
       'g',case when b->>'ph'='show' then (select a.pts from private.ans a where a.player=t.id and a.idx=r.idx) end) order by t.rk,t.ms,t.name),'[]') from private.board(r.id,sk) t join private.player p on p.id=t.id));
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
  elsif p_act='team' and r.teams>0 and r.status='lobby' then update private.player set team=team%r.teams+1 where id=p_arg::uuid and room=p_room;
  elsif p_act='kick' then delete from private.player where id=p_arg::uuid and room=p_room;
  elsif p_act='delete' then delete from private.room where id=p_room;
  end if;
  return jsonb_build_object('ok',true);
end $$;

revoke execute on all functions in schema private from public, anon, authenticated;
do $$ declare f record; begin
  for f in select p.oid::regprocedure s from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 's\_%' loop
    execute format('revoke execute on function %s from public, authenticated',f.s); execute format('grant execute on function %s to anon',f.s);
  end loop; end $$;
