begin;
alter table public.dh2_invites add column if not exists reusable boolean not null default false;
create unique index if not exists dh3_one_reusable_invite on public.dh2_invites(house_id) where reusable;
create or replace function public.dh3_avatar_guard() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.avatar in ('commissioner','👑') and not exists(select 1 from public.dh_admins where id=new.id) then raise exception 'Commissioner avatar reserved'; end if;
 if new.avatar='deputy' and not exists(select 1 from public.dh2_deputies where id=new.id and house_id=new.house_id) then raise exception 'Deputy avatar reserved'; end if;
 return new;
end $$;
update public.players p set avatar='skull' where (avatar in ('commissioner','👑') and not exists(select 1 from public.dh_admins a where a.id=p.id)) or (avatar='deputy' and not exists(select 1 from public.dh2_deputies a where a.id=p.id and a.house_id=p.house_id));
drop trigger if exists dh3_avatar_guard on public.players;
create trigger dh3_avatar_guard before insert or update of avatar on public.players for each row execute function public.dh3_avatar_guard();
create or replace function public.dh3_action(action text,payload jsonb default '{}'::jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); b public.dh2_board%rowtype; p public.players%rowtype; owner boolean; deputy boolean; m jsonb; x jsonb; legs jsonb:='[]'; groups text[]:='{}'; i int; side text; ln numeric; o numeric; stake numeric; ret numeric; tid uuid; ticket public.dh2_tickets%rowtype; result numeric; lost boolean; factor numeric; countlegs int; code uuid; h int; home int; co text; inv public.dh2_invites%rowtype;
begin
if u is null then raise exception 'Sign in first'; end if;
select exists(select 1 from public.dh_admins where id=u) into owner;
select * into p from public.players where id=u for update;
if action='join' and p.id is null then
 select * into inv from public.dh2_invites where dh2_invites.code=(payload->>'code')::uuid and ((not used and expires>now()) or reusable) for update;
 if not found then raise exception 'Valid invitation required'; end if;
 h:=inv.house_id; co:=payload->>'company';
 if not exists(select 1 from public.dh3_companies where house_id=h and company=co) then raise exception 'Choose a company in the invited house'; end if;
 if length(trim(coalesce(payload->>'name',''))) not between 1 and 32 then raise exception 'Invalid nickname'; end if;
 insert into public.players(id,nickname,avatar,house_id,company) values(u,trim(payload->>'name'),left(payload->>'avatar',32),h,co);
 update public.dh2_invites set used=true where dh2_invites.code=inv.code and not reusable;
 select * into p from public.players where id=u;
end if;
if p.id is null then return jsonb_build_object('uid',u,'joined',false,'owner',owner,'invite_house',(select house_id from public.dh2_invites where dh2_invites.code::text=payload->>'code' and (reusable or (not used and expires>now())))); end if;
home:=p.house_id; h:=home;
if owner and action in ('read','invite','rotate_invite','deputy','lock','open','market','settle','announce') then h:=coalesce((payload->>'house')::int,home); end if;
select * into b from public.dh2_board where id=h for update;
if not found then raise exception 'Unknown house'; end if;
select exists(select 1 from public.dh2_deputies where id=u and house_id=h) into deputy;
if action='company' then
 co:=payload->>'company'; if not exists(select 1 from public.dh3_companies where house_id=home and company=co) then raise exception 'Invalid company'; end if;
 update public.players set company=co where id=u; action:='read';
end if;
if action='place' and coalesce((payload->>'house')::int,home)<>home then raise exception 'Home house only'; end if;
if action='place' then
 if b.locked or (payload->>'tour')::int is distinct from b.tour then raise exception 'Tour closed or changed'; end if;
 tid:=(payload->>'id')::uuid; if tid is null then raise exception 'Ticket ID required'; end if;
 if exists(select 1 from public.dh2_tickets where id=tid and player=u) then action:='read'; else
 stake:=(payload->>'stake')::numeric;
 if stake is null or stake::text in ('NaN','Infinity','-Infinity') or stake<1 or stake>p.credits or stake<>round(stake,2) then raise exception 'Invalid stake'; end if;
 if jsonb_typeof(payload->'legs') is distinct from 'array' or jsonb_array_length(payload->'legs') not between 1 and 10 then raise exception 'Choose 1–10 picks'; end if;
 ret:=stake;
 for x in select * from jsonb_array_elements(payload->'legs') loop
 i:=(x->>'i')::int; side:=x->>'side'; ln:=(x->>'line')::numeric;
 if i is null or i<0 or i>=jsonb_array_length(b.lines) or side is null or side not in ('over','under') then raise exception 'Invalid pick'; end if;
 m:=b.lines->i;
 if (m->>'closed')::boolean or m->>'group'=any(groups) then raise exception 'Closed or related duplicate market'; end if;
 groups:=array_append(groups,m->>'group');
 if m->>'line' is null then if ln is not null then raise exception 'Invalid yes/no line'; end if; else if ln is null or ln<.5 or ln>30.5 or mod(ln,.5)<>0 then raise exception 'Invalid line'; end if; end if;
 o:=public.dh2_price(m,ln,side); if o is distinct from (x->>'odds')::numeric then raise exception 'Odds changed; review ticket'; end if;
 ret:=ret*case when o>0 then 1+o/100 else 1+100/abs(o) end;
 legs:=legs||jsonb_build_array(jsonb_build_object('i',i,'name',m->>'name','line',ln,'side',side,'odds',o));
 end loop;
 update public.players set credits=credits-stake where id=u;
 insert into public.dh2_tickets(id,player,tour,legs,stake,ret,house_id) values(tid,u,b.tour,legs,stake,round(ret,2),h); end if;
elsif action='cancel' then
 if b.locked then raise exception 'Board locked'; end if;
 update public.dh2_tickets set status='Cancelled',ret=0 where id=(payload->>'id')::uuid and player=u and house_id=home and tour=b.tour and status='Pending' returning * into ticket;
 if not found then raise exception 'Ticket cannot be cancelled'; end if;
 update public.players set credits=credits+ticket.stake where id=u;
 insert into public.dh2_audit(actor,action,house_id) values(u,'cancel',home);
 elsif action='avatar' then update public.players set avatar=left(payload->>'avatar',32) where id=u;
elsif action='chat' then if length(trim(coalesce(payload->>'body',''))) not between 1 and 500 then raise exception 'Invalid message'; end if; insert into public.dh2_chat(player,body) values(u,trim(payload->>'body'));
elsif action in ('lock','open','market','settle','announce','invite','rotate_invite','deputy') then
 if not(owner or deputy) then raise exception 'Restricted access'; end if;
 if action='lock' then update public.dh2_board set locked=true where id=h;
 elsif action='open' then update public.dh2_board set locked=false where id=h;
 elsif action='announce' then update public.dh2_board set announcement=left(payload->>'body',500) where id=h;
 elsif action in ('invite','rotate_invite') then
 if action='rotate_invite' then update public.dh2_invites set reusable=false,used=true where house_id=h and reusable; end if;
 select di.code into code from public.dh2_invites di where di.house_id=h and di.reusable;
 if code is null then insert into public.dh2_invites(house_id,reusable) values(h,true) returning dh2_invites.code into code; end if;
 elsif action='deputy' then if not owner then raise exception 'Commissioner only'; end if; if (payload->>'enabled')::boolean then insert into public.dh2_deputies(id,house_id) select id,h from public.players where id=(payload->>'id')::uuid and house_id=h on conflict(id) do update set house_id=excluded.house_id; else update public.players set avatar='skull' where id=(payload->>'id')::uuid and house_id=h and avatar='deputy'; delete from public.dh2_deputies where id=(payload->>'id')::uuid and house_id=h; end if;
 elsif action='market' then
 i:=(payload->>'i')::int; if i is null or i<0 or i>=jsonb_array_length(b.lines) then raise exception 'Invalid market'; end if; m:=b.lines->i;
 if m->>'line' is not null then ln:=(payload->>'line')::numeric; if ln is null or ln<.5 or ln>30.5 or mod(ln,.5)<>0 then raise exception 'Invalid line'; end if; m:=jsonb_set(m,'{line}',to_jsonb(ln)); end if;
 foreach side in array array['over','under'] loop o:=(payload->>side)::numeric; if o is null or abs(o) not between 100 and 10000 or o<>round(o) then raise exception 'Invalid odds'; end if; m:=jsonb_set(m,array[side],to_jsonb(o)); end loop;
 m:=jsonb_set(m,'{closed}',to_jsonb(coalesce((payload->>'closed')::boolean,false))); update public.dh2_board set lines=jsonb_set(lines,array[i::text],m) where id=h;
 elsif action='settle' then
 if not b.locked or jsonb_typeof(payload->'results') is distinct from 'array' or jsonb_array_length(payload->'results')<>jsonb_array_length(b.lines) then raise exception 'Lock board and enter all results'; end if;
 for i in 0..jsonb_array_length(b.lines)-1 loop result:=(payload->'results'->>i)::numeric; if result is not null and (result<0 or result<>round(result) or result::text='NaN' or (b.lines->i->>'line' is null and result>1)) then raise exception 'Invalid result'; end if; end loop;
 for ticket in select * from public.dh2_tickets where tour=b.tour and status='Pending' and house_id=h loop
 lost:=false; factor:=1;
 for x in select * from jsonb_array_elements(ticket.legs) loop result:=(payload->'results'->>((x->>'i')::int))::numeric; ln:=(x->>'line')::numeric; side:=x->>'side'; o:=(x->>'odds')::numeric;
 if result is null or (ln is not null and result=ln) then continue; end if;
 if (ln is null and ((side='over' and result=1) or (side='under' and result=0))) or (ln is not null and ((side='over' and result>ln) or (side='under' and result<ln))) then factor:=factor*case when o>0 then 1+o/100 else 1+100/abs(o) end; else lost:=true; end if;
 end loop;
 update public.dh2_tickets set status=case when lost then 'Lost' when factor=1 then 'Void' else 'Won' end,ret=case when lost then 0 else round(ticket.stake*factor,2) end where id=ticket.id;
 if not lost then update public.players set credits=credits+round(ticket.stake*factor,2) where id=ticket.player; end if;
 end loop; update public.dh2_board set tour=tour+1,locked=true where id=h;
 end if;
 insert into public.dh2_audit(actor,action,house_id) values(u,action,h);
elsif action not in ('read','join') then raise exception 'Unknown action'; end if;
return jsonb_build_object('uid',u,'joined',true,'owner',owner,'house',h,'home',home,'deputy',deputy,'invite',code,'board',(select to_jsonb(q) from public.dh2_board q where id=h),'players',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',nickname,'avatar',avatar,'credits',credits,'company',company)),'[]') from public.players where house_id=h or id=u),'standings',(select coalesce(jsonb_agg(jsonb_build_object('name',nickname,'avatar',avatar,'credits',credits,'company',company,'house',house_id)),'[]') from public.players),'tickets',(select coalesce(jsonb_agg(to_jsonb(t)),'[]') from public.dh2_tickets t where player=u and house_id=h),'chat',(select coalesce(jsonb_agg(to_jsonb(c)),'[]') from (select c.body,c.created,cp.nickname from public.dh2_chat c join public.players cp on cp.id=c.player where cp.house_id=h order by c.id desc limit 50)c),'audit',case when owner or deputy then (select coalesce(jsonb_agg(to_jsonb(a)),'[]') from (select * from public.dh2_audit where house_id=h order by id desc limit 50)a) else '[]'::jsonb end);
end $$;
revoke all on function public.dh3_action(text,jsonb) from public,anon;
grant execute on function public.dh3_action(text,jsonb) to authenticated;
commit;
