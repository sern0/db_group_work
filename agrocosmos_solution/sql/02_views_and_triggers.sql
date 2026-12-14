-- =============================================================================
-- Агрокосмос: PostgreSQL для автономной оранжереи
-- 02_views_and_triggers.sql — представления, функции и триггеры целостности,
--                             неизменяемости журналов, версий порогов и аудита
-- =============================================================================

SET search_path TO agrocosmos, public;

-- -----------------------------------------------------------------------------
-- 1. Представления
-- -----------------------------------------------------------------------------

-- Действующие (текущие открытые) нормативы и диапазоны правдоподобия датчиков
CREATE OR REPLACE VIEW v_sensor_types_current AS
SELECT
    st.sensor_type_id,
    st.code,
    st.channel_name,
    st.unit,
    stl.limit_id,
    stl.normal_min,
    stl.normal_max,
    stl.plausible_min,
    stl.plausible_max,
    stl.valid_from,
    stl.valid_to
FROM sensor_types st
JOIN sensor_type_limits stl
  ON stl.sensor_type_id = st.sensor_type_id
 AND stl.valid_from <= NOW()
 AND (stl.valid_to IS NULL OR NOW() < stl.valid_to);

-- Остаток каждого ресурса по каждому модулю: расчёт из проведённых движений
-- + сверка с материализованной таблицей остатков module_resource_balances
CREATE OR REPLACE VIEW v_module_resource_balance AS
WITH sup AS (
    SELECT
        module_id,
        resource_id,
        COALESCE(SUM(
            CASE
                WHEN supply_type IN ('inventory_opening', 'replenishment', 'adjustment_in')
                THEN quantity
                ELSE -quantity
            END
        ), 0)::NUMERIC(12,3) AS total_supplied
    FROM supplies
    WHERE status = 'posted'
    GROUP BY module_id, resource_id
),
con AS (
    SELECT
        c.module_id,
        c.resource_id,
        COALESCE(SUM(
            CASE
                WHEN c.consumption_type = 'usage' THEN c.quantity
                ELSE -c.quantity
            END
        ), 0)::NUMERIC(12,3) AS total_consumed
    FROM consumptions c
    WHERE c.status = 'posted'
    GROUP BY c.module_id, c.resource_id
)
SELECT
    m.module_id,
    m.code                                                                             AS module_code,
    m.name                                                                             AS module_name,
    r.resource_id,
    r.code                                                                             AS resource_code,
    r.name                                                                             AS resource_name,
    r.unit,
    COALESCE(sup.total_supplied, 0)::NUMERIC(12,3)                                     AS total_supplied,
    COALESCE(con.total_consumed, 0)::NUMERIC(12,3)                                     AS total_consumed,
    (COALESCE(sup.total_supplied, 0) - COALESCE(con.total_consumed, 0))::NUMERIC(12,3) AS current_balance,
    COALESCE(mrb.balance, 0)::NUMERIC(12,3)                                            AS table_balance
FROM modules m
CROSS JOIN resources r
LEFT JOIN sup ON sup.module_id = m.module_id AND sup.resource_id = r.resource_id
LEFT JOIN con ON con.module_id = m.module_id AND con.resource_id = r.resource_id
LEFT JOIN module_resource_balances mrb
       ON mrb.module_id = m.module_id AND mrb.resource_id = r.resource_id;

-- Актуальное состояние циклов с последней зафиксированной стадией из рапортов
CREATE OR REPLACE VIEW v_growth_cycles_current AS
SELECT
    gc.cycle_id,
    gc.lot_code,
    m.module_id,
    m.name                                                    AS module_name,
    z.zone_id,
    z.code                                                    AS zone_code,
    z.full_label                                              AS zone_label,
    cr.crop_id,
    cr.name                                                   AS crop_name,
    gc.start_date,
    gc.planned_duration_days,
    gc.actual_end_date,
    gc.status,
    COALESCE(lr.stage_name, 'укоренение / проращивание')      AS current_stage,
    lr.recorded_at                                            AS last_report_at
FROM growth_cycles gc
JOIN zones z    ON z.zone_id = gc.zone_id
JOIN modules m  ON m.module_id = gc.module_id
JOIN crops cr   ON cr.crop_id = gc.crop_id
LEFT JOIN LATERAL (
    SELECT sr.stage_name, sr.recorded_at
    FROM shift_reports sr
    WHERE sr.cycle_id = gc.cycle_id
    ORDER BY sr.recorded_at DESC, sr.report_id DESC
    LIMIT 1
) lr ON TRUE;

-- Витрина отклонений телеметрии с исторической версией лимита и эпизодом
CREATE OR REPLACE VIEW v_telemetry_deviations AS
SELECT
    d.deviation_id,
    d.episode_id,
    d.limit_id,
    r.reading_id,
    r.external_id          AS reading_code,
    r.measured_at,
    r.quality_flag,
    m.module_id,
    m.name                 AS module_name,
    z.zone_id,
    z.code                 AS zone_code,
    z.full_label           AS zone_label,
    s.controller_code,
    st.code                AS sensor_type_code,
    st.channel_name,
    r.value,
    st.unit,
    stl.normal_min,
    stl.normal_max,
    d.deviation_type,
    d.severity,
    d.threshold_value,
    d.delta_value,
    d.status,
    d.detected_at,
    d.acknowledged_by,
    d.acknowledged_at,
    d.resolved_by,
    d.resolved_at
FROM deviations d
JOIN readings r             ON r.reading_id = d.reading_id
JOIN sensor_type_limits stl ON stl.limit_id = d.limit_id
JOIN sensors s              ON s.sensor_id = r.sensor_id
JOIN sensor_types st        ON st.sensor_type_id = s.sensor_type_id
JOIN zones z                ON z.zone_id = s.zone_id
JOIN modules m              ON m.module_id = z.module_id;

-- -----------------------------------------------------------------------------
-- 2. Вспомогательные функции
-- -----------------------------------------------------------------------------

-- Реальное имя текущей роли/пользователя (корректно даже внутри SECURITY DEFINER)
CREATE OR REPLACE FUNCTION fn_actor_name()
RETURNS VARCHAR(64)
LANGUAGE sql
STABLE
AS $$
    SELECT COALESCE(
        NULLIF(NULLIF(BTRIM(current_setting('role', true)), ''), 'none'),
        SESSION_USER
    )::VARCHAR(64);
$$;

-- Расчёт остатка ресурса в модуле по движениям (по желанию на конкретный момент времени)
CREATE OR REPLACE FUNCTION fn_get_module_resource_balance(
    p_module_id   BIGINT,
    p_resource_id BIGINT,
    p_as_of       TIMESTAMPTZ DEFAULT NULL
) RETURNS NUMERIC(12,3)
LANGUAGE sql
STABLE
SET search_path = agrocosmos, pg_temp
AS $$
    SELECT (
        COALESCE((
            SELECT SUM(
                CASE
                    WHEN s.supply_type IN ('inventory_opening', 'replenishment', 'adjustment_in')
                    THEN s.quantity
                    ELSE -s.quantity
                END
            )
            FROM agrocosmos.supplies s
            WHERE s.module_id = p_module_id
              AND s.resource_id = p_resource_id
              AND s.status = 'posted'
              AND (p_as_of IS NULL OR s.occurred_at <= p_as_of)
        ), 0)
        -
        COALESCE((
            SELECT SUM(
                CASE
                    WHEN c.consumption_type = 'usage' THEN c.quantity
                    ELSE -c.quantity
                END
            )
            FROM agrocosmos.consumptions c
            WHERE c.module_id = p_module_id
              AND c.resource_id = p_resource_id
              AND c.status = 'posted'
              AND (p_as_of IS NULL OR c.occurred_at <= p_as_of)
        ), 0)
    )::NUMERIC(12,3);
$$;

-- Проверка всей хронологической ленты движений (не допускает минуса ни на одну дату)
CREATE OR REPLACE FUNCTION fn_check_chronological_ledger(
    p_module_id   BIGINT,
    p_resource_id BIGINT
) RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_bad_ts   TIMESTAMPTZ;
    v_bad_bal  NUMERIC(12,3);
    v_mod_name VARCHAR(100);
    v_res_name VARCHAR(100);
BEGIN
    WITH ledger AS (
        SELECT
            s.occurred_at,
            CASE
                WHEN s.supply_type IN ('inventory_opening', 'replenishment', 'adjustment_in') THEN 1
                ELSE 3
            END AS sort_prio,
            s.supply_id AS doc_id,
            CASE
                WHEN s.supply_type IN ('inventory_opening', 'replenishment', 'adjustment_in') THEN s.quantity
                ELSE -s.quantity
            END AS signed_qty
        FROM agrocosmos.supplies s
        WHERE s.module_id = p_module_id
          AND s.resource_id = p_resource_id
          AND s.status = 'posted'
        UNION ALL
        SELECT
            c.occurred_at,
            CASE WHEN c.consumption_type = 'reversal' THEN 2 ELSE 4 END AS sort_prio,
            c.consumption_id AS doc_id,
            CASE WHEN c.consumption_type = 'reversal' THEN c.quantity ELSE -c.quantity END AS signed_qty
        FROM agrocosmos.consumptions c
        WHERE c.module_id = p_module_id
          AND c.resource_id = p_resource_id
          AND c.status = 'posted'
    ),
    running AS (
        SELECT
            occurred_at,
            SUM(signed_qty) OVER (ORDER BY occurred_at ASC, sort_prio ASC, doc_id ASC) AS running_bal
        FROM ledger
    )
    SELECT occurred_at, running_bal
      INTO v_bad_ts, v_bad_bal
      FROM running
     WHERE running_bal < 0
     ORDER BY occurred_at ASC
     LIMIT 1;

    IF v_bad_ts IS NOT NULL THEN
        SELECT name INTO v_mod_name FROM agrocosmos.modules WHERE module_id = p_module_id;
        SELECT name INTO v_res_name FROM agrocosmos.resources WHERE resource_id = p_resource_id;
        RAISE EXCEPTION 'Перерасход ресурса "%" в модуле "%" на момент времени %: расчётный остаток %.',
            v_res_name, v_mod_name, v_bad_ts, v_bad_bal
            USING ERRCODE = 'P0001';
    END IF;
END;
$$;

-- Фиксация / закрытие сохранённого события падения остатка ниже min_reserve_days
CREATE OR REPLACE FUNCTION fn_evaluate_reserve_alert(
    p_module_id   BIGINT,
    p_resource_id BIGINT,
    p_occurred_at TIMESTAMPTZ
) RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_balance      NUMERIC(12,3);
    v_min_reserve  NUMERIC(6,2);
    v_daily_burn   NUMERIC(10,3);
    v_autonomy     NUMERIC(8,2);
    v_severity     VARCHAR(16);
BEGIN
    SELECT mrb.balance, r.min_reserve_days
      INTO v_balance, v_min_reserve
      FROM agrocosmos.module_resource_balances mrb
      JOIN agrocosmos.resources r ON r.resource_id = mrb.resource_id
     WHERE mrb.module_id = p_module_id
       AND mrb.resource_id = p_resource_id;

    IF v_balance IS NULL THEN
        RETURN;
    END IF;

    SELECT COALESCE(SUM(
        COALESCE(
            (
                SELECT SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)
                       / NULLIF(COUNT(DISTINCT (c.occurred_at AT TIME ZONE 'UTC')::date), 0)
                FROM agrocosmos.consumptions c
                WHERE c.cycle_id = gc.cycle_id
                  AND c.resource_id = p_resource_id
                  AND c.status = 'posted'
            ),
            crn.planned_daily_qty
        )
    ), 0)::NUMERIC(10,3)
      INTO v_daily_burn
      FROM agrocosmos.growth_cycles gc
      JOIN agrocosmos.crop_resource_norms crn
        ON crn.crop_id = gc.crop_id AND crn.resource_id = p_resource_id
     WHERE gc.module_id = p_module_id
       AND gc.status = 'active';

    IF v_daily_burn <= 0 THEN
        RETURN;
    END IF;

    v_autonomy := ROUND((v_balance / v_daily_burn)::numeric, 2);

    IF v_autonomy < v_min_reserve THEN
        v_severity := CASE WHEN v_autonomy < 3.5 THEN 'critical' ELSE 'high' END;

        INSERT INTO agrocosmos.resource_reserve_alerts (
            module_id, resource_id, balance_at_alert, daily_burn_rate,
            autonomy_days, min_reserve_days, severity, status, occurred_at, detected_at, notes
        )
        VALUES (
            p_module_id, p_resource_id, v_balance, v_daily_burn,
            v_autonomy, v_min_reserve, v_severity, 'open', p_occurred_at, NOW(),
            format('Автономия %s дн. ниже порога %s дн. (остаток %s, расход %s/сут).',
                   v_autonomy, v_min_reserve, v_balance, v_daily_burn)
        )
        ON CONFLICT (module_id, resource_id) WHERE status IN ('open', 'acknowledged')
        DO UPDATE SET
            balance_at_alert = EXCLUDED.balance_at_alert,
            daily_burn_rate  = EXCLUDED.daily_burn_rate,
            autonomy_days    = EXCLUDED.autonomy_days,
            severity         = EXCLUDED.severity,
            occurred_at      = GREATEST(agrocosmos.resource_reserve_alerts.occurred_at, EXCLUDED.occurred_at),
            notes            = EXCLUDED.notes;
    ELSE
        UPDATE agrocosmos.resource_reserve_alerts
           SET status = 'resolved',
               resolved_at = NOW(),
               notes = COALESCE(notes, '') || format(' | Резерв восстановлен (%s дн.).', v_autonomy)
         WHERE module_id = p_module_id
           AND resource_id = p_resource_id
           AND status IN ('open', 'acknowledged');
    END IF;
END;
$$;

-- Функция калибровки порогов датчика (закрывает прошлую версию и открывает новую)
CREATE OR REPLACE FUNCTION fn_calibrate_sensor_limits(
    p_sensor_type_code VARCHAR(16),
    p_normal_min       NUMERIC(10,3),
    p_normal_max       NUMERIC(10,3),
    p_plausible_min    NUMERIC(10,3),
    p_plausible_max    NUMERIC(10,3),
    p_effective_at     TIMESTAMPTZ DEFAULT NOW(),
    p_notes            TEXT DEFAULT NULL
) RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_type_id  BIGINT;
    v_limit_id BIGINT;
BEGIN
    SELECT sensor_type_id INTO v_type_id
      FROM agrocosmos.sensor_types
     WHERE code = p_sensor_type_code;

    IF v_type_id IS NULL THEN
        RAISE EXCEPTION 'Тип датчика "%" не найден.', p_sensor_type_code USING ERRCODE = 'P0001';
    END IF;

    UPDATE agrocosmos.sensor_type_limits
       SET valid_to = p_effective_at
     WHERE sensor_type_id = v_type_id
       AND valid_to IS NULL
       AND valid_from < p_effective_at;

    INSERT INTO agrocosmos.sensor_type_limits (
        sensor_type_id, normal_min, normal_max, plausible_min, plausible_max,
        valid_from, valid_to, created_by, notes
    )
    VALUES (
        v_type_id, p_normal_min, p_normal_max, p_plausible_min, p_plausible_max,
        p_effective_at, NULL, agrocosmos.fn_actor_name(), p_notes
    )
    RETURNING limit_id INTO v_limit_id;

    RETURN v_limit_id;
END;
$$;

-- -----------------------------------------------------------------------------
-- 3. Триггеры целостности остатков, движений, циклов и зон
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION fn_init_balances_on_module()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    INSERT INTO agrocosmos.module_resource_balances (module_id, resource_id, balance)
    SELECT NEW.module_id, r.resource_id, 0.000
      FROM agrocosmos.resources r
    ON CONFLICT (module_id, resource_id) DO NOTHING;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_init_balances_on_module
    AFTER INSERT ON modules
    FOR EACH ROW
    EXECUTE FUNCTION fn_init_balances_on_module();

CREATE OR REPLACE FUNCTION fn_init_balances_on_resource()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    INSERT INTO agrocosmos.module_resource_balances (module_id, resource_id, balance)
    SELECT m.module_id, NEW.resource_id, 0.000
      FROM agrocosmos.modules m
    ON CONFLICT (module_id, resource_id) DO NOTHING;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_init_balances_on_resource
    AFTER INSERT ON resources
    FOR EACH ROW
    EXECUTE FUNCTION fn_init_balances_on_resource();

-- Автоподстановка module_id для cycle/consumption, если передан NULL, и запрет переноса зоны/цикла с историей
CREATE OR REPLACE FUNCTION fn_sync_cycle_module()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_zone_mod BIGINT;
    v_old_mod  BIGINT;
BEGIN
    SELECT module_id INTO v_zone_mod FROM agrocosmos.zones WHERE zone_id = NEW.zone_id;

    IF TG_OP = 'INSERT' THEN
        IF NEW.module_id IS NULL AND v_zone_mod IS NOT NULL THEN
            NEW.module_id := v_zone_mod;
        END IF;
        RETURN NEW;
    END IF;

    IF NEW.zone_id <> OLD.zone_id OR NEW.module_id <> OLD.module_id THEN
        v_old_mod := OLD.module_id;
        -- Если изменили только zone_id, проверяем, не меняется ли при этом модуль цикла с историей
        IF NEW.module_id IS NULL OR (NEW.zone_id <> OLD.zone_id AND NEW.module_id = OLD.module_id) THEN
            IF v_zone_mod IS NOT NULL THEN
                NEW.module_id := v_zone_mod;
            END IF;
        END IF;
        IF v_old_mod IS DISTINCT FROM NEW.module_id AND EXISTS (
            SELECT 1 FROM agrocosmos.consumptions c WHERE c.cycle_id = OLD.cycle_id
        ) THEN
            RAISE EXCEPTION 'Нельзя перенести цикл % в другой модуль при наличии истории списаний.',
                OLD.lot_code
                USING ERRCODE = 'P0001';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_sync_cycle_module
    BEFORE INSERT OR UPDATE OF zone_id, module_id ON growth_cycles
    FOR EACH ROW
    EXECUTE FUNCTION fn_sync_cycle_module();

-- Дополнительный запрет смены module_id у зоны, если по зоне уже есть история
CREATE OR REPLACE FUNCTION fn_prevent_zone_module_shift()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    IF NEW.module_id <> OLD.module_id THEN
        IF EXISTS (SELECT 1 FROM agrocosmos.growth_cycles WHERE zone_id = OLD.zone_id)
           OR EXISTS (SELECT 1 FROM agrocosmos.sensors WHERE zone_id = OLD.zone_id)
           OR EXISTS (SELECT 1 FROM agrocosmos.dispatch_incidents WHERE zone_id = OLD.zone_id)
        THEN
            RAISE EXCEPTION 'Запрещено менять модуль зоны %: по зоне уже зафиксирована история эксплуатации.',
                OLD.code
                USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_prevent_zone_module_shift
    BEFORE UPDATE OF module_id ON zones
    FOR EACH ROW
    EXECUTE FUNCTION fn_prevent_zone_module_shift();

-- Защита сменных рапортов: удалять можно только черновики (status = 'draft'), подтверждённые неизменяемы
CREATE OR REPLACE FUNCTION fn_shift_reports_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        NEW.created_by := agrocosmos.fn_actor_name();
        NEW.created_at := NOW();
        RETURN NEW;
    END IF;

    IF TG_OP = 'DELETE' THEN
        IF OLD.status <> 'draft' THEN
            RAISE EXCEPTION 'Удаление запрещено: рапорт % имеет статус "%", удалять можно только черновики ("draft").',
                OLD.external_id, OLD.status
                USING ERRCODE = 'P0001';
        END IF;
        RETURN OLD;
    END IF;

    IF OLD.status = 'confirmed' THEN
        RAISE EXCEPTION 'Подтверждённый сменный рапорт % нельзя редактировать.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;

    IF NEW.external_id <> OLD.external_id
       OR NEW.cycle_id <> OLD.cycle_id
       OR NEW.created_by <> OLD.created_by
       OR NEW.created_at <> OLD.created_at
    THEN
        RAISE EXCEPTION 'Нельзя изменять ключевые реквизиты сменного рапорта %.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_shift_reports_guard
    BEFORE INSERT OR UPDATE OR DELETE ON shift_reports
    FOR EACH ROW
    EXECUTE FUNCTION fn_shift_reports_guard();

-- Защита и валидация поставок (append-only по суммам/датам, отмена только с причиной, сторнирование)
CREATE OR REPLACE FUNCTION fn_handle_supply_before()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_target      agrocosmos.supplies%ROWTYPE;
    v_rev_sum     NUMERIC(12,3);
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Физическое удаление поставок (%) запрещено. Используйте отмену или сторнирующую запись.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;

    IF TG_OP = 'INSERT' THEN
        NEW.created_by := agrocosmos.fn_actor_name();
        NEW.created_at := NOW();

        IF NEW.occurred_at > NOW() + INTERVAL '5 minutes' THEN
            RAISE EXCEPTION 'Дата операции % (%) не может находиться в будущем.',
                NEW.external_id, NEW.occurred_at
                USING ERRCODE = 'P0001';
        END IF;

        IF NEW.status = 'posted' THEN
            NEW.cancelled_by  := NULL;
            NEW.cancelled_at  := NULL;
            NEW.cancel_reason := NULL;
        ELSE
            NEW.cancelled_by := COALESCE(NULLIF(BTRIM(NEW.cancelled_by), ''), agrocosmos.fn_actor_name());
            NEW.cancelled_at := COALESCE(NEW.cancelled_at, NOW());
        END IF;

        IF NEW.supply_type = 'reversal' THEN
            SELECT * INTO v_target FROM agrocosmos.supplies WHERE supply_id = NEW.reversal_of_id;
            IF v_target.supply_id IS NULL THEN
                RAISE EXCEPTION 'Исходная поставка для сторнирования не найдена.' USING ERRCODE = 'foreign_key_violation';
            END IF;
            IF v_target.status <> 'posted' OR v_target.supply_type NOT IN ('inventory_opening', 'replenishment', 'adjustment_in') THEN
                RAISE EXCEPTION 'Сторнировать можно только проведённую приходную поставку (%).',
                    v_target.external_id
                    USING ERRCODE = 'P0001';
            END IF;
            IF v_target.module_id <> NEW.module_id OR v_target.resource_id <> NEW.resource_id THEN
                RAISE EXCEPTION 'Сторно % должно совпадать с модулем и ресурсом исходной поставки %.',
                    NEW.external_id, v_target.external_id
                    USING ERRCODE = 'P0001';
            END IF;
            IF NEW.occurred_at < v_target.occurred_at THEN
                RAISE EXCEPTION 'Дата сторно % (%) не может быть раньше исходной поставки (%).',
                    NEW.external_id, NEW.occurred_at, v_target.occurred_at
                    USING ERRCODE = 'P0001';
            END IF;
            SELECT COALESCE(SUM(quantity), 0) INTO v_rev_sum
              FROM agrocosmos.supplies
             WHERE reversal_of_id = NEW.reversal_of_id
               AND status = 'posted';
            IF v_rev_sum + NEW.quantity > v_target.quantity THEN
                RAISE EXCEPTION 'Сумма сторнирования (% + %) превышает исходную поставку % (%).',
                    v_rev_sum, NEW.quantity, v_target.external_id, v_target.quantity
                    USING ERRCODE = 'P0001';
            END IF;
        END IF;

        INSERT INTO agrocosmos.module_resource_balances (module_id, resource_id, balance)
        VALUES (NEW.module_id, NEW.resource_id, 0.000)
        ON CONFLICT (module_id, resource_id) DO NOTHING;

        PERFORM 1 FROM agrocosmos.module_resource_balances
         WHERE module_id = NEW.module_id AND resource_id = NEW.resource_id
           FOR UPDATE;

        RETURN NEW;
    END IF;

    -- TG_OP = 'UPDATE'
    IF OLD.status = 'cancelled' THEN
        RAISE EXCEPTION 'Отменённая поставка % недоступна для редактирования.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;

    IF NEW.external_id <> OLD.external_id
       OR NEW.module_id <> OLD.module_id
       OR NEW.resource_id <> OLD.resource_id
       OR NEW.supply_type <> OLD.supply_type
       OR NEW.reversal_of_id IS DISTINCT FROM OLD.reversal_of_id
       OR NEW.quantity <> OLD.quantity
       OR NEW.occurred_at <> OLD.occurred_at
       OR NEW.document_ref <> OLD.document_ref
       OR NEW.created_by <> OLD.created_by
       OR NEW.created_at <> OLD.created_at
    THEN
        RAISE EXCEPTION 'Запрещено менять реквизиты проведённой поставки %: используйте отмену или сторнирующую запись.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;

    IF NEW.status = 'cancelled' THEN
        IF NEW.cancel_reason IS NULL OR BTRIM(NEW.cancel_reason) = '' THEN
            RAISE EXCEPTION 'Для отмены поставки % необходимо указать причину (cancel_reason).',
                OLD.external_id
                USING ERRCODE = 'P0001';
        END IF;
        NEW.cancelled_by := agrocosmos.fn_actor_name();
        NEW.cancelled_at := NOW();

        PERFORM 1 FROM agrocosmos.module_resource_balances
         WHERE module_id = OLD.module_id AND resource_id = OLD.resource_id
           FOR UPDATE;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_handle_supply_before
    BEFORE INSERT OR UPDATE OR DELETE ON supplies
    FOR EACH ROW
    EXECUTE FUNCTION fn_handle_supply_before();

CREATE OR REPLACE FUNCTION fn_handle_supply_after()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_sign      INTEGER;
    v_delta     NUMERIC(12,3) := 0;
    v_cur_bal   NUMERIC(12,3);
BEGIN
    v_sign := CASE
        WHEN NEW.supply_type IN ('inventory_opening', 'replenishment', 'adjustment_in') THEN 1
        ELSE -1
    END;

    IF TG_OP = 'INSERT' AND NEW.status = 'posted' THEN
        v_delta := v_sign * NEW.quantity;
    ELSIF TG_OP = 'UPDATE' AND OLD.status = 'posted' AND NEW.status = 'cancelled' THEN
        v_delta := -v_sign * OLD.quantity;
    END IF;

    IF v_delta <> 0 THEN
        SELECT balance INTO v_cur_bal
          FROM agrocosmos.module_resource_balances
         WHERE module_id = NEW.module_id AND resource_id = NEW.resource_id
           FOR UPDATE;

        IF v_cur_bal + v_delta < 0 THEN
            RAISE EXCEPTION 'Невозможно провести/отменить поставку %: остаток модуля станет отрицательным (%).',
                NEW.external_id, v_cur_bal + v_delta
                USING ERRCODE = 'P0001';
        END IF;

        UPDATE agrocosmos.module_resource_balances
           SET balance = balance + v_delta,
               updated_at = NOW()
         WHERE module_id = NEW.module_id
           AND resource_id = NEW.resource_id;

        PERFORM agrocosmos.fn_check_chronological_ledger(NEW.module_id, NEW.resource_id);
        PERFORM agrocosmos.fn_evaluate_reserve_alert(NEW.module_id, NEW.resource_id, NEW.occurred_at);
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_handle_supply_after
    AFTER INSERT OR UPDATE ON supplies
    FOR EACH ROW
    EXECUTE FUNCTION fn_handle_supply_after();

-- Защита и валидация списаний (хронология, активность цикла, module_id, остатки и сторно)
CREATE OR REPLACE FUNCTION fn_handle_consumption_before()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_cycle_mod   BIGINT;
    v_lot_code    VARCHAR(32);
    v_cycle_stat  VARCHAR(20);
    v_start_date  DATE;
    v_op_date     DATE;
    v_target      agrocosmos.consumptions%ROWTYPE;
    v_rev_sum     NUMERIC(12,3);
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Физическое удаление списаний (%) запрещено. Используйте отмену или сторнирующую запись.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;

    IF TG_OP = 'INSERT' THEN
        NEW.created_by := agrocosmos.fn_actor_name();
        NEW.created_at := NOW();

        IF NEW.occurred_at > NOW() + INTERVAL '5 minutes' THEN
            RAISE EXCEPTION 'Дата списания % (%) не может находиться в будущем.',
                NEW.external_id, NEW.occurred_at
                USING ERRCODE = 'P0001';
        END IF;

        SELECT gc.module_id, gc.lot_code, gc.status, gc.start_date
          INTO v_cycle_mod, v_lot_code, v_cycle_stat, v_start_date
          FROM agrocosmos.growth_cycles gc
         WHERE gc.cycle_id = NEW.cycle_id;

        IF v_cycle_mod IS NULL THEN
            RAISE EXCEPTION 'Цикл выращивания id=% не найден.', NEW.cycle_id
                USING ERRCODE = 'foreign_key_violation';
        END IF;

        IF NEW.module_id IS NULL THEN
            NEW.module_id := v_cycle_mod;
        ELSIF NEW.module_id <> v_cycle_mod THEN
            RAISE EXCEPTION 'Модуль списания (%) не соответствует модулю цикла % (%).',
                NEW.module_id, v_lot_code, v_cycle_mod
                USING ERRCODE = 'foreign_key_violation';
        END IF;

        IF NEW.status = 'posted' THEN
            NEW.cancelled_by  := NULL;
            NEW.cancelled_at  := NULL;
            NEW.cancel_reason := NULL;

            IF NEW.consumption_type = 'usage' THEN
                IF v_cycle_stat <> 'active' THEN
                    RAISE EXCEPTION 'Списание запрещено: цикл % имеет статус "%", требуется "active".',
                        v_lot_code, v_cycle_stat
                        USING ERRCODE = 'P0001';
                END IF;

                v_op_date := (NEW.occurred_at AT TIME ZONE 'UTC')::date;
                IF v_op_date < v_start_date THEN
                    RAISE EXCEPTION 'Списание запрещено: дата операции % раньше даты запуска цикла % (%).',
                        v_op_date, v_lot_code, v_start_date
                        USING ERRCODE = 'P0001';
                END IF;
            ELSE
                -- Сторнирование списания
                SELECT * INTO v_target FROM agrocosmos.consumptions WHERE consumption_id = NEW.reversal_of_id;
                IF v_target.consumption_id IS NULL THEN
                    RAISE EXCEPTION 'Исходное списание для сторнирования не найдено.' USING ERRCODE = 'foreign_key_violation';
                END IF;
                IF v_target.status <> 'posted' OR v_target.consumption_type <> 'usage' THEN
                    RAISE EXCEPTION 'Сторнировать можно только проведённый расход (%).',
                        v_target.external_id
                        USING ERRCODE = 'P0001';
                END IF;
                IF v_target.cycle_id <> NEW.cycle_id OR v_target.module_id <> NEW.module_id OR v_target.resource_id <> NEW.resource_id THEN
                    RAISE EXCEPTION 'Сторно % должно совпадать по циклу, модулю и ресурсу с %.',
                        NEW.external_id, v_target.external_id
                        USING ERRCODE = 'P0001';
                END IF;
                IF NEW.occurred_at < v_target.occurred_at THEN
                    RAISE EXCEPTION 'Дата сторно % (%) не может быть раньше исходного списания (%).',
                        NEW.external_id, NEW.occurred_at, v_target.occurred_at
                        USING ERRCODE = 'P0001';
                END IF;
                SELECT COALESCE(SUM(quantity), 0) INTO v_rev_sum
                  FROM agrocosmos.consumptions
                 WHERE reversal_of_id = NEW.reversal_of_id
                   AND status = 'posted';
                IF v_rev_sum + NEW.quantity > v_target.quantity THEN
                    RAISE EXCEPTION 'Сумма сторно (% + %) превышает исходное списание % (%).',
                        v_rev_sum, NEW.quantity, v_target.external_id, v_target.quantity
                        USING ERRCODE = 'P0001';
                END IF;
            END IF;
        ELSE
            NEW.cancelled_by := COALESCE(NULLIF(BTRIM(NEW.cancelled_by), ''), agrocosmos.fn_actor_name());
            NEW.cancelled_at := COALESCE(NEW.cancelled_at, NOW());
        END IF;

        INSERT INTO agrocosmos.module_resource_balances (module_id, resource_id, balance)
        VALUES (NEW.module_id, NEW.resource_id, 0.000)
        ON CONFLICT (module_id, resource_id) DO NOTHING;

        PERFORM 1 FROM agrocosmos.module_resource_balances
         WHERE module_id = NEW.module_id AND resource_id = NEW.resource_id
           FOR UPDATE;

        RETURN NEW;
    END IF;

    -- TG_OP = 'UPDATE'
    IF OLD.status = 'cancelled' THEN
        RAISE EXCEPTION 'Отменённое списание % недоступно для редактирования.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;

    IF NEW.external_id <> OLD.external_id
       OR NEW.cycle_id <> OLD.cycle_id
       OR NEW.module_id <> OLD.module_id
       OR NEW.resource_id <> OLD.resource_id
       OR NEW.consumption_type <> OLD.consumption_type
       OR NEW.reversal_of_id IS DISTINCT FROM OLD.reversal_of_id
       OR NEW.quantity <> OLD.quantity
       OR NEW.occurred_at <> OLD.occurred_at
       OR NEW.document_ref <> OLD.document_ref
       OR NEW.created_by <> OLD.created_by
       OR NEW.created_at <> OLD.created_at
    THEN
        RAISE EXCEPTION 'Запрещено менять реквизиты проведённого списания %: используйте отмену или сторнирующую запись.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;

    IF NEW.status = 'cancelled' THEN
        IF NEW.cancel_reason IS NULL OR BTRIM(NEW.cancel_reason) = '' THEN
            RAISE EXCEPTION 'Для отмены списания % необходимо указать причину (cancel_reason).',
                OLD.external_id
                USING ERRCODE = 'P0001';
        END IF;
        NEW.cancelled_by := agrocosmos.fn_actor_name();
        NEW.cancelled_at := NOW();

        PERFORM 1 FROM agrocosmos.module_resource_balances
         WHERE module_id = OLD.module_id AND resource_id = OLD.resource_id
           FOR UPDATE;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_handle_consumption_before
    BEFORE INSERT OR UPDATE OR DELETE ON consumptions
    FOR EACH ROW
    EXECUTE FUNCTION fn_handle_consumption_before();

CREATE OR REPLACE FUNCTION fn_handle_consumption_after()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_sign     INTEGER;
    v_delta    NUMERIC(12,3) := 0;
    v_cur_bal  NUMERIC(12,3);
    v_mod_name VARCHAR(100);
    v_res_name VARCHAR(100);
BEGIN
    v_sign := CASE WHEN NEW.consumption_type = 'usage' THEN -1 ELSE 1 END;

    IF TG_OP = 'INSERT' AND NEW.status = 'posted' THEN
        v_delta := v_sign * NEW.quantity;
    ELSIF TG_OP = 'UPDATE' AND OLD.status = 'posted' AND NEW.status = 'cancelled' THEN
        v_delta := -v_sign * OLD.quantity;
    END IF;

    IF v_delta <> 0 THEN
        SELECT balance INTO v_cur_bal
          FROM agrocosmos.module_resource_balances
         WHERE module_id = NEW.module_id AND resource_id = NEW.resource_id
           FOR UPDATE;

        IF v_cur_bal + v_delta < 0 THEN
            SELECT name INTO v_mod_name FROM agrocosmos.modules WHERE module_id = NEW.module_id;
            SELECT name INTO v_res_name FROM agrocosmos.resources WHERE resource_id = NEW.resource_id;
            RAISE EXCEPTION 'Перерасход ресурса "%" в модуле "%": доступно %, запрошено %.',
                v_res_name, v_mod_name, v_cur_bal, ABS(v_delta)
                USING ERRCODE = 'P0001';
        END IF;

        UPDATE agrocosmos.module_resource_balances
           SET balance = balance + v_delta,
               updated_at = NOW()
         WHERE module_id = NEW.module_id
           AND resource_id = NEW.resource_id;

        PERFORM agrocosmos.fn_check_chronological_ledger(NEW.module_id, NEW.resource_id);
        PERFORM agrocosmos.fn_evaluate_reserve_alert(NEW.module_id, NEW.resource_id, NEW.occurred_at);
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_handle_consumption_after
    AFTER INSERT OR UPDATE ON consumptions
    FOR EACH ROW
    EXECUTE FUNCTION fn_handle_consumption_after();

-- -----------------------------------------------------------------------------
-- 4. Триггеры телеметрии, версионированных порогов, эпизодов и инцидентов
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION fn_sensor_limits_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        NEW.created_by := agrocosmos.fn_actor_name();
        NEW.created_at := NOW();
        RETURN NEW;
    END IF;

    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Удаление версий порогов (limit_id=%) запрещено для сохранения истории аудита.',
            OLD.limit_id
            USING ERRCODE = 'P0001';
    END IF;

    -- Разрешается только закрытие открытой версии порогов (valid_to: NULL -> timestamp)
    IF NEW.sensor_type_id <> OLD.sensor_type_id
       OR NEW.normal_min <> OLD.normal_min
       OR NEW.normal_max <> OLD.normal_max
       OR NEW.plausible_min <> OLD.plausible_min
       OR NEW.plausible_max <> OLD.plausible_max
       OR NEW.valid_from <> OLD.valid_from
       OR NEW.created_by <> OLD.created_by
       OR NEW.created_at <> OLD.created_at
       OR OLD.valid_to IS NOT NULL
    THEN
        RAISE EXCEPTION 'Исторические значения порогов (limit_id=%) неизменяемы; для калибровки создайте новую версию (fn_calibrate_sensor_limits).',
            OLD.limit_id
            USING ERRCODE = 'P0001';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_sensor_limits_guard
    BEFORE INSERT OR UPDATE OR DELETE ON sensor_type_limits
    FOR EACH ROW
    EXECUTE FUNCTION fn_sensor_limits_guard();

-- Запрет смены зоны у датчика при наличии показаний
CREATE OR REPLACE FUNCTION fn_prevent_sensor_zone_shift()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    IF NEW.zone_id <> OLD.zone_id AND EXISTS (
        SELECT 1 FROM agrocosmos.readings WHERE sensor_id = OLD.sensor_id
    ) THEN
        RAISE EXCEPTION 'Запрещено менять зону датчика %: по нему уже есть показания.',
            OLD.controller_code
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_prevent_sensor_zone_shift
    BEFORE UPDATE OF zone_id ON sensors
    FOR EACH ROW
    EXECUTE FUNCTION fn_prevent_sensor_zone_shift();

-- Append-only защита показаний, контроль is_active и диапазона правдоподобия
CREATE OR REPLACE FUNCTION fn_readings_before()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_ctrl        VARCHAR(32);
    v_active      BOOLEAN;
    v_type_id     BIGINT;
    v_plaus_min   NUMERIC(10,3);
    v_plaus_max   NUMERIC(10,3);
    v_limit_id    BIGINT;
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        RAISE EXCEPTION 'Таблица readings работает в режиме append-only: изменение и удаление показаний запрещено.'
            USING ERRCODE = 'P0001';
    END IF;

    IF NEW.measured_at IS NULL OR NEW.sensor_id IS NULL OR NEW.value IS NULL THEN
        RETURN NEW;
    END IF;

    IF NEW.measured_at > NOW() + INTERVAL '5 minutes' THEN
        RAISE EXCEPTION 'Время показания % (%) не может находиться в будущем.',
            NEW.external_id, NEW.measured_at
            USING ERRCODE = 'P0001';
    END IF;

    SELECT s.controller_code, s.is_active, s.sensor_type_id
      INTO v_ctrl, v_active, v_type_id
      FROM agrocosmos.sensors s
     WHERE s.sensor_id = NEW.sensor_id;

    IF v_ctrl IS NULL THEN
        RAISE EXCEPTION 'Датчик id=% не найден.', NEW.sensor_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    IF NOT v_active THEN
        RAISE EXCEPTION 'Приём показаний запрещён: датчик % отключён (is_active = false).',
            v_ctrl
            USING ERRCODE = 'P0001';
    END IF;

    SELECT stl.limit_id, stl.plausible_min, stl.plausible_max
      INTO v_limit_id, v_plaus_min, v_plaus_max
      FROM agrocosmos.sensor_type_limits stl
     WHERE stl.sensor_type_id = v_type_id
       AND stl.valid_from <= NEW.measured_at
       AND (stl.valid_to IS NULL OR NEW.measured_at < stl.valid_to)
     LIMIT 1;

    IF v_limit_id IS NULL THEN
        RAISE EXCEPTION 'Для датчика % не заданы нормативные пороги на момент %.',
            v_ctrl, NEW.measured_at
            USING ERRCODE = 'P0001';
    END IF;

    IF NEW.value < v_plaus_min OR NEW.value > v_plaus_max THEN
        NEW.quality_flag := 'fault';
    END IF;

    NEW.created_by := agrocosmos.fn_actor_name();
    NEW.created_at := NOW();

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_readings_before
    BEFORE INSERT OR UPDATE OR DELETE ON readings
    FOR EACH ROW
    EXECUTE FUNCTION fn_readings_before();

-- Автоматическая регистрация отклонений (только для valid-показаний) и группировка в эпизоды
CREATE OR REPLACE FUNCTION fn_readings_after_deviation()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_type_id    BIGINT;
    v_limit_id   BIGINT;
    v_min        NUMERIC(10,3);
    v_max        NUMERIC(10,3);
    v_span       NUMERIC(10,3);
    v_type       VARCHAR(16);
    v_thr        NUMERIC(10,3);
    v_delta      NUMERIC(10,3);
    v_sev        VARCHAR(16);
    v_episode_id BIGINT;
BEGIN
    IF NEW.quality_flag <> 'valid' THEN
        RETURN NEW;
    END IF;

    SELECT s.sensor_type_id INTO v_type_id
      FROM agrocosmos.sensors s
     WHERE s.sensor_id = NEW.sensor_id;

    SELECT stl.limit_id, stl.normal_min, stl.normal_max
      INTO v_limit_id, v_min, v_max
      FROM agrocosmos.sensor_type_limits stl
     WHERE stl.sensor_type_id = v_type_id
       AND stl.valid_from <= NEW.measured_at
       AND (stl.valid_to IS NULL OR NEW.measured_at < stl.valid_to)
     LIMIT 1;

    -- Если показание в пределах нормы — завершаем открытый поток аномалий по датчику
    IF NEW.value >= v_min AND NEW.value <= v_max THEN
        UPDATE agrocosmos.deviation_episodes
           SET ended_at = NEW.measured_at
         WHERE sensor_id = NEW.sensor_id
           AND ended_at IS NULL
           AND last_reading_at < NEW.measured_at;
        RETURN NEW;
    END IF;

    v_span := v_max - v_min;
    IF NEW.value < v_min THEN
        v_type  := 'below_min';
        v_thr   := v_min;
        v_delta := ROUND((v_min - NEW.value)::NUMERIC, 3);
    ELSE
        v_type  := 'above_max';
        v_thr   := v_max;
        v_delta := ROUND((NEW.value - v_max)::NUMERIC, 3);
    END IF;

    v_sev := CASE WHEN v_delta >= (v_span * 0.25) THEN 'critical' ELSE 'warning' END;

    -- Ищем активный непрерывный эпизод в пределах 24 ч того же типа нарушения
    SELECT episode_id
      INTO v_episode_id
      FROM agrocosmos.deviation_episodes
     WHERE sensor_id = NEW.sensor_id
       AND deviation_type = v_type
       AND ended_at IS NULL
       AND NEW.measured_at >= last_reading_at
       AND NEW.measured_at - last_reading_at <= INTERVAL '24 hours'
     ORDER BY last_reading_at DESC
     LIMIT 1
     FOR UPDATE;

    IF v_episode_id IS NULL THEN
        INSERT INTO agrocosmos.deviation_episodes (
            sensor_id, deviation_type, severity, status, started_at, last_reading_at,
            readings_count, peak_value, max_delta_value, notes
        )
        VALUES (
            NEW.sensor_id, v_type, v_sev, 'open', NEW.measured_at, NEW.measured_at,
            1, NEW.value, v_delta,
            format('Старт эпизода (%s): значение %s при пороге %s.', v_type, NEW.value, v_thr)
        )
        RETURNING episode_id INTO v_episode_id;
    ELSE
        UPDATE agrocosmos.deviation_episodes
           SET last_reading_at = NEW.measured_at,
               readings_count  = readings_count + 1,
               severity        = CASE WHEN severity = 'critical' OR v_sev = 'critical' THEN 'critical' ELSE 'warning' END,
               peak_value      = CASE
                                     WHEN deviation_type = 'above_max' THEN GREATEST(peak_value, NEW.value)
                                     ELSE LEAST(peak_value, NEW.value)
                                 END,
               max_delta_value = GREATEST(max_delta_value, v_delta)
         WHERE episode_id = v_episode_id;
    END IF;

    PERFORM set_config('agrocosmos.internal_dev_insert', 'on', true);
    INSERT INTO agrocosmos.deviations (
        reading_id, episode_id, limit_id, deviation_type, severity,
        threshold_value, delta_value, status, detected_at, notes
    )
    VALUES (
        NEW.reading_id,
        v_episode_id,
        v_limit_id,
        v_type,
        v_sev,
        v_thr,
        v_delta,
        'open',
        NOW(),
        format('Значение %s вышло за границу %s (отклонение %s).', NEW.value, v_thr, v_delta)
    );
    PERFORM set_config('agrocosmos.internal_dev_insert', 'off', true);

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_readings_after_deviation
    AFTER INSERT ON readings
    FOR EACH ROW
    EXECUTE FUNCTION fn_readings_after_deviation();

-- Защита исторического снимка отклонений: запрет ручной вставки/удаления и перезаписи расчётных полей
CREATE OR REPLACE FUNCTION fn_deviations_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Удаление исторических отклонений (%) запрещено.',
            OLD.deviation_id
            USING ERRCODE = 'P0001';
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF COALESCE(current_setting('agrocosmos.internal_dev_insert', true), '') <> 'on' THEN
            RAISE EXCEPTION 'Ручная регистрация отклонений запрещена: отклонения формируются автоматически триггером телеметрии.'
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;

    -- TG_OP = 'UPDATE'
    IF NEW.reading_id <> OLD.reading_id
       OR NEW.episode_id <> OLD.episode_id
       OR NEW.limit_id <> OLD.limit_id
       OR NEW.deviation_type <> OLD.deviation_type
       OR NEW.severity <> OLD.severity
       OR NEW.threshold_value <> OLD.threshold_value
       OR NEW.delta_value <> OLD.delta_value
       OR NEW.detected_at <> OLD.detected_at
    THEN
        RAISE EXCEPTION 'Запрещено изменять исторический снимок отклонения #%: допустима только смена статуса и примечаний.',
            OLD.deviation_id
            USING ERRCODE = 'P0001';
    END IF;

    IF OLD.status = 'resolved' AND NEW.status <> 'resolved' THEN
        RAISE EXCEPTION 'Нельзя вернуть закрытое отклонение #% (resolved) в статус "%".',
            OLD.deviation_id, NEW.status
            USING ERRCODE = 'P0001';
    END IF;

    IF NEW.status = 'acknowledged' AND OLD.status = 'open' THEN
        NEW.acknowledged_by := COALESCE(NULLIF(BTRIM(NEW.acknowledged_by), ''), agrocosmos.fn_actor_name());
        NEW.acknowledged_at := COALESCE(NEW.acknowledged_at, NOW());
    ELSIF NEW.status = 'resolved' AND OLD.status <> 'resolved' THEN
        IF OLD.acknowledged_by IS NULL THEN
            NEW.acknowledged_by := COALESCE(NULLIF(BTRIM(NEW.acknowledged_by), ''), agrocosmos.fn_actor_name());
            NEW.acknowledged_at := COALESCE(NEW.acknowledged_at, NOW());
        ELSE
            NEW.acknowledged_by := OLD.acknowledged_by;
            NEW.acknowledged_at := OLD.acknowledged_at;
        END IF;
        NEW.resolved_by := COALESCE(NULLIF(BTRIM(NEW.resolved_by), ''), agrocosmos.fn_actor_name());
        NEW.resolved_at := COALESCE(NEW.resolved_at, NOW());
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_deviations_guard
    BEFORE INSERT OR UPDATE OR DELETE ON deviations
    FOR EACH ROW
    EXECUTE FUNCTION fn_deviations_guard();

-- Синхронизация статуса эпизода при обработке отклонений
CREATE OR REPLACE FUNCTION fn_sync_episode_status()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_has_open BOOLEAN;
    v_has_ack  BOOLEAN;
BEGIN
    SELECT
        BOOL_OR(status = 'open'),
        BOOL_OR(status = 'acknowledged')
      INTO v_has_open, v_has_ack
      FROM agrocosmos.deviations
     WHERE episode_id = NEW.episode_id;

    IF NOT COALESCE(v_has_open, FALSE) AND NOT COALESCE(v_has_ack, FALSE) THEN
        UPDATE agrocosmos.deviation_episodes
           SET status          = 'resolved',
               acknowledged_by = COALESCE(acknowledged_by, NEW.acknowledged_by),
               acknowledged_at = COALESCE(acknowledged_at, NEW.acknowledged_at),
               resolved_by     = COALESCE(resolved_by, NEW.resolved_by),
               resolved_at     = COALESCE(resolved_at, NEW.resolved_at)
         WHERE episode_id = NEW.episode_id;
    ELSIF COALESCE(v_has_ack, FALSE) THEN
        UPDATE agrocosmos.deviation_episodes
           SET status          = CASE WHEN status = 'open' THEN 'acknowledged' ELSE status END,
               acknowledged_by = COALESCE(acknowledged_by, NEW.acknowledged_by),
               acknowledged_at = COALESCE(acknowledged_at, NEW.acknowledged_at)
         WHERE episode_id = NEW.episode_id;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_sync_episode_status
    AFTER UPDATE OF status ON deviations
    FOR EACH ROW
    EXECUTE FUNCTION fn_sync_episode_status();

-- Контроль совпадения зоны в связке M:N incident_deviations
CREATE OR REPLACE FUNCTION fn_incident_deviations_zone_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_inc_zone BIGINT;
    v_dev_zone BIGINT;
BEGIN
    SELECT zone_id INTO v_inc_zone
      FROM agrocosmos.dispatch_incidents
     WHERE incident_id = NEW.incident_id;

    SELECT s.zone_id INTO v_dev_zone
      FROM agrocosmos.deviations d
      JOIN agrocosmos.readings r ON r.reading_id = d.reading_id
      JOIN agrocosmos.sensors s  ON s.sensor_id = r.sensor_id
     WHERE d.deviation_id = NEW.deviation_id;

    IF v_inc_zone IS DISTINCT FROM v_dev_zone THEN
        RAISE EXCEPTION 'Нельзя связать обращение (zone_id=%) с отклонением другой зоны (zone_id=%).',
            v_inc_zone, v_dev_zone
            USING ERRCODE = 'P0001';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_incident_deviations_zone_guard
    BEFORE INSERT OR UPDATE ON incident_deviations
    FOR EACH ROW
    EXECUTE FUNCTION fn_incident_deviations_zone_guard();

CREATE OR REPLACE FUNCTION fn_prevent_incident_zone_shift()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    IF NEW.zone_id <> OLD.zone_id AND EXISTS (
        SELECT 1 FROM agrocosmos.incident_deviations WHERE incident_id = OLD.incident_id
    ) THEN
        RAISE EXCEPTION 'Запрещено менять зону обращения % при наличии связанных отклонений.',
            OLD.external_id
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_prevent_incident_zone_shift
    BEFORE UPDATE OF zone_id ON dispatch_incidents
    FOR EACH ROW
    EXECUTE FUNCTION fn_prevent_incident_zone_shift();

-- -----------------------------------------------------------------------------
-- 5. Неизменяемый общий журнал аудита (audit_log)
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION fn_audit_log_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION 'Журнал аудита (audit_log) неизменяем: % запрещён.', TG_OP
        USING ERRCODE = 'P0001';
END;
$$;

CREATE TRIGGER trg_audit_log_immutable
    BEFORE UPDATE OR DELETE ON audit_log
    FOR EACH ROW
    EXECUTE FUNCTION fn_audit_log_immutable();

CREATE OR REPLACE FUNCTION fn_audit_log_write()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = agrocosmos, pg_temp
AS $$
DECLARE
    v_pk_col TEXT := TG_ARGV[0];
    v_pk_val TEXT;
BEGIN
    v_pk_val := COALESCE(
        CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) ->> v_pk_col ELSE NULL END,
        CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) ->> v_pk_col ELSE NULL END
    );

    INSERT INTO agrocosmos.audit_log (
        table_name, record_pk, operation, changed_by, changed_at, old_data, new_data
    )
    VALUES (
        TG_TABLE_NAME,
        v_pk_val,
        TG_OP,
        agrocosmos.fn_actor_name(),
        NOW(),
        CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) ELSE NULL END,
        CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) ELSE NULL END
    );

    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_audit_zones
    AFTER INSERT OR UPDATE OR DELETE ON zones
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('zone_id');

CREATE TRIGGER trg_audit_growth_cycles
    AFTER INSERT OR UPDATE OR DELETE ON growth_cycles
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('cycle_id');

CREATE TRIGGER trg_audit_shift_reports
    AFTER INSERT OR UPDATE OR DELETE ON shift_reports
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('report_id');

CREATE TRIGGER trg_audit_supplies
    AFTER INSERT OR UPDATE OR DELETE ON supplies
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('supply_id');

CREATE TRIGGER trg_audit_consumptions
    AFTER INSERT OR UPDATE OR DELETE ON consumptions
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('consumption_id');

CREATE TRIGGER trg_audit_reserve_alerts
    AFTER INSERT OR UPDATE OR DELETE ON resource_reserve_alerts
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('alert_id');

CREATE TRIGGER trg_audit_sensor_limits
    AFTER INSERT OR UPDATE OR DELETE ON sensor_type_limits
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('limit_id');

CREATE TRIGGER trg_audit_deviations
    AFTER INSERT OR UPDATE OR DELETE ON deviations
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('deviation_id');

CREATE TRIGGER trg_audit_dispatch_incidents
    AFTER INSERT OR UPDATE OR DELETE ON dispatch_incidents
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log_write('incident_id');
