-- Cashback: 10% da última compra, em reais, para quem comprou nos últimos 3 meses.
-- recent_sales = total por cliente e dia (vem da Linx). cashbacks = o que já foi enviado, pulado ou usado.
create table if not exists public.recent_sales (
  customer_code text not null references public.customers(code) on delete cascade,
  sale_date date not null,
  amount numeric(12, 2) not null,
  imported_at timestamptz not null default now(),
  primary key (customer_code, sale_date)
);
create table if not exists public.cashbacks (
  id bigint generated always as identity primary key,
  customer_code text not null references public.customers(code) on delete cascade,
  sale_date date not null,
  base numeric(12, 2) not null,
  amount numeric(12, 2) not null,
  min_purchase numeric(12, 2) not null,
  status text not null check (status in ('enviada', 'pulada', 'usada')),
  message text,
  sent_at timestamptz not null default now(),
  expires_on date not null,
  used_at timestamptz,
  created_by uuid,
  unique (customer_code, sale_date)
);
alter table public.recent_sales enable row level security;
alter table public.cashbacks enable row level security;
revoke all on public.recent_sales, public.cashbacks from anon, authenticated;

alter table public.settings
  add column if not exists cashback_on boolean not null default false,
  add column if not exists cashback_pct numeric not null default 10,
  add column if not exists cashback_mult numeric not null default 3,
  add column if not exists cashback_days int not null default 30,
  add column if not exists cashback_months int not null default 3,
  add column if not exists cashback_daily int not null default 50,
  add column if not exists cashback_text text;

update public.settings set cashback_text =
'✨ *Você tem cashback!* ✨

Obrigada por comprar com a gente{natal}

Você ganhou *{valor} de cashback* sobre a sua compra de {mes} para usar como desconto na próxima visita.

⏳ Válido por *1 mês* (até {validade}), em compras a partir de *{minimo}*.

Venha se presentear, vamos adorar te ver de novo! 💛'
where id = 1 and cashback_text is null;

-- Última compra de cada cliente dentro do período, já com os valores calculados.
create or replace function public.cashback_queue() returns table (
  customer_code text, sale_date date, base numeric, amount numeric, min_purchase numeric, expires_on date)
language sql stable security definer set search_path = public as $$
  with s as (select * from public.settings where id = 1),
  last as (
    select distinct on (r.customer_code) r.customer_code, r.sale_date, r.amount
      from public.recent_sales r, s
     where r.sale_date >= (public.today_brt() - make_interval(months => s.cashback_months))::date
       and r.sale_date < public.today_brt() and r.amount > 0
     order by r.customer_code, r.sale_date desc
  ), one as (  -- um celular recebe uma vez só, mesmo com dois cadastros
    select distinct on (c.phone) l.*, c.phone
      from last l join public.customers c on c.code = l.customer_code
     where c.phone is not null and c.excluded_reason is null and not c.do_not_contact
     order by c.phone, l.sale_date desc
  )
  select o.customer_code, o.sale_date, o.amount, round(o.amount * s.cashback_pct / 100, 2),
         round(round(o.amount * s.cashback_pct / 100, 2) * s.cashback_mult, 2),
         public.today_brt() + s.cashback_days
    from one o, s
   where round(o.amount * s.cashback_pct / 100, 2) > 0
     and not exists (select 1 from public.cashbacks k join public.customers kc on kc.code = k.customer_code
                      where kc.phone = o.phone
                        and (k.sale_date >= o.sale_date
                             or (k.status = 'enviada' and k.expires_on >= public.today_brt())))
     -- quem recebeu mensagem da lista hoje ou ontem espera, para não receber duas seguidas
     and not exists (select 1 from public.cycles y where y.customer_code = o.customer_code
                        and (y.sent_at at time zone 'America/Sao_Paulo')::date >= public.today_brt() - 1);
$$;
revoke all on function public.cashback_queue() from public, anon, authenticated;

create or replace function public.cashback_board() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.settings; done int;
begin
  perform public.require_staff();
  select * into s from public.settings where id = 1;
  if not s.cashback_on then return jsonb_build_object('on', false); end if;
  select count(*) into done from public.cashbacks
   where status in ('enviada', 'usada') and (sent_at at time zone 'America/Sao_Paulo')::date = public.today_brt();
  return jsonb_build_object(
    'on', true, 'done_today', done, 'daily', s.cashback_daily,
    'waiting', (select count(*) from public.cashback_queue()),
    'queue', coalesce((select jsonb_agg(t) from (
        select q.*, c.name, c.first_name, c.phone from public.cashback_queue() q
          join public.customers c on c.code = q.customer_code
         order by q.sale_date desc, q.base desc
         limit greatest(s.cashback_daily - done, 0)) t), '[]'::jsonb),
    'sent', coalesce((select jsonb_agg(t) from (
        select k.id, k.customer_code, k.amount, k.min_purchase, k.status, k.sent_at, k.expires_on, k.used_at, c.name, c.phone
          from public.cashbacks k join public.customers c on c.code = k.customer_code
         where k.status in ('enviada', 'usada') and k.expires_on >= public.today_brt()
         order by k.sent_at desc) t), '[]'::jsonb));
end $$;

create or replace function public.cashback_mark(p_code text, p_status text, p_message text default null) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare q record; k public.cashbacks;
begin
  perform public.require_staff();
  if p_status not in ('enviada', 'pulada') then raise exception 'status_invalido'; end if;
  select * into q from public.cashback_queue() where customer_code = p_code;
  if not found then raise exception 'nao_encontrado'; end if;
  insert into public.cashbacks (customer_code, sale_date, base, amount, min_purchase, status, message, expires_on, created_by)
  values (q.customer_code, q.sale_date, q.base, q.amount, q.min_purchase, p_status, nullif(trim(p_message), ''), q.expires_on, auth.uid())
  returning * into k;
  return to_jsonb(k);
end $$;

create or replace function public.cashback_used(p_id bigint, p_used boolean default true) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare k public.cashbacks;
begin
  perform public.require_staff();
  update public.cashbacks set status = case when p_used then 'usada' else 'enviada' end,
         used_at = case when p_used then now() end
   where id = p_id and status in ('enviada', 'usada') returning * into k;
  if not found then raise exception 'nao_encontrado'; end if;
  return to_jsonb(k);
end $$;

create or replace function public.cashback_undo(p_id bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  perform public.require_staff();
  delete from public.cashbacks where id = p_id and status <> 'usada';
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.cashback_board(), public.cashback_mark(text, text, text),
  public.cashback_used(bigint, boolean), public.cashback_undo(bigint) from public, anon;
grant execute on function public.cashback_board(), public.cashback_mark(text, text, text),
  public.cashback_used(bigint, boolean), public.cashback_undo(bigint) to authenticated;

create or replace function public.update_settings(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare s public.settings;
begin
  perform public.require_staff(true);
  update public.settings set
    daily_new = coalesce((p ->> 'daily_new')::int, daily_new),
    bump_hours = coalesce((p ->> 'bump_hours')::numeric, bump_hours),
    followup_every_days = coalesce((p ->> 'followup_every_days')::int, followup_every_days),
    followup_max = coalesce((p ->> 'followup_max')::int, followup_max),
    rest_days = coalesce((p ->> 'rest_days')::int, rest_days),
    campaign_line = case when p ? 'campaign_line' then nullif(trim(p ->> 'campaign_line'), '') else campaign_line end,
    birthday_line = case when p ? 'birthday_line' then nullif(trim(p ->> 'birthday_line'), '') else birthday_line end,
    cashback_on = coalesce((p ->> 'cashback_on')::boolean, cashback_on),
    cashback_pct = coalesce((p ->> 'cashback_pct')::numeric, cashback_pct),
    cashback_mult = coalesce((p ->> 'cashback_mult')::numeric, cashback_mult),
    cashback_days = coalesce((p ->> 'cashback_days')::int, cashback_days),
    cashback_months = coalesce((p ->> 'cashback_months')::int, cashback_months),
    cashback_daily = coalesce((p ->> 'cashback_daily')::int, cashback_daily),
    cashback_text = coalesce(nullif(trim(p ->> 'cashback_text'), ''), cashback_text),
    updated_at = now()
  where id = 1 returning * into s;
  return to_jsonb(s);
end $$;

-- A lista diária deixa descansar 7 dias quem acabou de receber cashback.
do $$
declare src text;
begin
  select pg_get_functiondef(oid) into src from pg_proc
   where proname = 'generate_daily_list' and pronamespace = 'public'::regnamespace;
  if src not like '%public.cashbacks%' then
    if position('and not c.do_not_contact' in src) = 0 then raise exception 'trecho nao encontrado'; end if;
    src := replace(src, 'and not c.do_not_contact', 'and not c.do_not_contact
         and not exists (select 1 from public.cashbacks k where k.customer_code = c.code
                            and k.status <> ''pulada'' and k.sent_at > now() - interval ''7 days'')');
    execute src;
  end if;
end $$;
