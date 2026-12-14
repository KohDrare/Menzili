-- =====================================================================
--  Menzïli — renforcement de la sécurité (décembre 2026)
--  À exécuter UNE fois dans Supabase > SQL Editor, APRÈS catalogue.sql.
--  Ré-exécutable sans risque. Ne supprime aucune donnée.
--
--  Ce que ça change :
--   1. Les prix sont recalculés par le serveur à partir du catalogue (catalogue.sql).
--      Un client qui trafique son panier ne peut plus payer moins : le total enregistré
--      est celui du serveur, et la commande est signalée au personnel (⚠).
--   2. La réduction Saint-Pierre et le minimum de livraison sont recalculés par le serveur.
--   3. Les livraisons du jour sont refusées après 10:30 (heure de Bruxelles).
--   4. Anti-spam : limites par appareil (adresse IP, stockée chiffrée) et globales.
--   5. Codes de suivi et QR générés avec un vrai générateur aléatoire cryptographique.
-- =====================================================================

do $$ begin
  if to_regprocedure('public.menu_catalog()') is null then
    raise exception 'Exécute d''abord supabase/catalogue.sql, puis ce fichier.';
  end if;
end $$;

create extension if not exists pgcrypto with schema extensions;

alter table public.shop_orders add column if not exists check_note text;   -- message pour le personnel (prix corrigés…)
alter table public.shop_orders add column if not exists ip_hash   text;   -- empreinte de l'IP (anti-spam), jamais l'IP en clair
create index if not exists shop_orders_ip on public.shop_orders (ip_hash, created_at);

-- ---------------------------------------------------------------------
--  Code aléatoire (alphabet sans 0/O/1/I), cryptographiquement sûr
-- ---------------------------------------------------------------------
create or replace function public.rand_code(n int) returns text
language sql volatile set search_path = public, extensions as $$
  select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', (get_byte(b, i) % 32) + 1, 1), '' order by i)
    from (select extensions.gen_random_bytes(n) as b) s, generate_series(0, n - 1) i;
$$;

-- ---------------------------------------------------------------------
--  Prix d'une ligne selon le catalogue. Renvoie null si la ligne ne peut pas être vérifiée.
-- ---------------------------------------------------------------------
create or replace function public.price_line(c jsonb, l jsonb) returns numeric
language plpgsql immutable set search_path = public as $$
declare
  v_id text := l->>'id'; p numeric; it jsonb; a jsonb; g text; lab text; x text;
begin
  if v_id is null then return null; end if;

  -- Atelier : viande + pain + suppléments
  if v_id = 'atelier' then
    a := l->'atl';
    if a is null or jsonb_typeof(a) <> 'object' then return null; end if;
    if (c->'atl'->'viande'->>(a->>'viande')) is null or (c->'atl'->'base'->>(a->>'base')) is null then return null; end if;
    p := (c->'atl'->'viande'->>(a->>'viande'))::numeric + (c->'atl'->'base'->>(a->>'base'))::numeric;
    if jsonb_typeof(coalesce(a->'supps','[]')) <> 'array' or jsonb_typeof(coalesce(a->'crud','[]')) <> 'array'
       or jsonb_typeof(coalesce(a->'sauces','[]')) <> 'array' then return null; end if;
    for x in select jsonb_array_elements_text(coalesce(a->'supps','[]')) loop
      if (c->'atl'->'supps'->>x) is null then return null; end if;
      p := p + (c->'atl'->'supps'->>x)::numeric;
    end loop;
    for x in select jsonb_array_elements_text(coalesce(a->'crud','[]')) loop
      if not (c->'atl'->'crud') ? x then return null; end if;
    end loop;
    for x in select jsonb_array_elements_text(coalesce(a->'sauces','[]')) loop
      if not (c->'atl'->'sauces') ? x then return null; end if;
    end loop;
    if jsonb_array_length(coalesce(a->'sauces','[]')) > 2 then return null; end if;
    return p;
  end if;

  -- Boissons et extras de l'Atelier (prix fixe)
  if c->'solo' ? v_id then return (c->'solo'->>v_id)::numeric; end if;

  -- Article de la carte + options choisies
  it := c->'items'->v_id;
  if it is null then return null; end if;
  p := (it->>'p')::numeric;
  if l->'sel' is null then
    -- ancien panier sans le détail des options : vérifiable seulement si l'article n'a pas d'options
    if it->'g' = '{}'::jsonb then return p; end if;
    return null;
  end if;
  if jsonb_typeof(l->'sel') <> 'object' then return null; end if;
  for g in select jsonb_object_keys(l->'sel') loop
    if jsonb_typeof(l->'sel'->g) <> 'array' or it->'g'->g is null then return null; end if;
    for lab in select jsonb_array_elements_text(l->'sel'->g) loop
      if (it->'g'->g->>lab) is null then return null; end if;
      p := p + (it->'g'->g->>lab)::numeric;
    end loop;
  end loop;
  return p;
end $$;

-- ---------------------------------------------------------------------
--  Passer une commande (avec ou sans compte) — version sécurisée
-- ---------------------------------------------------------------------
create or replace function public.place_order(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_name  text := btrim(coalesce(p->>'name', ''));
  v_phone text := btrim(coalesce(p->>'phone', ''));
  v_mode  text := coalesce(p->>'mode', '');
  v_items jsonb := coalesce(p->'items', '[]'::jsonb);
  v_staff boolean := coalesce((p->>'staff')::boolean, false);
  v_now   timestamp := now() at time zone 'Europe/Brussels';
  v_today date := (now() at time zone 'Europe/Brussels')::date;
  v_day   date := coalesce((p->>'day')::date, (now() at time zone 'Europe/Brussels')::date);
  v_ip    text := nullif(btrim(split_part(coalesce(current_setting('request.headers', true)::json->>'x-forwarded-for', ''), ',', 1)), '');
  v_iph   text;
  cat jsonb := public.menu_catalog();
  l jsonb; q int; cu numeric; ex numeric;
  v_out jsonb := '[]'::jsonb; v_notes text[] := '{}';
  v_sub numeric := 0; v_disc numeric := 0; v_total numeric;
  v_num text; v_track text; tries int := 0;
begin
  -- champs
  if length(v_name) not between 1 and 40 then raise exception 'prénom invalide'; end if;
  if length(regexp_replace(v_phone, '\D', '', 'g')) not between 9 and 15 then raise exception 'téléphone invalide'; end if;
  if v_mode not in ('emporter','livraison') then raise exception 'mode invalide'; end if;
  if jsonb_typeof(v_items) <> 'array' or jsonb_array_length(v_items) not between 1 and 60 then raise exception 'panier invalide'; end if;
  if length(v_items::text) > 30000 then raise exception 'panier trop grand'; end if;
  if v_day < v_today or v_day > v_today + 14 then raise exception 'jour invalide'; end if;
  if v_mode = 'livraison' then
    if length(btrim(coalesce(p->>'service',''))) = 0 then raise exception 'service manquant'; end if;
    if v_day = v_today and v_now::time > time '10:30' then raise exception 'livraisons du jour clôturées'; end if;
  end if;

  -- anti-spam
  v_iph := case when v_ip is null then null else encode(extensions.digest('menzili:' || v_ip, 'sha256'), 'hex') end;
  if (select count(*) from shop_orders where phone = v_phone and created_at > now() - interval '10 minutes') >= 6 then
    raise exception 'trop de commandes, réessaie dans quelques minutes';
  end if;
  if v_iph is not null and (select count(*) from shop_orders where ip_hash = v_iph and created_at > now() - interval '10 minutes') >= 20 then
    raise exception 'trop de commandes, réessaie dans quelques minutes';
  end if;
  if (select count(*) from shop_orders where created_at > now() - interval '10 minutes') >= 80 then
    raise exception 'trop de commandes, réessaie dans quelques minutes';
  end if;

  -- prix : recalculés ligne par ligne avec le catalogue
  for l in select * from jsonb_array_elements(v_items) loop
    if jsonb_typeof(l) <> 'object' then raise exception 'panier invalide'; end if;
    q := (l->>'qty')::int;
    if q is null or q < 1 or q > 50 then raise exception 'quantité invalide'; end if;
    cu := round(coalesce((l->>'unit')::numeric, -1), 2);
    if cu < 0 or cu > 300 then raise exception 'prix invalide'; end if;
    ex := public.price_line(cat, l);
    if ex is null then
      v_notes := v_notes || ('Prix à vérifier : ' || left(coalesce(l->>'name', '?'), 40) || ' (' || to_char(cu, 'FM9990.00') || ' €)');
    elsif cu < ex - 0.005 then
      -- prix plus bas que le catalogue : panier trafiqué (ou catalogue pas à jour) → prix du catalogue
      v_notes := v_notes || ('Prix corrigé : ' || left(coalesce(l->>'name', '?'), 40) || ' ' || to_char(cu, 'FM9990.00') || ' → ' || to_char(ex, 'FM9990.00') || ' €');
      cu := ex;
    elsif cu > ex + 0.005 then
      -- prix plus haut que le catalogue : on garde le prix affiché au client, on prévient le personnel
      v_notes := v_notes || ('Catalogue à mettre à jour : ' || left(coalesce(l->>'name', '?'), 40) || ' ' || to_char(cu, 'FM9990.00') || ' € sur le site, ' || to_char(ex, 'FM9990.00') || ' € au catalogue');
    end if;
    -- on ne garde que les champs utiles, textes raccourcis
    v_out := v_out || jsonb_strip_nulls(jsonb_build_object(
      'id', left(l->>'id', 40), 'name', left(coalesce(l->>'name', '?'), 80), 'opts', left(coalesce(l->>'opts', ''), 300),
      'note', left(coalesce(l->>'note', ''), 120), 'unit', cu, 'qty', q,
      'art', case when jsonb_typeof(l->'art') = 'object' then l->'art' end,
      'atl', case when jsonb_typeof(l->'atl') = 'object' then l->'atl' end,
      'sel', case when jsonb_typeof(l->'sel') = 'object' then l->'sel' end));
    v_sub := v_sub + cu * q;
  end loop;

  if v_mode = 'livraison' and v_sub < 15 then raise exception 'minimum de livraison non atteint'; end if;
  if v_staff then v_disc := round(v_sub * 0.10, 2); end if;
  v_total := v_sub - v_disc;
  if abs(v_total - coalesce((p->>'total')::numeric, v_total)) > 0.01 and cardinality(v_notes) = 0 then
    v_notes := v_notes || ('Total recalculé : ' || to_char(v_total, 'FM9990.00') || ' €');
  end if;

  -- numéro court unique sur le jour + code de suivi secret
  loop
    tries := tries + 1;
    v_num := 'M' || case when tries < 40 then (100 + floor(random() * 900))::int::text else (1000 + floor(random() * 9000))::int::text end;
    exit when not exists (select 1 from shop_orders where num = v_num and day = v_day);
  end loop;
  v_track := public.rand_code(16);

  insert into shop_orders (num, track, user_id, mode, day, slot, when_label, name, phone, service, location, note,
                           staff_disc, items, subtotal, discount, total, check_note, ip_hash)
  values (v_num, v_track, auth.uid(), v_mode, v_day, left(p->>'slot', 10), left(p->>'when', 60), v_name, left(v_phone, 30),
          left(nullif(btrim(coalesce(p->>'service','')), ''), 60), left(nullif(btrim(coalesce(p->>'location','')), ''), 80),
          left(nullif(btrim(coalesce(p->>'note','')), ''), 300), v_staff, v_out, v_sub, v_disc, v_total,
          nullif(array_to_string(v_notes, ' · '), ''), v_iph);
  return jsonb_build_object('num', v_num, 'track', v_track, 'total', v_total);
end $$;

-- ---------------------------------------------------------------------
--  QR de points : même fonction, code aléatoire sûr
-- ---------------------------------------------------------------------
create or replace function public.my_qr_token() returns text
language plpgsql volatile security definer set search_path = public as $$
declare t text;
begin
  if auth.uid() is null then raise exception 'non connecté'; end if;
  delete from qr_tokens where user_id = auth.uid() or expires_at < now();
  t := public.rand_code(9);
  insert into qr_tokens(token, user_id, expires_at) values (t, auth.uid(), now() + interval '10 minutes');
  return t;
end $$;

-- ---------------------------------------------------------------------
--  Droits
-- ---------------------------------------------------------------------
revoke all on function public.rand_code(int), public.price_line(jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.place_order(jsonb), public.my_qr_token() from public;
grant execute on function public.place_order(jsonb) to anon, authenticated;
grant execute on function public.my_qr_token() to authenticated;
revoke execute on function public.my_qr_token() from anon;
-- les fonctions du personnel n'ont rien à faire chez les visiteurs non connectés
revoke execute on function public.team_orders(), public.team_set_status(bigint, text), public.team_award_order(bigint, integer) from anon;
