-- Топтау: k=group, o — заттар, r — топ атаулары, a[i] — o[i] кіретін топтың нөмірі
create or replace function private.ints(v jsonb, lo int, hi int, uniq boolean) returns int[] language plpgsql immutable set search_path='' as $$
declare r int[];
begin
  if jsonb_typeof(v) is distinct from 'array' then return null; end if;
  if jsonb_array_length(v)>8 or exists(select 1 from jsonb_array_elements(v) e where jsonb_typeof(e)<>'number') then return null; end if;
  if exists(select 1 from jsonb_array_elements_text(v) e where e::numeric<>trunc(e::numeric) or e::numeric<lo or e::numeric>hi) then return null; end if;
  select coalesce(array_agg(e::numeric::int order by i),'{}') into r from jsonb_array_elements_text(v) with ordinality x(e,i);
  if uniq and (select count(distinct x) from unnest(r) x)<cardinality(r) then return null; end if;
  return r;
end $$;
create or replace function private.okqs(p_qs jsonb) returns boolean language plpgsql immutable set search_path='' as $$
declare q jsonb; k text; n int;
begin
  if jsonb_typeof(p_qs) is distinct from 'array' or length(p_qs::text)>200000 then return false; end if;
  if jsonb_array_length(p_qs) not between 1 and 60 then return false; end if;
  for q in select * from jsonb_array_elements(p_qs) loop
    if coalesce(q->>'q','')='' then return false; end if;
    k := q->>'k';
    if q ? 'k' and (k is null or k not in ('multi','order','match','text','group')) then return false; end if;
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
    elsif k='group' then
      if jsonb_typeof(q->'r') is distinct from 'array' or jsonb_typeof(q->'a') is distinct from 'array' then return false; end if;
      if n not between 3 and 8 or jsonb_array_length(q->'r') not between 2 and 4 or jsonb_array_length(q->'a')<>n or private.ints(q->'a',0,jsonb_array_length(q->'r')-1,false) is null then return false; end if;
    elsif k='order' then
      if n not between 3 and 6 or (select count(distinct e) from jsonb_array_elements(q->'o') e)<n then return false; end if;
    else
      if jsonb_typeof(q->'r') is distinct from 'array' then return false; end if;
      if n not between 2 and 6 or jsonb_array_length(q->'r')<>n then return false; end if;
    end if;
  end loop;
  return true;
end $$;
create or replace function private.qpm(q jsonb, p_seed text, p_player uuid, p_idx int) returns int[] language plpgsql immutable set search_path='' as $$
declare n int := coalesce(jsonb_array_length(q->'o'),0); pm int[];
begin
  if q->>'k'='text' then return null; end if;
  if q->>'k' in ('order','match','group') then
    pm := private.perm(p_seed,n);
    if pm=array(select generate_series(0,n-1)) then pm := pm[2:n]||pm[1]; end if;
    return pm;
  end if;
  if p_player is null then return array(select generate_series(0,n-1)); end if;
  return private.oper(p_player,p_idx,q);
end $$;
create or replace function private.unmap(q jsonb, v jsonb, pm int[]) returns jsonb language plpgsql immutable set search_path='' as $$
declare a int[];
begin
  if q->>'k'='text' then return case when jsonb_typeof(v)='string' then to_jsonb(left(v#>>'{}',80)) end; end if;
  if q->>'k'='group' then
    a := private.ints(v,-1,jsonb_array_length(q->'r')-1,false);
    if a is null or cardinality(a)<>cardinality(pm) then return null; end if;
    return (select jsonb_agg(x order by pm[i]) from unnest(a) with ordinality u(x,i));
  end if;
  a := private.ints(v,case when q->>'k'='match' then -1 else 0 end,cardinality(pm)-1,q->>'k'<>'match');
  if a is null then return null; end if;
  return (select coalesce(jsonb_agg(case when x<0 then -1 else pm[x+1] end order by i),'[]') from unnest(a) with ordinality u(x,i));
end $$;
create or replace function private.mark(q jsonb, v jsonb) returns numeric language plpgsql immutable set search_path='' as $$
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
  elsif q->>'k'='group' then select count(*) into h from jsonb_array_elements(v) with ordinality x(e,i) where e=q->'a'->(i::int-1);
  else select count(*) into h from jsonb_array_elements_text(v) with ordinality x(e,i) where e::int>=0 and q->'r'->(e::int)=q->'r'->(i::int-1); end if;
  return h::numeric/n;
end $$;
revoke execute on all functions in schema private from public, anon, authenticated;
