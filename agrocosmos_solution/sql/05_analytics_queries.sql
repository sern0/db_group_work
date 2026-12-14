-- =============================================================================
-- Агрокосмос: PostgreSQL для автономной оранжереи
-- 05_analytics_queries.sql — аналитические и управленческие запросы (Q1–Q8)
-- =============================================================================

SET search_path TO agrocosmos, public;

-- -----------------------------------------------------------------------------
-- Q1: Текущий остаток каждого ресурса по модулю
-- -----------------------------------------------------------------------------
SELECT
    module_name                                   AS "Модуль",
    resource_name                                 AS "Ресурс",
    unit                                          AS "Ед.",
    total_supplied                                AS "Поступило всего",
    total_consumed                                AS "Израсходовано всего",
    current_balance                               AS "Текущий остаток",
    table_balance                                 AS "Контрольный остаток",
    ROUND(
        CASE WHEN total_supplied > 0
             THEN (current_balance / total_supplied) * 100
             ELSE 0 END, 1
    )                                             AS "Доля остатка, %"
FROM v_module_resource_balance
ORDER BY
    CASE WHEN total_supplied > 0 THEN current_balance / total_supplied ELSE 0 END ASC,
    module_name,
    resource_name;

-- -----------------------------------------------------------------------------
-- Q2: Культуры с наибольшим потреблением воды за период
-- -----------------------------------------------------------------------------
SELECT
    RANK() OVER (
        ORDER BY SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END) DESC
    )                                             AS "Место",
    cr.name                                       AS "Культура",
    COUNT(DISTINCT gc.cycle_id)                   AS "Циклов в периоде",
    COUNT(c.consumption_id) FILTER (WHERE c.consumption_type = 'usage') AS "Операций полива",
    SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END) AS "Расход воды, л",
    ROUND(
        SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)
        / NULLIF(COUNT(DISTINCT (gc.cycle_id, (c.occurred_at AT TIME ZONE 'UTC')::date)), 0),
        3
    )                                             AS "Средний полив, л/сут",
    ROUND(
        SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END) * 100.0
        / SUM(SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)) OVER (),
        1
    )                                             AS "Доля в общем расходе, %"
FROM consumptions c
JOIN resources r      ON r.resource_id = c.resource_id
JOIN growth_cycles gc ON gc.cycle_id = c.cycle_id
JOIN crops cr         ON cr.crop_id = gc.crop_id
WHERE c.status = 'posted'
  AND r.code = 'WATER'
  AND c.occurred_at >= '2026-10-20 00:00:00+00'::timestamptz
  AND c.occurred_at <  '2026-11-19 00:00:00+00'::timestamptz
GROUP BY cr.crop_id, cr.name
ORDER BY "Расход воды, л" DESC;

-- -----------------------------------------------------------------------------
-- Q3: Зоны с наибольшим количеством зафиксированных отклонений и эпизодов нарушения
-- -----------------------------------------------------------------------------
SELECT
    m.name                                                                AS "Модуль",
    z.code                                                                AS "Зона",
    z.section                                                             AS "Секция",
    COUNT(DISTINCT d.episode_id)                                          AS "Эпизодов нарушения",
    COUNT(d.deviation_id)                                                 AS "Показаний вне нормы",
    COUNT(d.deviation_id) FILTER (WHERE d.severity = 'critical')          AS "Критических замеров",
    COUNT(d.deviation_id) FILTER (WHERE d.severity = 'warning')           AS "Предупреждений",
    STRING_AGG(DISTINCT st.channel_name, ', ' ORDER BY st.channel_name)   AS "Проблемные каналы",
    MIN(r.measured_at)                                                    AS "Первое отклонение (UTC)",
    MAX(r.measured_at)                                                    AS "Последнее отклонение (UTC)"
FROM deviations d
JOIN readings r      ON r.reading_id = d.reading_id
JOIN sensors s       ON s.sensor_id = r.sensor_id
JOIN sensor_types st ON st.sensor_type_id = s.sensor_type_id
JOIN zones z         ON z.zone_id = s.zone_id
JOIN modules m       ON m.module_id = z.module_id
GROUP BY m.module_id, m.name, z.zone_id, z.code, z.section
ORDER BY COUNT(DISTINCT d.episode_id) DESC,
         COUNT(d.deviation_id) DESC,
         COUNT(d.deviation_id) FILTER (WHERE d.severity = 'critical') DESC,
         z.code;

-- -----------------------------------------------------------------------------
-- Q4: Циклы выращивания под риском нехватки ресурсов до окончания цикла
-- -----------------------------------------------------------------------------
WITH ref_date AS (
    SELECT COALESCE((MAX(occurred_at) AT TIME ZONE 'UTC')::date, CURRENT_DATE) AS as_of_date
    FROM consumptions
    WHERE status = 'posted'
),
active_cycle_need AS (
    SELECT
        gc.cycle_id,
        gc.lot_code,
        m.module_id,
        m.name                                                    AS module_name,
        z.code                                                    AS zone_code,
        cr.name                                                   AS crop_name,
        r.resource_id,
        r.name                                                    AS resource_name,
        r.unit,
        r.min_reserve_days,
        GREATEST(
            1,
            (gc.start_date + gc.planned_duration_days) - rd.as_of_date
        )                                                         AS remaining_days,
        COALESCE(
            (
                SELECT SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)
                       / NULLIF(COUNT(DISTINCT (c.occurred_at AT TIME ZONE 'UTC')::date), 0)
                FROM consumptions c
                WHERE c.cycle_id = gc.cycle_id
                  AND c.resource_id = r.resource_id
                  AND c.status = 'posted'
            ),
            crn.planned_daily_qty
        )::NUMERIC(10,3)                                          AS daily_burn_qty
    FROM growth_cycles gc
    CROSS JOIN ref_date rd
    JOIN zones z                 ON z.zone_id = gc.zone_id
    JOIN modules m               ON m.module_id = gc.module_id
    JOIN crops cr                ON cr.crop_id = gc.crop_id
    JOIN crop_resource_norms crn ON crn.crop_id = cr.crop_id
    JOIN resources r             ON r.resource_id = crn.resource_id
    WHERE gc.status = 'active'
),
module_burn AS (
    SELECT
        module_id,
        resource_id,
        SUM(daily_burn_qty)                       AS module_daily_burn,
        SUM(daily_burn_qty * remaining_days)      AS module_total_need
    FROM active_cycle_need
    GROUP BY module_id, resource_id
)
SELECT
    acn.module_name                                                   AS "Модуль",
    acn.zone_code                                                     AS "Зона",
    acn.lot_code                                                      AS "Цикл",
    acn.crop_name                                                     AS "Культура",
    acn.resource_name                                                 AS "Ресурс",
    acn.remaining_days                                                AS "Осталось дней цикла",
    bal.current_balance                                               AS "Остаток в модуле",
    ROUND(mb.module_daily_burn, 3)                                    AS "Расход модуля/сут",
    ROUND(bal.current_balance / NULLIF(mb.module_daily_burn, 0), 1)   AS "Запас автономии, дней",
    ROUND(GREATEST(0, mb.module_total_need - bal.current_balance), 3) AS "Дефицит модуля до сбора",
    CASE
        WHEN bal.current_balance / NULLIF(mb.module_daily_burn, 0) < 3.5 THEN 'CRITICAL (срочное пополнение)'
        WHEN bal.current_balance / NULLIF(mb.module_daily_burn, 0) < acn.min_reserve_days THEN 'HIGH (ниже неснижаемого запаса)'
        WHEN mb.module_total_need > bal.current_balance THEN 'MEDIUM (не хватит до конца цикла)'
        ELSE 'OK'
    END                                                               AS "Уровень риска"
FROM active_cycle_need acn
JOIN module_burn mb
  ON mb.module_id = acn.module_id AND mb.resource_id = acn.resource_id
JOIN v_module_resource_balance bal
  ON bal.module_id = acn.module_id AND bal.resource_id = acn.resource_id
WHERE mb.module_total_need > bal.current_balance
   OR (bal.current_balance / NULLIF(mb.module_daily_burn, 0)) < acn.min_reserve_days
ORDER BY
    (bal.current_balance / NULLIF(mb.module_daily_burn, 0)) ASC,
    acn.module_name,
    acn.lot_code;

-- -----------------------------------------------------------------------------
-- Q5: Обнаружение пропусков телеметрии по регулярной 12-часовой сетке
-- -----------------------------------------------------------------------------
WITH bounds AS (
    SELECT MIN(measured_at) AS min_ts, MAX(measured_at) AS max_ts
    FROM readings
),
expected_slots AS (
    SELECT gs AS measured_at
    FROM bounds,
         generate_series(bounds.min_ts, bounds.max_ts, INTERVAL '12 hours') AS gs
),
missing_packets AS (
    SELECT
        m.name            AS module_name,
        z.code            AS zone_code,
        s.controller_code,
        st.channel_name,
        es.measured_at
    FROM sensors s
    JOIN zones z         ON z.zone_id = s.zone_id
    JOIN modules m       ON m.module_id = z.module_id
    JOIN sensor_types st ON st.sensor_type_id = s.sensor_type_id
    CROSS JOIN expected_slots es
    LEFT JOIN readings r ON r.sensor_id = s.sensor_id AND r.measured_at = es.measured_at
    WHERE s.is_active = TRUE
      AND r.reading_id IS NULL
)
SELECT
    module_name                               AS "Модуль",
    zone_code                                 AS "Зона",
    controller_code                           AS "Контроллер",
    channel_name                              AS "Канал",
    COUNT(*)                                  AS "Пропущено пакетов",
    MIN(measured_at)                          AS "Первый пропуск (UTC)",
    MAX(measured_at)                          AS "Последний пропуск (UTC)"
FROM missing_packets
GROUP BY module_name, zone_code, controller_code, channel_name
ORDER BY COUNT(*) DESC, module_name, zone_code, controller_code;

-- -----------------------------------------------------------------------------
-- Q6: Открытые и находящиеся в работе диспетчерские обращения
-- -----------------------------------------------------------------------------
SELECT
    di.external_id                            AS "Обращение",
    m.name                                    AS "Модуль",
    z.code                                    AS "Зона",
    di.topic                                  AS "Тема",
    di.status                                 AS "Статус",
    st.full_name                              AS "Ответственный",
    di.recorded_at                            AS "Зафиксировано (UTC)",
    di.due_at                                 AS "Контроль (UTC)",
    COUNT(idv.deviation_id)                   AS "Связанных отклонений"
FROM dispatch_incidents di
JOIN zones z   ON z.zone_id = di.zone_id
JOIN modules m ON m.module_id = z.module_id
JOIN staff st  ON st.staff_id = di.staff_id
LEFT JOIN incident_deviations idv ON idv.incident_id = di.incident_id
WHERE di.status IN ('open', 'in_progress')
GROUP BY di.incident_id, di.external_id, m.name, z.code, di.topic, di.status,
         st.full_name, di.recorded_at, di.due_at
ORDER BY
    CASE di.status WHEN 'open' THEN 1 ELSE 2 END,
    di.due_at ASC;

-- -----------------------------------------------------------------------------
-- Q7: Фактический среднесуточный расход воды против плановой нормы (M:N)
-- -----------------------------------------------------------------------------
WITH cycle_water AS (
    SELECT
        gc.cycle_id,
        gc.lot_code,
        m.name                                                              AS module_name,
        cr.name                                                             AS crop_name,
        gc.status,
        crn.planned_daily_qty,
        COUNT(DISTINCT (c.occurred_at AT TIME ZONE 'UTC')::date)            AS water_days,
        SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)
            / NULLIF(COUNT(DISTINCT (c.occurred_at AT TIME ZONE 'UTC')::date), 0) AS fact_daily_qty
    FROM growth_cycles gc
    JOIN zones z                 ON z.zone_id = gc.zone_id
    JOIN modules m               ON m.module_id = gc.module_id
    JOIN crops cr                ON cr.crop_id = gc.crop_id
    JOIN resources r             ON r.code = 'WATER'
    JOIN crop_resource_norms crn ON crn.crop_id = cr.crop_id AND crn.resource_id = r.resource_id
    JOIN consumptions c          ON c.cycle_id = gc.cycle_id AND c.resource_id = r.resource_id AND c.status = 'posted'
    GROUP BY gc.cycle_id, gc.lot_code, m.name, cr.name, gc.status, crn.planned_daily_qty
)
SELECT
    lot_code                                                                 AS "Цикл",
    module_name                                                              AS "Модуль",
    crop_name                                                                AS "Культура",
    status                                                                   AS "Статус",
    water_days                                                               AS "Дней полива",
    ROUND(fact_daily_qty, 3)                                                 AS "Факт, л/сут",
    planned_daily_qty                                                        AS "Норма, л/сут",
    ROUND(((fact_daily_qty - planned_daily_qty) / planned_daily_qty) * 100, 1) AS "Отклонение, %"
FROM cycle_water
ORDER BY ((fact_daily_qty - planned_daily_qty) / planned_daily_qty) DESC;

-- -----------------------------------------------------------------------------
-- Q8: Интегральная сводка рисков по модулям (с эпизодами и резервными алертами)
-- -----------------------------------------------------------------------------
WITH mod_cycles AS (
    SELECT module_id, COUNT(*) AS active_cycles
    FROM growth_cycles
    WHERE status = 'active'
    GROUP BY module_id
),
mod_devs AS (
    SELECT module_id,
           COUNT(DISTINCT episode_id) AS episodes_cnt,
           COUNT(*) AS total_deviations,
           COUNT(*) FILTER (WHERE severity = 'critical') AS critical_deviations
    FROM v_telemetry_deviations
    GROUP BY module_id
),
mod_inc AS (
    SELECT z.module_id,
           COUNT(*) FILTER (WHERE di.status IN ('open', 'in_progress')) AS active_incidents
    FROM dispatch_incidents di
    JOIN zones z ON z.zone_id = di.zone_id
    GROUP BY z.module_id
),
mod_alerts AS (
    SELECT module_id,
           COUNT(*) FILTER (WHERE status IN ('open', 'acknowledged')) AS open_reserve_alerts
    FROM resource_reserve_alerts
    GROUP BY module_id
)
SELECT
    m.name                                    AS "Модуль",
    COALESCE(mc.active_cycles, 0)             AS "Активных циклов",
    COALESCE(md.episodes_cnt, 0)              AS "Эпизодов нарушений",
    COALESCE(md.total_deviations, 0)          AS "Отклонений телеметрии",
    COALESCE(md.critical_deviations, 0)       AS "Критических замеров",
    COALESCE(mi.active_incidents, 0)          AS "Активных инцидентов",
    COALESCE(ma.open_reserve_alerts, 0)       AS "Алертов резерва",
    (
        SELECT STRING_AGG(
            bal.resource_name || ': ' || bal.current_balance || ' ' || bal.unit,
            '; ' ORDER BY bal.resource_code
        )
        FROM v_module_resource_balance bal
        WHERE bal.module_id = m.module_id
    )                                         AS "Текущие остатки"
FROM modules m
LEFT JOIN mod_cycles mc ON mc.module_id = m.module_id
LEFT JOIN mod_devs   md ON md.module_id = m.module_id
LEFT JOIN mod_inc    mi ON mi.module_id = m.module_id
LEFT JOIN mod_alerts ma ON ma.module_id = m.module_id
ORDER BY COALESCE(mi.active_incidents, 0) DESC, COALESCE(md.critical_deviations, 0) DESC;
