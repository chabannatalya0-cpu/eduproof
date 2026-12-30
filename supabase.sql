-- EduProof v1. Run ONCE in a new Supabase project (SQL Editor).
-- For a school pilot: disable public sign-ups; create teacher accounts manually in Auth.
-- Keep the service_role/secret keys out of the web source. Only publishable/anon key is needed.
-- Treat student codes as pseudonyms, not authenticated identities. Share test links with the class only.
begin;
create table public.quizzes (
 id uuid primary key,
 owner_id uuid not null references auth.users(id) on delete cascade,
 code text not null unique check (code ~ '^[0-9a-f]{24}$'),
 published boolean not null default false,
 definition jsonb not null,
 created_at timestamptz not null default now(),
 check (definition->>'id'=id::text and definition->>'code'=code and (definition->>'published')::boolean=published),
 check (jsonb_typeof(definition->'questions')='array' and jsonb_array_length(definition->'questions') between 1 and 40),
 check (octet_length(definition::text)<=300000)
);
create table public.submissions (
 id uuid primary key,
 quiz_id uuid not null references public.quizzes(id) on delete cascade,
 owner_id uuid not null references auth.users(id) on delete cascade,
 code text not null,
 student text not null check (char_length(student) between 1 and 60),
 quiz jsonb not null,
 answers jsonb not null,
 auto_score integer not null check (auto_score>=0),
 duration_seconds integer not null check (duration_seconds between 0 and 604800),
 manual jsonb not null default '[]',
 comments jsonb not null default '[]',
 reviewed boolean not null default false,
 created_at timestamptz not null default now()
);
create index submissions_owner_idx on public.submissions(owner_id,created_at desc);
create index submissions_quiz_idx on public.submissions(quiz_id);
alter table public.quizzes enable row level security;
alter table public.submissions enable row level security;
revoke all on public.quizzes, public.submissions from public, anon, authenticated;
grant select,insert,update on public.quizzes to authenticated;
grant select on public.submissions to authenticated;
create policy quiz_teacher_read on public.quizzes for select to authenticated using ((select auth.uid())=owner_id);
create policy quiz_teacher_insert on public.quizzes for insert to authenticated with check ((select auth.uid())=owner_id);
create policy quiz_teacher_update on public.quizzes for update to authenticated using ((select auth.uid())=owner_id) with check ((select auth.uid())=owner_id);
create policy work_teacher_read on public.submissions for select to authenticated using ((select auth.uid())=owner_id);

-- Learner sees ONLY the public questions. No answer key, owner identity or other submissions.
create function public.get_quiz(p_code text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare d jsonb; qs jsonb;
begin
 select definition into d from public.quizzes where code=lower(p_code) and published;
 if d is null then raise exception 'Тест не знайдено або не опубліковано.'; end if;
 select jsonb_agg(q - 'correct' order by ord) into qs from jsonb_array_elements(d->'questions') with ordinality as x(q,ord);
 return jsonb_build_object('id',d->'id','code',d->'code','title',d->'title','subject',d->'subject','className',d->'className','description',d->'description','published',true,'questions',qs);
end $$;
revoke all on function public.get_quiz(text) from public, anon, authenticated;
grant execute on function public.get_quiz(text) to anon,authenticated;

create function public.submit_work(p_code text,p_id uuid,p_student text,p_answers jsonb,p_duration integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare t public.quizzes%rowtype; i integer; q jsonb; a jsonb; v jsonb; k jsonb; points integer; auto_total integer:=0; max_total integer:=0; correct boolean; proof text; has_text boolean; has_ink boolean; has_photo boolean; photo text; existing public.submissions%rowtype;
begin
 if p_id is null or p_student is null or char_length(trim(p_student)) not between 1 and 60 or p_duration is null or p_duration not between 0 and 604800 or p_code is null or p_code !~ '^[0-9a-f]{24}$' then raise exception 'Некоректні дані роботи.'; end if;
 if p_answers is null or jsonb_typeof(p_answers)<>'array' or octet_length(p_answers::text)>6500000 then raise exception 'Завелика або некоректна робота.'; end if;
 select * into t from public.quizzes where code=p_code and published;
 if not found then raise exception 'Тест не знайдено.'; end if;
 if jsonb_array_length(p_answers)<>jsonb_array_length(t.definition->'questions') then raise exception 'Невідповідна кількість відповідей.'; end if;
 for i in 0..jsonb_array_length(p_answers)-1 loop
  q:=t.definition->'questions'->i; a:=p_answers->i; v:=a->'value'; k:=q->'correct'; points:=(q->>'points')::integer; max_total:=max_total+points; correct:=false;
  if jsonb_typeof(a) is distinct from 'object' or jsonb_typeof(a->'text') is distinct from 'string' or char_length(a->>'text')>4000 or a->>'paper' is null or a->>'paper' not in ('grid','lines','blank') or jsonb_typeof(a->'photo') is distinct from 'string' or jsonb_typeof(a->'strokes') is distinct from 'array' or jsonb_array_length(a->'strokes')>500 then raise exception 'Некоректна чернетка.'; end if;
  photo:=a->>'photo'; if char_length(photo)>800000 or (photo<>'' and photo !~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$') then raise exception 'Некоректне фото.'; end if;
  if exists(select 1 from jsonb_array_elements(a->'strokes') s where jsonb_typeof(s) is distinct from 'object' or coalesce(s->>'tool','') not in ('pen','erase') or coalesce(s->>'color','') !~ '^#[0-9a-fA-F]{6}$' or coalesce(s->>'width','') not in ('2','3','6') or jsonb_typeof(s->'points') is distinct from 'array' or jsonb_array_length(s->'points')>2000) then raise exception 'Некоректні штрихи.'; end if;
  if exists(select 1 from jsonb_array_elements(a->'strokes') s cross join lateral jsonb_array_elements(s->'points') pt where jsonb_typeof(pt) is distinct from 'array' or jsonb_array_length(pt)<>2 or jsonb_typeof(pt->0) is distinct from 'number' or jsonb_typeof(pt->1) is distinct from 'number' or (pt->>0)::numeric not between 0 and 1 or (pt->>1)::numeric not between 0 and 1) then raise exception 'Некоректні координати.'; end if;
  has_text:=length(trim(a->>'text'))>0; has_photo:=photo<>''; has_ink:=exists(select 1 from jsonb_array_elements(a->'strokes') s where s->>'tool'='pen' and jsonb_array_length(s->'points')>0);
  proof:=q->>'proof'; if (proof='required' and not (has_text or has_photo or has_ink)) or (proof='text' and not has_text) or (proof='photo' and not has_photo) or (proof='ink' and not has_ink) or (q->>'type'='open' and not (has_text or has_photo or has_ink)) then raise exception 'Відсутній обов’язковий доказ.'; end if;
  if q->>'type' in ('single','multi','tf') then
   if jsonb_typeof(v) is distinct from 'array' or jsonb_array_length(v)=0 or jsonb_array_length(v)>10 or (q->>'type'<>'multi' and jsonb_array_length(v)<>1) then raise exception 'Некоректна відповідь.'; end if;
   if exists(select 1 from jsonb_array_elements(v) opt where jsonb_typeof(opt)<>'number' or opt::text !~ '^[0-9]+$' or (opt::text)::integer>=jsonb_array_length(q->'options')) or (select count(distinct opt) from jsonb_array_elements(v) opt)<>jsonb_array_length(v) then raise exception 'Некоректні варіанти.'; end if;
   correct:=v @> k and k @> v;
  elsif q->>'type'='short' then
   if jsonb_typeof(v) is distinct from 'string' or length(trim(a->>'value')) not between 1 and 1000 then raise exception 'Некоректна коротка відповідь.'; end if;
   correct:=exists(select 1 from jsonb_array_elements_text(k) key where lower(regexp_replace(trim(key),'\s+',' ','g'))=lower(regexp_replace(trim(a->>'value'),'\s+',' ','g')));
  elsif q->>'type'<>'open' then raise exception 'Невідомий тип завдання.';
  end if;
  if correct then auto_total:=auto_total+points; end if;
 end loop;
 -- Retry is idempotent for the same attempt, no public access to other rows.
 insert into public.submissions(id,quiz_id,owner_id,code,student,quiz,answers,auto_score,duration_seconds)
 values(p_id,t.id,t.owner_id,p_code,trim(p_student),t.definition,p_answers,auto_total,p_duration)
 on conflict(id) do nothing;
 select * into existing from public.submissions where id=p_id;
 if existing.quiz_id is distinct from t.id or existing.code is distinct from p_code or existing.student is distinct from trim(p_student) or existing.answers is distinct from p_answers then raise exception 'Конфлікт ідентифікатора роботи.'; end if;
 return jsonb_build_object('auto_score',existing.auto_score,'max_auto',max_total);
end $$;
revoke all on function public.submit_work(text,uuid,text,jsonb,integer) from public, anon, authenticated;
grant execute on function public.submit_work(text,uuid,text,jsonb,integer) to anon,authenticated;

create function public.review_work(p_id uuid,p_manual jsonb,p_comments jsonb) returns void
language plpgsql security definer set search_path='' as $$
declare s public.submissions%rowtype; i integer; cap integer; n integer;
begin
 if auth.uid() is null then raise exception 'Потрібний вхід учителя.'; end if;
 select * into s from public.submissions where id=p_id and owner_id=auth.uid() for update;
 if not found then raise exception 'Роботу не знайдено.'; end if;
 n:=jsonb_array_length(s.quiz->'questions');
 if jsonb_typeof(p_manual) is distinct from 'array' or jsonb_typeof(p_comments) is distinct from 'array' or jsonb_array_length(p_manual)<>n or jsonb_array_length(p_comments)<>n then raise exception 'Некоректна перевірка.'; end if;
 for i in 0..n-1 loop
  cap:=(s.quiz->'questions'->i->>'proofPoints')::integer;
  if jsonb_typeof(p_manual->i) is distinct from 'number' or p_manual->>i !~ '^[0-9]+$' or (p_manual->>i)::integer>cap or jsonb_typeof(p_comments->i) is distinct from 'string' or length(p_comments->>i)>1000 then raise exception 'Некоректний бал або коментар.'; end if;
 end loop;
 update public.submissions set manual=p_manual,comments=p_comments,reviewed=true where id=p_id and owner_id=auth.uid();
end $$;
revoke all on function public.review_work(uuid,jsonb,jsonb) from public, anon, authenticated;
grant execute on function public.review_work(uuid,jsonb,jsonb) to authenticated;
commit;
