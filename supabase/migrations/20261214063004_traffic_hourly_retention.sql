-- The existing ingestion endpoint stays in place. Enable archive writes only
-- after the migration, UUID backfill and dashboard verification finish.
create table lens_private.traffic_retention (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false
);
insert into lens_private.traffic_retention default values;

create table lens_private.traffic_accepted_events (
  source_event_id uuid primary key,
  event_day date not null
);
create index traffic_accepted_events_day_idx
  on lens_private.traffic_accepted_events (event_day);

create table lens_private.traffic_hourly (
  hour_lima timestamp not null,
  site_id bigint not null,
  camera_id bigint,
  zone text,
  event_type_id bigint not null,
  age text,
  gender text,
  events bigint not null,
  final_fraction_events bigint not null,
  unique nulls not distinct (hour_lima, site_id, camera_id, zone, event_type_id, age, gender)
);

revoke all on lens_private.traffic_retention, lens_private.traffic_accepted_events,
  lens_private.traffic_hourly from public, anon, authenticated;

create function lens_private.claim_traffic_event()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_day date := (new.time at time zone 'America/Lima')::date;
  v_enabled boolean;
begin
  select enabled into strict v_enabled from lens_private.traffic_retention;
  if v_enabled and (new.source_event_id is null or v_day < (clock_timestamp() at time zone 'America/Lima')::date - 89) then
    raise exception using errcode = '22023', message = 'Evento sin identificador o fuera de la ventana de recuperación de Lens.';
  end if;
  if new.source_event_id is null then
    return new;
  end if;

  insert into lens_private.traffic_accepted_events (source_event_id, event_day)
  values (new.source_event_id, v_day)
  on conflict (source_event_id) do nothing;
  if not found then
    return null;
  end if;
  -- The unique insert can wait across midnight for ledger cleanup. Recheck
  -- the calendar before acknowledging a newly claimed UUID.
  if v_enabled and v_day < (clock_timestamp() at time zone 'America/Lima')::date - 89 then
    raise exception using errcode = '22023', message = 'Evento fuera de la ventana de recuperación de Lens.';
  end if;
  return new;
end
$function$;
revoke all on function lens_private.claim_traffic_event() from public, anon, authenticated;
create trigger traffic_claim_source_event
  before insert on public.events for each row execute function lens_private.claim_traffic_event();

-- UUIDs registered before this migration are seeded in repeatable batches.
-- Row locks and DELETE RETURNING ensure the grouped increments use exactly
-- the rows removed in this transaction.
create function lens_private.archive_traffic(p_cutoff timestamptz, p_batch_size integer)
returns integer
language sql
set search_path = ''
as $function$
  with picked as materialized (
    select e.id from public.events e
    where e.time < p_cutoff
      and exists (select 1 from lens_private.traffic_accepted_events a where a.source_event_id = e.source_event_id)
    order by e.time, e.id
    limit p_batch_size for update of e skip locked
  ), moved as (
    delete from public.events e using picked p where e.id = p.id
    returning e.time at time zone 'America/Lima' as local_ts,
      e.site_id, e.camera_id, e.zone, e.event_type_id, e.age, e.gender
  ), buckets as (
    select date_trunc('hour', local_ts) as hour_lima, site_id, camera_id, zone, event_type_id, age, gender,
      count(*) as events,
      count(*) filter (where extract(minute from local_ts) = 59 and extract(second from local_ts) > 59)
        as final_fraction_events
    from moved group by 1, 2, 3, 4, 5, 6, 7
  ), summarized as (
    insert into lens_private.traffic_hourly as h
      (hour_lima, site_id, camera_id, zone, event_type_id, age, gender, events, final_fraction_events)
    select hour_lima, site_id, camera_id, zone, event_type_id, age, gender, events, final_fraction_events
    from buckets order by hour_lima, site_id, camera_id, zone, event_type_id, age, gender
    on conflict (hour_lima, site_id, camera_id, zone, event_type_id, age, gender) do update set
      events = h.events + excluded.events,
      final_fraction_events = h.final_fraction_events + excluded.final_fraction_events
    returning 1
  )
  select count(*)::integer from moved;
$function$;
revoke all on function lens_private.archive_traffic(timestamptz, integer) from public, anon, authenticated;

-- With the dashboard's hour filters, the upper bound is the start of the
-- final second. The archive stores the fractional tail to preserve that bound.
create function lens_private.dashboard_traffic_counts(
  p_start_ts timestamptz, p_end_ts timestamptz, p_sites text[], p_channels text[], p_zones text[],
  p_hour_min integer, p_hour_max integer, p_dows integer[]
)
returns table(local_ts timestamp, camera_id bigint, zone text, event_type text, raw_event_type text,
  age text, gender text, events bigint, archived boolean)
language sql stable
set search_path = ''
as $function$
  with bounds as (
    select p_start_ts at time zone 'America/Lima' as starts, p_end_ts at time zone 'America/Lima' as ends
  ), sites as (
    select s.id from public.sites s where s.name = any(p_sites)
  ), cameras as (
    select c.id from public.cameras c where c.channel = any(p_channels)
  ), traffic as (
    select e.time at time zone 'America/Lima' as local_ts, e.camera_id, e.zone, e.event_type_id,
      e.age, e.gender, 1::bigint as events, false as archived
    from public.events e
    where e.time between p_start_ts and p_end_ts
      and (p_sites is null or e.site_id in (select id from sites))
      and (p_channels is null or e.camera_id in (select id from cameras))
      and (p_zones is null or e.zone = any(p_zones))
    union all
    select h.hour_lima, h.camera_id, h.zone, h.event_type_id, h.age, h.gender,
      h.events - case when b.ends = h.hour_lima + interval '59 minutes 59 seconds'
        then h.final_fraction_events else 0 end, true
    from lens_private.traffic_hourly h cross join bounds b
    where h.hour_lima >= b.starts
      and (h.hour_lima + interval '1 hour' <= b.ends
        or b.ends = h.hour_lima + interval '59 minutes 59 seconds')
      and (p_sites is null or h.site_id in (select id from sites))
      and (p_channels is null or h.camera_id in (select id from cameras))
      and (p_zones is null or h.zone = any(p_zones))
  )
  select t.local_ts, t.camera_id, t.zone, public.dashboard_event_norm(et.code), et.code,
    t.age, t.gender, t.events, t.archived
  from traffic t join public.event_types et on et.id = t.event_type_id
  where t.events > 0
    and (p_hour_min is null or extract(hour from t.local_ts) between p_hour_min and p_hour_max)
    and (p_dows is null or extract(isodow from t.local_ts)::integer - 1 = any(p_dows));
$function$;
revoke all on function lens_private.dashboard_traffic_counts(timestamptz, timestamptz, text[], text[],
  text[], integer, integer, integer[]) from public, anon, authenticated;

create function lens_private.traffic_dates()
returns table(day date)
language sql stable
set search_path = ''
as $function$
  with recursive raw_days(d) as (
    select min((e.time at time zone 'America/Lima')::date) from public.events e
    union all
    select (select min((e.time at time zone 'America/Lima')::date) from public.events e
      where (e.time at time zone 'America/Lima')::date > raw_days.d)
    from raw_days where raw_days.d is not null
  )
  select d from raw_days where d is not null
  union
  select hour_lima::date from lens_private.traffic_hourly;
$function$;
revoke all on function lens_private.traffic_dates() from public, anon, authenticated;


CREATE OR REPLACE FUNCTION public.dashboard_ref_period(p_start_ts timestamp with time zone, p_end_ts timestamp with time zone, p_mode text DEFAULT 'prev-period'::text)
 RETURNS TABLE(ref_start_ts timestamp with time zone, ref_end_ts timestamp with time zone, ref_start text, ref_end text, ref_days integer, cur_days integer, ref_label text, found boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET statement_timeout TO '5s'
 SET plan_cache_mode TO 'force_custom_plan'
 SET search_path TO ''
AS $function$
  WITH valid_days AS MATERIALIZED (
    SELECT day AS d FROM lens_private.traffic_dates()
  ), cur AS (
    SELECT MIN(d) AS d0, MAX(d) AS d1, COUNT(*)::int AS n
    FROM valid_days
    WHERE d BETWEEN (p_start_ts AT TIME ZONE 'America/Lima')::date
                AND (p_end_ts   AT TIME ZONE 'America/Lima')::date
  ), prev AS (
    SELECT d
    FROM valid_days, cur
    WHERE cur.d0 IS NOT NULL
      AND d < cur.d0
      AND CASE p_mode
            WHEN 'same-dow' THEN
              extract(isodow FROM d) = extract(isodow FROM cur.d0)
            WHEN 'prev-month' THEN
              date_trunc('month', d) = (
                SELECT MAX(date_trunc('month', vd.d))
                FROM valid_days vd
                WHERE vd.d < date_trunc('month', cur.d0)::date
              )
            ELSE true
          END
    ORDER BY d DESC
    LIMIT CASE p_mode
            WHEN 'prev-day'   THEN 1
            WHEN 'same-dow'   THEN 1
            WHEN 'prev-month' THEN 400
            ELSE (SELECT GREATEST(n, 1) FROM cur)
          END
  ), agg AS (
    SELECT MIN(d) AS r0, MAX(d) AS r1, COUNT(*)::int AS rn
    FROM prev
  )
  SELECT
    (agg.r0::timestamp AT TIME ZONE 'America/Lima'),
    ((agg.r1 + 1)::timestamp - INTERVAL '1 second') AT TIME ZONE 'America/Lima',
    to_char(agg.r0, 'YYYY-MM-DD'),
    to_char(agg.r1, 'YYYY-MM-DD'),
    COALESCE(agg.rn, 0),
    COALESCE((SELECT n FROM cur), 0),
    CASE
      WHEN agg.r0 IS NULL  THEN 'sin período de referencia'
      WHEN agg.r0 = agg.r1 THEN to_char(agg.r0, 'DD/MM/YYYY')
      ELSE to_char(agg.r0, 'DD/MM') || ' – ' || to_char(agg.r1, 'DD/MM/YYYY')
    END,
    (agg.r0 IS NOT NULL)
  FROM agg;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_overview(p_start_ts timestamp with time zone, p_end_ts timestamp with time zone, p_sites text[] DEFAULT NULL::text[], p_channels text[] DEFAULT NULL::text[], p_zones text[] DEFAULT NULL::text[], p_hour_min integer DEFAULT 0, p_hour_max integer DEFAULT 23, p_dows integer[] DEFAULT NULL::integer[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET statement_timeout TO '30s'
 SET plan_cache_mode TO 'force_custom_plan'
 SET search_path TO ''
AS $function$
  WITH traffic AS MATERIALIZED (
    SELECT * FROM lens_private.dashboard_traffic_counts(p_start_ts, p_end_ts, p_sites, p_channels, p_zones, p_hour_min, p_hour_max, p_dows)
  ), g AS (
    SELECT t.local_ts::date AS local_date, extract(isodow FROM t.local_ts)::integer - 1 AS dow,
      extract(hour FROM t.local_ts)::integer AS hour, t.zone, t.events AS n, t.event_type, c.channel
    FROM traffic t LEFT JOIN public.cameras c ON c.id = t.camera_id
  ), ut AS (
    -- Tracks únicos: no se puede derivar del grano, va en pasada angosta.
    -- Solo enter/exit, igual que dashboard_kpi_enter_exit — contar todos los
    -- tipos inflaría el número.
    SELECT COUNT(DISTINCT e.track_id)::bigint AS n
    FROM public.events e
    WHERE e.time >= p_start_ts
      AND e.time <= p_end_ts
      AND e.event_type_id IN (SELECT id FROM public.event_types WHERE public.dashboard_event_norm(code) IN ('enter','exit'))
      AND (p_sites    IS NULL OR e.site_id   IN (SELECT id FROM public.sites   WHERE name    = ANY(p_sites)))
      AND (p_channels IS NULL OR e.camera_id IN (SELECT id FROM public.cameras WHERE channel = ANY(p_channels)))
      AND (p_zones    IS NULL OR e.zone      = ANY(p_zones))
      AND (p_hour_min IS NULL OR extract(hour FROM (e.time AT TIME ZONE 'America/Lima'))::int
           BETWEEN p_hour_min AND p_hour_max)
      AND (p_dows IS NULL OR
           (extract(isodow FROM (e.time AT TIME ZONE 'America/Lima'))::int - 1) = ANY(p_dows))
  ), nd AS (
    SELECT GREATEST(COUNT(DISTINCT local_date), 1)::int AS days FROM g
  ), kpi AS (
    SELECT
      COALESCE(SUM(n) FILTER (WHERE event_type = 'enter'),   0)::bigint AS enters,
      COALESCE(SUM(n) FILTER (WHERE event_type = 'exit'),    0)::bigint AS exits,
      COALESCE(SUM(n) FILTER (WHERE event_type = 'visitor'), 0)::bigint AS visitors,
      COALESCE(SUM(n) FILTER (WHERE event_type = 'pasante'), 0)::bigint AS pasantes,
      CASE WHEN EXISTS (SELECT 1 FROM traffic WHERE archived) THEN NULL ELSE (SELECT n FROM ut) END AS unique_tracks
    FROM g
  ), hourly AS (
    SELECT hour, event_type, SUM(n)::int AS count
    FROM g
    WHERE event_type IN ('enter','exit','visitor','pasante')
    GROUP BY 1, 2
  ), hourly_avg AS (
    SELECT hour, event_type,
           ROUND(count::numeric / (SELECT days FROM nd))::int AS count
    FROM hourly
  ), conv AS (
    -- Conversión sobre el promedio diario, igual que computeConversionFromHourly(hourlyAvg)
    SELECT
      hour,
      COALESCE(SUM(count) FILTER (WHERE event_type = 'pasante'), 0)::int AS pasantes,
      COALESCE(SUM(count) FILTER (WHERE event_type = 'visitor'), 0)::int AS visitors,
      COALESCE(SUM(count) FILTER (WHERE event_type = 'enter'),   0)::int AS enters
    FROM hourly_avg
    WHERE event_type IN ('enter','visitor','pasante')
    GROUP BY 1
  ), zones AS (
    SELECT zone, event_type, SUM(n)::bigint AS count
    FROM g WHERE zone IS NOT NULL
    GROUP BY 1, 2
  ), channels AS (
    SELECT channel, event_type, SUM(n)::bigint AS count
    FROM g WHERE channel IS NOT NULL
    GROUP BY 1, 2
  ), dow_days AS (
    SELECT dow, COUNT(DISTINCT local_date)::int AS n_days
    FROM g GROUP BY 1
  ), heat AS (
    SELECT
      t.dow, t.hour,
      ROUND(t.total::numeric / GREATEST(d.n_days, 1))::int AS count
    FROM (
      SELECT dow, hour, SUM(n)::int AS total
      FROM g WHERE event_type = 'enter'
      GROUP BY 1, 2
    ) t
    JOIN dow_days d ON d.dow = t.dow
  ), tiz AS (
    -- Percentiles: requieren las filas crudas, así que va en pasada aparte.
    SELECT
      COALESCE(e.zone, 'sin zona')                                       AS zone,
      COUNT(*)::bigint                                                   AS count,
      ROUND(AVG(e.dwell_sec)::numeric, 2)                                AS avg_s,
      PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY e.dwell_sec)::numeric  AS median_s,
      PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY e.dwell_sec)::numeric  AS p90_s
    FROM public.events e
    WHERE e.time >= p_start_ts
      AND e.time <= p_end_ts
      AND e.event_type_id IN (SELECT id FROM public.event_types WHERE public.dashboard_event_norm(code) = 'visit')
      AND e.dwell_sec IS NOT NULL
      AND (p_sites    IS NULL OR e.site_id   IN (SELECT id FROM public.sites   WHERE name    = ANY(p_sites)))
      AND (p_channels IS NULL OR e.camera_id IN (SELECT id FROM public.cameras WHERE channel = ANY(p_channels)))
      AND (p_zones    IS NULL OR e.zone      = ANY(p_zones))
      AND (p_hour_min IS NULL OR extract(hour FROM (e.time AT TIME ZONE 'America/Lima'))::int
           BETWEEN p_hour_min AND p_hour_max)
      AND (p_dows IS NULL OR
           (extract(isodow FROM (e.time AT TIME ZONE 'America/Lima'))::int - 1) = ANY(p_dows))
    GROUP BY 1
  )
  SELECT jsonb_build_object(
    'kpis', jsonb_build_object(
      'enters',         k.enters,
      'exits',          k.exits,
      'net',            k.enters - k.exits,
      'unique_tracks',  k.unique_tracks,
      'days',           (SELECT days FROM nd),
      'enters_per_day', ROUND(k.enters::numeric / (SELECT days FROM nd), 1),
      'exits_per_day',  ROUND(k.exits::numeric  / (SELECT days FROM nd), 1)
    ),
    'totals', jsonb_build_object(
      'visitors', k.visitors,
      'pasantes', k.pasantes,
      'conv', CASE WHEN k.pasantes > 0
                   THEN ROUND(k.visitors::numeric / k.pasantes * 100, 1)
                   ELSE NULL END
    ),
    'hourly', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('hour', hour, 'event_type', event_type, 'count', count)
                       ORDER BY hour, event_type) FROM hourly), '[]'::jsonb),
    'hourly_avg', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('hour', hour, 'event_type', event_type, 'count', count)
                       ORDER BY hour, event_type) FROM hourly_avg), '[]'::jsonb),
    'conversion', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'hour', hour, 'pasantes', pasantes, 'visitors', visitors, 'enters', enters,
               'conv_enter_pct',   CASE WHEN pasantes > 0 THEN ROUND(enters::numeric   / pasantes * 100, 1) ELSE 0 END,
               'conv_visitor_pct', CASE WHEN pasantes > 0 THEN ROUND(visitors::numeric / pasantes * 100, 1) ELSE 0 END
             ) ORDER BY hour) FROM conv), '[]'::jsonb),
    'zones', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('zone', zone, 'event_type', event_type, 'count', count)
                       ORDER BY count DESC) FROM zones), '[]'::jsonb),
    'channels', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('channel', channel, 'event_type', event_type, 'count', count)
                       ORDER BY count DESC) FROM channels), '[]'::jsonb),
    'heatmap', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('dow', dow, 'hour', hour, 'count', count)
                       ORDER BY dow, hour) FROM heat), '[]'::jsonb),
    'tiz', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('zone', zone, 'count', count, 'avg_s', avg_s,
                                          'median_s', median_s, 'p90_s', p90_s)
                       ORDER BY count DESC) FROM tiz), '[]'::jsonb)
  )
  FROM kpi k;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_comparison_period(p_start_ts timestamp with time zone, p_end_ts timestamp with time zone, p_sites text[] DEFAULT NULL::text[], p_channels text[] DEFAULT NULL::text[], p_zones text[] DEFAULT NULL::text[], p_hour_min integer DEFAULT 0, p_hour_max integer DEFAULT 23, p_dows integer[] DEFAULT NULL::integer[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET statement_timeout TO '20s'
 SET plan_cache_mode TO 'force_custom_plan'
 SET search_path TO ''
AS $function$
  WITH base AS MATERIALIZED (
    SELECT local_ts::date AS local_date, extract(hour FROM local_ts)::integer AS hour,
      event_type, events, archived
    FROM lens_private.dashboard_traffic_counts(p_start_ts, p_end_ts, p_sites, p_channels, p_zones, p_hour_min, p_hour_max, p_dows)
  ), ut AS (
    -- Tracks únicos: no se puede derivar del grano, va en pasada angosta.
    -- Solo enter/exit, igual que dashboard_kpi_enter_exit — contar todos los
    -- tipos inflaría el número.
    SELECT COUNT(DISTINCT e.track_id)::bigint AS n
    FROM public.events e
    WHERE e.time >= p_start_ts
      AND e.time <= p_end_ts
      AND e.event_type_id IN (SELECT id FROM public.event_types WHERE public.dashboard_event_norm(code) IN ('enter','exit'))
      AND (p_sites    IS NULL OR e.site_id   IN (SELECT id FROM public.sites   WHERE name    = ANY(p_sites)))
      AND (p_channels IS NULL OR e.camera_id IN (SELECT id FROM public.cameras WHERE channel = ANY(p_channels)))
      AND (p_zones    IS NULL OR e.zone      = ANY(p_zones))
      AND (p_hour_min IS NULL OR extract(hour FROM (e.time AT TIME ZONE 'America/Lima'))::int
           BETWEEN p_hour_min AND p_hour_max)
      AND (p_dows IS NULL OR
           (extract(isodow FROM (e.time AT TIME ZONE 'America/Lima'))::int - 1) = ANY(p_dows))
  ), nd AS (
    SELECT GREATEST(COUNT(DISTINCT local_date), 1)::int AS days
    FROM base
  ), kpi AS (
    SELECT
      COALESCE(SUM(events) FILTER (WHERE event_type = 'enter'), 0)::bigint AS enters,
      COALESCE(SUM(events) FILTER (WHERE event_type = 'exit'), 0)::bigint AS exits,
      COALESCE(SUM(events) FILTER (WHERE event_type = 'visitor'), 0)::bigint AS visitors,
      COALESCE(SUM(events) FILTER (WHERE event_type = 'pasante'), 0)::bigint AS pasantes,
      CASE WHEN EXISTS (SELECT 1 FROM base WHERE archived) THEN NULL ELSE (SELECT n FROM ut) END AS unique_tracks
    FROM base
  ), hourly AS (
    SELECT hour, event_type, SUM(events)::int AS count
    FROM base
    WHERE event_type IN ('enter', 'exit', 'visitor', 'pasante')
    GROUP BY hour, event_type
  ), hourly_avg AS (
    SELECT
      h.hour,
      h.event_type,
      ROUND(h.count::numeric / (SELECT days FROM nd))::int AS count
    FROM hourly h
  ), conv AS (
    SELECT
      h.hour,
      COALESCE(SUM(h.count) FILTER (WHERE h.event_type = 'pasante'), 0)::int AS pasantes,
      COALESCE(SUM(h.count) FILTER (WHERE h.event_type = 'visitor'), 0)::int AS visitors,
      COALESCE(SUM(h.count) FILTER (WHERE h.event_type = 'enter'), 0)::int AS enters
    FROM hourly_avg h
    GROUP BY h.hour
  )
  SELECT jsonb_build_object(
    'kpis', jsonb_build_object(
      'enters', k.enters,
      'exits', k.exits,
      'net', k.enters - k.exits,
      'unique_tracks', k.unique_tracks,
      'days', (SELECT days FROM nd),
      'enters_per_day', ROUND(k.enters::numeric / (SELECT days FROM nd), 1),
      'exits_per_day', ROUND(k.exits::numeric / (SELECT days FROM nd), 1)
    ),
    'totals', jsonb_build_object(
      'visitors', k.visitors,
      'pasantes', k.pasantes,
      'conv', CASE WHEN k.pasantes > 0
        THEN ROUND(k.visitors::numeric / k.pasantes * 100, 1)
        ELSE NULL
      END
    ),
    'hourly', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'hour', h.hour, 'event_type', h.event_type, 'count', h.count
      ) ORDER BY h.hour, h.event_type)
      FROM hourly h
    ), '[]'::jsonb),
    'hourly_avg', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'hour', h.hour, 'event_type', h.event_type, 'count', h.count
      ) ORDER BY h.hour, h.event_type)
      FROM hourly_avg h
    ), '[]'::jsonb),
    'conversion', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'hour', c.hour,
        'pasantes', c.pasantes,
        'visitors', c.visitors,
        'enters', c.enters,
        'conv_enter_pct', CASE WHEN c.pasantes > 0
          THEN ROUND(c.enters::numeric / c.pasantes * 100, 1) ELSE 0 END,
        'conv_visitor_pct', CASE WHEN c.pasantes > 0
          THEN ROUND(c.visitors::numeric / c.pasantes * 100, 1) ELSE 0 END
      ) ORDER BY c.hour)
      FROM conv c
    ), '[]'::jsonb),
    'zones', '[]'::jsonb,
    'channels', '[]'::jsonb,
    'heatmap', '[]'::jsonb,
    'tiz', '[]'::jsonb
  )
  FROM kpi k;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_data_days(p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date)
 RETURNS TABLE(day text, events bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET statement_timeout TO '20s'
 SET plan_cache_mode TO 'force_custom_plan'
 SET search_path TO ''
AS $function$
  WITH daily AS (
    SELECT (time AT TIME ZONE 'America/Lima')::date AS d, count(*) AS n
    FROM public.events
    WHERE (p_from IS NULL OR time >= p_from::timestamp AT TIME ZONE 'America/Lima')
      AND (p_to IS NULL OR time < (p_to + 1)::timestamp AT TIME ZONE 'America/Lima')
    GROUP BY 1
    UNION ALL
    SELECT hour_lima::date, sum(h.events)::bigint
    FROM lens_private.traffic_hourly h
    WHERE (p_from IS NULL OR hour_lima >= p_from::timestamp)
      AND (p_to IS NULL OR hour_lima < (p_to + 1)::timestamp)
    GROUP BY 1
  )
  SELECT to_char(d, 'YYYY-MM-DD'), sum(n)::bigint FROM daily GROUP BY d ORDER BY d;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_filter_options()
 RETURNS TABLE(sites text[], channels text[], zones text[], min_date text, max_date text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET statement_timeout TO '10s'
 SET search_path TO ''
AS $function$
  WITH RECURSIVE zone_values(zone) AS (
    -- PostgreSQL does not have a native loose index scan. Jump to the next
    -- distinct value so two zones require only a few B-tree probes instead of
    -- walking every events row in idx_events_zone.
    SELECT MIN(e.zone)
    FROM public.events e
    WHERE e.zone IS NOT NULL

    UNION ALL

    SELECT (
      SELECT MIN(e.zone)
      FROM public.events e
      WHERE e.zone > z.zone
    )
    FROM zone_values z
    WHERE z.zone IS NOT NULL
  ), site_options AS (
    SELECT COALESCE(array_agg(s.name ORDER BY s.name), ARRAY[]::text[]) AS values
    FROM public.sites s
    WHERE EXISTS (
      SELECT 1
      FROM public.events e
      WHERE e.site_id = s.id
    ) OR EXISTS (SELECT 1 FROM lens_private.traffic_hourly h WHERE h.site_id = s.id)
  ), channel_options AS (
    SELECT COALESCE(array_agg(c.channel ORDER BY c.channel), ARRAY[]::text[]) AS values
    FROM public.cameras c
    WHERE EXISTS (
      SELECT 1
      FROM public.events e
      WHERE e.camera_id = c.id
    ) OR EXISTS (SELECT 1 FROM lens_private.traffic_hourly h WHERE h.camera_id = c.id)
  ), zone_options AS (
    SELECT COALESCE(
      array_agg(z.zone ORDER BY z.zone) FILTER (WHERE z.zone IS NOT NULL),
      ARRAY[]::text[]
    ) AS values
    FROM (SELECT zone FROM zone_values UNION SELECT zone FROM lens_private.traffic_hourly) z
  ), bounds AS (
    SELECT
      least((SELECT e.time FROM public.events e ORDER BY e.time LIMIT 1),
        (SELECT min(hour_lima) AT TIME ZONE 'America/Lima' FROM lens_private.traffic_hourly)) AS min_time,
      greatest((SELECT e.time FROM public.events e ORDER BY e.time DESC LIMIT 1),
        (SELECT max(hour_lima) AT TIME ZONE 'America/Lima' FROM lens_private.traffic_hourly)) AS max_time
  )
  SELECT
    s.values,
    c.values,
    z.values,
    to_char(b.min_time AT TIME ZONE 'America/Lima', 'YYYY-MM-DD'),
    to_char(b.max_time AT TIME ZONE 'America/Lima', 'YYYY-MM-DD')
  FROM site_options s
  CROSS JOIN channel_options c
  CROSS JOIN zone_options z
  CROSS JOIN bounds b;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_daily_totals(p_start_ts timestamp with time zone, p_end_ts timestamp with time zone, p_sites text[] DEFAULT NULL::text[], p_channels text[] DEFAULT NULL::text[], p_zones text[] DEFAULT NULL::text[], p_hour_min integer DEFAULT 0, p_hour_max integer DEFAULT 23, p_dows integer[] DEFAULT NULL::integer[])
 RETURNS TABLE(date text, enters bigint, exits bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT to_char(local_ts::date, 'YYYY-MM-DD') AS date,
    COALESCE(SUM(events) FILTER (WHERE raw_event_type='enter'), 0)::bigint AS enters,
    COALESCE(SUM(events) FILTER (WHERE raw_event_type='exit'), 0)::bigint AS exits
  FROM lens_private.dashboard_traffic_counts(p_start_ts, p_end_ts, p_sites, p_channels, p_zones, p_hour_min, p_hour_max, p_dows)
  WHERE raw_event_type IN ('enter', 'exit') AND p_hour_min IS NOT NULL AND p_hour_max IS NOT NULL
  GROUP BY local_ts::date ORDER BY local_ts::date;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_daily_trend(p_start_ts timestamp with time zone, p_end_ts timestamp with time zone, p_sites text[] DEFAULT NULL::text[], p_channels text[] DEFAULT NULL::text[], p_zones text[] DEFAULT NULL::text[], p_hour_min integer DEFAULT 0, p_hour_max integer DEFAULT 23, p_dows integer[] DEFAULT NULL::integer[])
 RETURNS TABLE(date text, enters bigint, pasantes bigint, conv numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT to_char(local_ts::date, 'YYYY-MM-DD') AS date,
    COALESCE(SUM(events) FILTER (WHERE raw_event_type='enter'), 0)::bigint AS enters,
    COALESCE(SUM(events) FILTER (WHERE raw_event_type='pasante'), 0)::bigint AS pasantes,
    ROUND((SUM(events) FILTER (WHERE raw_event_type='enter'))::numeric
      / NULLIF(SUM(events) FILTER (WHERE raw_event_type='pasante'), 0) * 100, 1) AS conv
  FROM lens_private.dashboard_traffic_counts(p_start_ts, p_end_ts, p_sites, p_channels, p_zones, p_hour_min, p_hour_max, p_dows)
  WHERE raw_event_type IN ('enter', 'pasante') AND p_hour_min IS NOT NULL AND p_hour_max IS NOT NULL
  GROUP BY local_ts::date ORDER BY local_ts::date;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_attrs_breakdown(p_start_ts timestamp with time zone, p_end_ts timestamp with time zone, p_sites text[] DEFAULT NULL::text[], p_channels text[] DEFAULT NULL::text[], p_zones text[] DEFAULT NULL::text[], p_hour_min integer DEFAULT 0, p_hour_max integer DEFAULT 23, p_dows integer[] DEFAULT NULL::integer[], p_granularity text DEFAULT 'day'::text)
 RETURNS TABLE(bucket text, age text, gender text, count bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET statement_timeout TO '15s'
 SET plan_cache_mode TO 'force_custom_plan'
 SET search_path TO ''
AS $function$
  WITH base AS MATERIALIZED (
    SELECT local_ts, lower(btrim(age)) AS a, lower(btrim(gender)) AS g, events
    FROM lens_private.dashboard_traffic_counts(p_start_ts, p_end_ts, p_sites, p_channels, p_zones, p_hour_min, p_hour_max, p_dows)
    WHERE event_type = 'enter'
  )
  SELECT
    CASE WHEN p_granularity = 'hour'
      THEN to_char(local_ts, 'HH24')
      ELSE to_char(local_ts, 'YYYY-MM-DD')
    END AS bucket,
    CASE
      WHEN a LIKE '%nino%' OR a LIKE '%niño%' OR a LIKE '%child%' THEN 'nino'
      WHEN a LIKE '%adult%' OR a LIKE '%joven%' OR a LIKE '%mayor%'
        OR a LIKE '%young%' OR a LIKE '%senior%' THEN 'adulto'
      ELSE NULL
    END AS age,
    CASE
      WHEN g IN ('hombre', 'm', 'male', 'man') THEN 'hombre'
      WHEN g IN ('mujer', 'f', 'female', 'woman') THEN 'mujer'
      ELSE NULL
    END AS gender,
    SUM(events)::bigint AS count
  FROM base
  GROUP BY 1, 2, 3
  ORDER BY 1, 2, 3;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_gender_age_filtered(p_start_ts timestamp with time zone, p_end_ts timestamp with time zone, p_sites text[] DEFAULT NULL::text[], p_channels text[] DEFAULT NULL::text[], p_zones text[] DEFAULT NULL::text[], p_hour_min integer DEFAULT 0, p_hour_max integer DEFAULT 23, p_dows integer[] DEFAULT NULL::integer[], p_event_types text[] DEFAULT ARRAY['enter'::text])
 RETURNS TABLE(dimension text, value text, count bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
 SET statement_timeout TO '20s'
AS $function$
  with filtered as materialized (
    select * from lens_private.dashboard_traffic_counts(p_start_ts, p_end_ts, p_sites, p_channels, p_zones, p_hour_min, p_hour_max, p_dows) f
    where f.event_type = any(p_event_types)
  )
  select v.dimension, v.value, sum(f.events)::bigint
  from filtered f cross join lateral (values ('gender'::text, f.gender), ('age'::text, f.age)) v(dimension,value)
  where v.value is not null
    and (v.dimension <> 'gender' or v.value <> 'genero_no_detectado')
    and (v.dimension <> 'age' or v.value <> 'edad_no_detectada')
  group by v.dimension,v.value order by v.dimension,sum(f.events) desc;
$function$;

CREATE OR REPLACE FUNCTION public.prune_operational_data(p_keep_months integer DEFAULT 3, p_batch_size integer DEFAULT 20000)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_cutoff timestamptz;
  v_events_deleted integer := 0;
  v_alerts_deleted integer := 0;
  v_node_metrics_deleted integer := 0;
  v_node_alerts_deleted integer := 0;
  v_alert_log_deleted integer := 0;
  v_keepalive_deleted integer := 0;
  v_more_events boolean := false;
  v_more_alerts boolean := false;
begin
  if p_keep_months < 1 or p_keep_months > 120 then
    raise exception using errcode = '22023',
      message = 'p_keep_months debe estar entre 1 y 120';
  end if;
  if p_batch_size < 1 or p_batch_size > 50000 then
    raise exception using errcode = '22023',
      message = 'p_batch_size debe estar entre 1 y 50000';
  end if;

  v_cutoff := clock_timestamp() - make_interval(months => p_keep_months);

  if (select enabled from lens_private.traffic_retention) then
    v_events_deleted := lens_private.archive_traffic(
      (((clock_timestamp() at time zone 'America/Lima')::date - 29)::timestamp at time zone 'America/Lima'),
      p_batch_size
    );
    with expired_ids as (
      select a.source_event_id from lens_private.traffic_accepted_events a
      where a.event_day < (clock_timestamp() at time zone 'America/Lima')::date - 89
        and not exists (select 1 from public.events e where e.source_event_id = a.source_event_id)
      order by a.event_day, a.source_event_id limit p_batch_size
    )
    delete from lens_private.traffic_accepted_events a using expired_ids e
    where a.source_event_id = e.source_event_id;
  else
    with expired as materialized (
      select id from public.events where time < v_cutoff
      order by time, id limit p_batch_size for update skip locked
    ), deleted as (
      delete from public.events target using expired
      where target.id = expired.id returning target.id
    ) select count(*)::integer into v_events_deleted from deleted;
  end if;

  with expired as materialized (
    select id from public.shoplifting_alerts where occurred_at < v_cutoff
    order by occurred_at, id limit p_batch_size for update skip locked
  ), deleted as (
    delete from public.shoplifting_alerts target using expired
    where target.id = expired.id returning target.id
  ) select count(*)::integer into v_alerts_deleted from deleted;

  -- El panel técnico normalmente conserva sólo 30 días, pero este límite de
  -- seguridad garantiza que nunca supere tres meses si la función secundaria falla.
  with expired as materialized (
    select id from public.edge_node_metrics where sampled_at < v_cutoff
    order by sampled_at, id limit p_batch_size for update skip locked
  ), deleted as (
    delete from public.edge_node_metrics target using expired
    where target.id = expired.id returning target.id
  ) select count(*)::integer into v_node_metrics_deleted from deleted;

  -- Nunca se elimina una incidencia todavía abierta.
  with expired as materialized (
    select id from public.edge_node_alerts
    where resolved_at is not null and resolved_at < v_cutoff
    order by resolved_at, id limit p_batch_size for update skip locked
  ), deleted as (
    delete from public.edge_node_alerts target using expired
    where target.id = expired.id returning target.id
  ) select count(*)::integer into v_node_alerts_deleted from deleted;

  with expired as materialized (
    select id from public.alert_log where sent_at < v_cutoff
    order by sent_at, id limit p_batch_size for update skip locked
  ), deleted as (
    delete from public.alert_log target using expired
    where target.id = expired.id returning target.id
  ) select count(*)::integer into v_alert_log_deleted from deleted;

  with expired as materialized (
    select id from public.keepalive where ping_at < v_cutoff
    order by ping_at, id limit p_batch_size for update skip locked
  ), deleted as (
    delete from public.keepalive target using expired
    where target.id = expired.id returning target.id
  ) select count(*)::integer into v_keepalive_deleted from deleted;

  select exists(select 1 from public.events where time < case
    when (select enabled from lens_private.traffic_retention)
      then (((clock_timestamp() at time zone 'America/Lima')::date - 29)::timestamp at time zone 'America/Lima')
    else v_cutoff end)
    into v_more_events;
  select exists(
    select 1 from public.shoplifting_alerts where occurred_at < v_cutoff
  ) into v_more_alerts;

  return jsonb_build_object(
    'cutoff', v_cutoff,
    'events_deleted', v_events_deleted,
    'shoplifting_alerts_deleted', v_alerts_deleted,
    'edge_node_metrics_deleted', v_node_metrics_deleted,
    'edge_node_alerts_deleted', v_node_alerts_deleted,
    'alert_log_deleted', v_alert_log_deleted,
    'keepalive_deleted', v_keepalive_deleted,
    'more_expired_events', v_more_events,
    'more_expired_shoplifting_alerts', v_more_alerts
  );
end;
$function$;
