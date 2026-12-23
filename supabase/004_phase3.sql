-- 3-кезең: сұрақтың жаңа түрлері және мақсаттар бойынша есеп
-- k жоқ: бір дұрыс жауап (a: нөмір). k=multi: бірнеше дұрыс жауап (a: нөмірлер).
-- k=order: o дұрыс ретімен. k=match: o[i] мен r[i] жұп. k=text: s — дұрыс деп саналатын жауаптар. m — оқу мақсаты.
alter table private.ans add column fr numeric not null default 0, add column val jsonb;
update private.ans set fr=1 where ok;

create or replace function private.okqs(p_qs jsonb) returns boolean language plpgsql immutable set search_path='' as $$
declare q jsonb; k text; n int;
begin
  if jsonb_typeof(p_qs) is distinct from 'array' or length(p_qs::text)>200000 then return false; end if;
  if jsonb_array_length(p_qs) not between 1 and 60 then return false; end if;
  for q in select * from jsonb_array_elements(p_qs) loop
    if coalesce(q->>'q','')='' then return false; end if;
    k := q->>'k';
    if q ? 'k' and (k is null or k not in ('multi','order','match','text')) then return false; end if;
    if k='text' then
      if jsonb_typeof(q->'s') is distinct from 'array' then return false; end if;
      if jsonb_array_length(q->'s') not between 1 and 6 or exists(select 1 from jsonb_array_elements(q->'s') e where jsonb_typeof(e)<>'string' or btrim(e#>>'{}')='') then return false; end if;
      continue;
    end if;
    if jsonb_typeof(q->'o') is distinct from 'array' then return false; end if;
    n := jsonb_array_length(q->'o');
    if k is null then
      if jsonb_typeof(q->'a') is distinct from 'number' then return false; end if;
      if n not between 2 and 5 or (q->>'a')::numeric not in (0,1,2,3,4) or (q->>'a')::int>=n then return false; end if;
    elsif k='multi' then
      if jsonb_typeof(q->'a') is distinct from 'array' then return false; end if;
      if n not between 2 and 5 or jsonb_array_length(q->'a') not between 1 and n or private.ints(q->'a',0,n-1,true) is null then return false; end if;
    elsif k='order' then
      if n not between 3 and 6 or (select count(distinct e) from jsonb_array_elements(q->'o') e)<n then return false; end if;
    else
      if jsonb_typeof(q->'r') is distinct from 'array' then return false; end if;
      if n not between 2 and 6 or jsonb_array_length(q->'r')<>n then return false; end if;
    end if;
  end loop;
  return true;
end $$;

-- бүтін сандар тізімін тексеріп оқу; қате болса null
create function private.ints(v jsonb, lo int, hi int, uniq boolean) returns int[] language plpgsql immutable set search_path='' as $$
declare r int[];
begin
  if jsonb_typeof(v) is distinct from 'array' then return null; end if;
  if jsonb_array_length(v)>6 or exists(select 1 from jsonb_array_elements(v) e where jsonb_typeof(e)<>'number') then return null; end if;
  if exists(select 1 from jsonb_array_elements_text(v) e where e::numeric<>trunc(e::numeric) or e::numeric<lo or e::numeric>hi) then return null; end if;
  select coalesce(array_agg(e::numeric::int order by i),'{}') into r from jsonb_array_elements_text(v) with ordinality x(e,i);
  if uniq and (select count(distinct x) from unnest(r) x)<cardinality(r) then return null; end if;
  return r;
end $$;

-- көрсетілетін рет. order мен match үшін дұрыс реттің өзі ешқашан шықпайды
create function private.qpm(q jsonb, p_seed text, p_player uuid, p_idx int) returns int[] language plpgsql immutable set search_path='' as $$
declare n int := coalesce(jsonb_array_length(q->'o'),0); pm int[];
begin
  if q->>'k'='text' then return null; end if;
  if q->>'k' in ('order','match') then
    pm := private.perm(p_seed,n);
    if pm=array(select generate_series(0,n-1)) then pm := pm[2:n]||pm[1]; end if;
    return pm;
  end if;
  if p_player is null then return array(select generate_series(0,n-1)); end if;
  return private.oper(p_player,p_idx,q);
end $$;

-- оқушыға баратын сұрақ: дұрыс жауап пен түсіндірмесіз
create function private.pub(q jsonb, pm int[]) returns jsonb language sql immutable set search_path='' as $$
  select (q-'a'-'w'-'s') || case when q->>'k'='text' then '{}'::jsonb when q->>'k'='match' then jsonb_build_object('r',(select jsonb_agg(q->'r'->k order by z) from unnest(pm) with ordinality u(k,z)))
    else jsonb_build_object('o',(select jsonb_agg(q->'o'->k order by z) from unnest(pm) with ordinality u(k,z))) end $$;

create function private.unmap(q jsonb, v jsonb, pm int[]) returns jsonb language plpgsql immutable set search_path='' as $$
declare a int[];
begin
  if q->>'k'='text' then return case when jsonb_typeof(v)='string' then to_jsonb(left(v#>>'{}',80)) end; end if;
  a := private.ints(v,case when q->>'k'='match' then -1 else 0 end,cardinality(pm)-1,q->>'k'<>'match');
  if a is null then return null; end if;
  return (select coalesce(jsonb_agg(case when x<0 then -1 else pm[x+1] end order by i),'[]') from unnest(a) with ordinality u(x,i));
end $$;

-- жазылған жауапты салыстыру: үлкен-кіші әріп, артық бос орын, үтір-нүкте, ұқсас кирилл-латын әріптері ескерілмейді
create function private.norm(t text) returns text language sql immutable set search_path='' as $$
  select translate(regexp_replace(regexp_replace(replace(lower(btrim(t)),',','.'),'\s+',' ','g'),'(?<=[^\s])[.!;]+$',''),'аеорсхукі–—','aeopcxyki--') $$;

-- дұрыстық үлесі 0..1; жауап пішіні қате болса null
create function private.mark(q jsonb, v jsonb) returns numeric language plpgsql immutable set search_path='' as $$
declare n int := coalesce(jsonb_array_length(q->'o'),0); m int; h int;
begin
  if v is null then return null; end if;
  if q->>'k'='text' then return (exists(select 1 from jsonb_array_elements_text(q->'s') e where private.norm(e)=private.norm(v#>>'{}')))::int; end if;
  m := jsonb_array_length(v);
  if q->>'k'='multi' then
    if m=0 then return null; end if;
    select count(*) into h from jsonb_array_elements(v) e where q->'a' @> e;
    return greatest(0,h-(m-h))::numeric/jsonb_array_length(q->'a');
  end if;
  if m<>n then return null; end if;
  if q->>'k'='order' then select count(*) into h from jsonb_array_elements_text(v) with ordinality x(e,i) where e::int=i-1;
  else select count(*) into h from jsonb_array_elements_text(v) with ordinality x(e,i) where e::int>=0 and q->'r'->(e::int)=q->'r'->(i::int-1); end if;
  return h::numeric/n;
end $$;

create or replace function private.ques(r private.room, p_ph text) returns jsonb language sql stable set search_path='' as $$
  select case when p_ph='ask' then private.pub(r.qs->r.idx, private.qpm(r.qs->r.idx,'r'||r.id||':'||r.idx,null,r.idx)) when p_ph='show' then r.qs->r.idx end $$;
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
      b := b || jsonb_build_object('rev',(select jsonb_agg(e.q || jsonb_build_object('mine',x.choice,'val',x.val,'fr',x.fr) order by e.i)
        from jsonb_array_elements(r.qs) with ordinality e(q,i) left join private.ans x on x.player=p_id and x.idx=e.i-1));
    end if;
    return b;
  end if;
  if p.at is null then return b || '{"ph":"gate"}'; end if;
  q := r.qs->c.oi; pm := private.qpm(q,p_id||'z'||c.oi||c.rd,p_id,c.oi+case when c.rd then 1000 else 0 end);
  if not c.rd and p.pw->'half'=to_jsonb(c.oi) then b := b || jsonb_build_object('cut',(select jsonb_agg(array_position(pm,k)-1) from unnest(private.cut(p_id,c.oi,q)) k)); end if;
  return b || jsonb_build_object('ph','ask','at',(extract(epoch from p.at)*1000)::bigint,
    'end',case when r.secs>0 then (extract(epoch from p.at)*1000)::bigint+r.secs*1000 end,
    'act',(select coalesce(jsonb_agg(k),'[]') from jsonb_each(p.pw) e(k,v) where not c.rd and v=to_jsonb(c.oi)),
    'q',private.pub(q,pm));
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
    b := b || jsonb_build_object('gain',coalesce(a.pts,0),'okk',coalesce(a.ok,false),'pts',me.pts,'rk',me.rk,'oks',me.ok,'fr',coalesce(a.fr,0),'val',a.val,'st',coalesce(a.st,0),'bon',coalesce(a.bon,0),'dbl',coalesce(p.pw->'dbl'=to_jsonb(r.idx),false),
      'top',private.tops(r,p_id),'tms',private.tms(r));
  end if;
  if r.status='done' then
    b := b || jsonb_build_object('rev',(select jsonb_agg(e.q || jsonb_build_object('mine',x.choice,'val',x.val,'fr',x.fr) order by e.i)
      from jsonb_array_elements(r.qs) with ordinality e(q,i) left join private.ans x on x.player=p_id and x.idx=e.i-1));
  end if;
  return b;
end $$;
create or replace function public.s_power(p_id uuid, p_tok text, p_idx int, p_k text) returns jsonb language plpgsql security definer set search_path='' as $$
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
  if p_k='half' and (q ? 'k' or jsonb_array_length(q->'o')<3) then return '{"ok":false,"why":"few"}'; end if;
  if p.pw ? p_k and p.pw->p_k<>to_jsonb(k) then return '{"ok":false,"why":"used"}'; end if;
  update private.player set pw=pw||jsonb_build_object(p_k,k) where id=p_id;
  if p_k='half' then
    if r.mode='live' then ct := to_jsonb(private.cut(p_id,k,q));
    else pm := private.oper(p_id,k,q); select jsonb_agg(array_position(pm,x)-1) into ct from unnest(private.cut(p_id,k,q)) x; end if;
  end if;
  return jsonb_build_object('ok',true,'cut',ct);
end $$;
drop function public.s_answer(uuid,text,int,int);
create or replace function public.s_answer(p_id uuid, p_tok text, p_idx int, p_choice int default null, p_val jsonb default null) returns jsonb language plpgsql security definer set search_path='' as $$
declare p private.player; r private.room; t timestamptz; el float; good boolean; np int; na int; c record; q jsonb; pm int[]; pp int; pst int := 0; nst int := 0; bo int := 0; fr numeric; ch int; vl jsonb;
begin
  select * into p from private.player where id=p_id and tok_hash=private.h(p_tok) for update;
  if not found then raise exception 'gone' using errcode='P0002'; end if;
  select * into r from private.room where id=p.room;
  if r.mode<>'live' then
    r := private.tick(p.room); t := clock_timestamp(); c := private.cur(p_id,r);
    if c.pos>p_idx then return jsonb_build_object('ok',false,'why','twice'); end if;
    if r.status<>'run' or c.pos<>p_idx or c.oi is null or p.at is null or (r.secs>0 and t>p.at+make_interval(secs=>r.secs)+interval '700 milliseconds') then return jsonb_build_object('ok',false,'why','late'); end if;
    q := r.qs->c.oi; pm := private.qpm(q,p_id||'z'||c.oi||c.rd,p_id,c.oi+case when c.rd then 1000 else 0 end);
    if q ? 'k' then vl := private.unmap(q,p_val,pm); ch := -2; fr := private.mark(q,vl);
    else ch := pm[p_choice+1]; fr := case when p_choice>=0 then ((q->>'a')::int=ch)::int end; end if;
    if fr is null then raise exception 'choice' using errcode='22023'; end if;
    good := fr=1; el := greatest(0,extract(epoch from t-p.at));
    if c.rd then
      pp := case when good then (select greatest(0,least(300,1000-x.pts)) from private.ans x where x.player=p_id and x.idx=c.oi) else 0 end;
      update private.ans set fix=good, pts=pts+pp where player=p_id and idx=c.oi;
    else
      pp := round(fr*case when r.secs>0 and r.mode='self' then 500+round(500*(1-least(1,el/r.secs)))::int else 1000 end);
      if r.fun then
        if p_idx>0 then select st into pst from private.ans where player=p_id and idx=(private.perm(p_id||'q',jsonb_array_length(r.qs)))[p_idx]; end if;
        nst := case when good then coalesce(pst,0)+1 when p.pw->'shield'=to_jsonb(c.oi) then coalesce(pst,0) else 0 end;
        if good then bo := 100*least(4,nst-1); end if; pp := pp*case when p.pw->'dbl'=to_jsonb(c.oi) then 2 else 1 end+bo;
      end if;
      insert into private.ans(player,room,idx,choice,ok,pts,ms,st,bon,fr,val) values(p_id,r.id,c.oi,ch,good,pp,least(el*1000,2000000000)::int,nst,bo,fr,vl);
    end if;
    update private.player set at=null, seen=t where id=p_id;
    if not r.show then return jsonb_build_object('ok',true); end if;
    return jsonb_build_object('ok',true,'right',good,'gain',pp,'bon',bo,'st',nst,'rd',c.rd,'lft',(private.cur(p_id,r)).lft,'fr',fr,'val',vl,'full',case when q ? 'k' then q end,'dbl',fr>0 and coalesce(p.pw->'dbl'=to_jsonb(c.oi),false) and not c.rd,
      'a',case when not q ? 'k' then array_position(pm,(q->>'a')::int)-1 end,'w',q->>'w','pts',(select sum(x.pts) from private.ans x where x.player=p_id));
  end if;
  select * into r from private.room where id=p.room for update;
  t := clock_timestamp();
  if r.status<>'run' or r.idx<>p_idx or t<r.q_at or t>r.q_end+interval '700 milliseconds' then return jsonb_build_object('ok',false,'why','late'); end if;
  q := r.qs->p_idx;
  if q ? 'k' then vl := private.unmap(q,p_val,private.qpm(q,'r'||r.id||':'||r.idx,null,r.idx)); ch := -2; fr := private.mark(q,vl);
  else ch := p_choice; fr := case when p_choice between 0 and jsonb_array_length(q->'o')-1 then ((q->>'a')::int=p_choice)::int end; end if;
  if fr is null then raise exception 'choice' using errcode='22023'; end if;
  el := greatest(0,extract(epoch from t-r.q_at)); good := fr=1;
  pp := round(fr*(500+round(500*(1-least(1,el/r.secs)))::int));
  if r.fun then
    select st into pst from private.ans where player=p_id and idx=p_idx-1;
    nst := case when good then coalesce(pst,0)+1 when p.pw->'shield'=to_jsonb(p_idx) then coalesce(pst,0) else 0 end;
    if good then bo := 100*least(4,nst-1); end if; pp := pp*case when p.pw->'dbl'=to_jsonb(p_idx) then 2 else 1 end+bo;
  end if;
  insert into private.ans(player,room,idx,choice,ok,pts,ms,st,bon,fr,val) values(p_id,r.id,p_idx,ch,good,pp,(el*1000)::int,nst,bo,fr,vl) on conflict do nothing;
  if not found then return jsonb_build_object('ok',false,'why','twice'); end if;
  select count(*) into np from private.player where room=r.id and seen>t-interval '15 seconds';
  select count(*) into na from private.ans where room=r.id and idx=p_idx;
  if na>=np and r.q_end>t then update private.room set q_end=t+interval '300 milliseconds' where id=r.id and q_end>t+interval '300 milliseconds'; end if;
  return jsonb_build_object('ok',true);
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
    'dist',case when b->>'ph'='show' and (r.qs->r.idx) ? 'k' then (select jsonb_build_object('r',count(*) filter (where fr=1),'p',count(*) filter (where fr>0 and fr<1),'x',count(*) filter (where fr=0)) from private.ans where room=r.id and idx=r.idx)
      when b->>'ph'='show' then (select coalesce(jsonb_object_agg(choice,c),'{}') from (select choice,count(*) c from private.ans where room=r.id and idx=r.idx group by choice) z) end,
    'list',(select coalesce(jsonb_agg(jsonb_build_object('id',t.id,'n',t.name,'p',t.pts,'ok',t.ok,'ms',t.ms,'rk',t.rk,'on',t.seen>clock_timestamp()-interval '15 seconds','av',p.av,'t',p.team,
       'c',(select count(*) from private.ans a where a.player=t.id),'fx',(select count(*) from private.ans a where a.player=t.id and a.fix),
       'st',case when r.fun and r.mode='live' then (select a.st from private.ans a where a.player=t.id and a.idx=r.idx-case when b->>'ph' in ('ask','ready') then 1 else 0 end) end,
       'did',exists(select 1 from private.ans a where a.player=t.id and a.idx=r.idx),
       'g',case when b->>'ph'='show' then (select a.pts from private.ans a where a.player=t.id and a.idx=r.idx) end) order by t.rk,t.ms,t.name),'[]') from private.board(r.id,sk) t join private.player p on p.id=t.id));
end $$;
-- есеп: әр оқушының әр сұрақтағы нәтижесі (бірінші жауабы, 0..1)
create function public.s_t_matrix(p_tok text, p_room bigint) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  perform private.guard(p_tok);
  return (select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'n',p.name,'t',p.team,'a',
    (select coalesce(jsonb_object_agg(a.idx,round(a.fr,3)),'{}') from private.ans a where a.player=p.id)) order by lower(p.name)),'[]') from private.player p where p.room=p_room);
end $$;

revoke execute on all functions in schema private from public, anon, authenticated;
do $$ declare f record; begin
  for f in select p.oid::regprocedure s from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 's\_%' loop
    execute format('revoke execute on function %s from public, authenticated',f.s); execute format('grant execute on function %s to anon',f.s);
  end loop; end $$;
