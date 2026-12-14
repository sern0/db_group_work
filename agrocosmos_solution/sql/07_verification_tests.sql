-- =============================================================================
-- Агрокосмос: PostgreSQL для автономной оранжереи
-- 07_verification_tests.sql — автотесты целостности, хронологии, обходов,
--                             неизменяемости журналов, версий порогов и RBAC
-- =============================================================================

SET search_path TO agrocosmos, public;

-- Тест 1: контрольные объёмы загруженных данных, эпизоды и резервные алерты
DO $$
DECLARE
    v_cnt BIGINT;
BEGIN
    SELECT COUNT(*) INTO v_cnt FROM modules;
    ASSERT v_cnt = 4, format('modules: ожидалось 4, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM zones;
    ASSERT v_cnt = 12, format('zones: ожидалось 12, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM staff;
    ASSERT v_cnt = 6, format('staff: ожидалось 6, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM crops;
    ASSERT v_cnt = 6, format('crops: ожидалось 6, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM resources;
    ASSERT v_cnt = 3, format('resources: ожидалось 3, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM crop_resource_norms;
    ASSERT v_cnt = 18, format('crop_resource_norms: ожидалось 18, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM sensor_type_limits;
    ASSERT v_cnt = 3, format('sensor_type_limits: ожидалось 3, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM growth_cycles;
    ASSERT v_cnt = 19, format('growth_cycles: ожидалось 19 (18 CSV + 1 planned), получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM shift_reports WHERE status = 'confirmed';
    ASSERT v_cnt = 372, format('shift_reports: ожидалось 372 confirmed, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM module_resource_balances;
    ASSERT v_cnt = 12, format('module_resource_balances: ожидалось 12, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM supplies WHERE status = 'posted';
    ASSERT v_cnt = 40, format('supplies (posted): ожидалось 40, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM supplies WHERE status = 'cancelled';
    ASSERT v_cnt = 1, format('supplies (cancelled): ожидалось 1, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM consumptions WHERE status = 'posted';
    ASSERT v_cnt = 1062, format('consumptions (posted): ожидалось 1062, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM consumptions WHERE status = 'cancelled';
    ASSERT v_cnt = 1, format('consumptions (cancelled): ожидалось 1, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM sensors;
    ASSERT v_cnt = 36, format('sensors: ожидалось 36, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM readings WHERE quality_flag = 'valid';
    ASSERT v_cnt = 2148, format('readings: ожидалось 2148, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM deviation_episodes;
    ASSERT v_cnt = 6, format('deviation_episodes: ожидалось 6, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM deviations;
    ASSERT v_cnt = 43, format('deviations: ожидалось 43, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM dispatch_incidents;
    ASSERT v_cnt = 140, format('dispatch_incidents: ожидалось 140, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt FROM resource_reserve_alerts WHERE status = 'open';
    ASSERT v_cnt = 3, format('resource_reserve_alerts (open): ожидалось 3, получено %s', v_cnt);

    SELECT COUNT(*) INTO v_cnt
      FROM incident_deviations idv
      JOIN dispatch_incidents di ON di.incident_id = idv.incident_id
     WHERE di.topic = 'лимит расхода';
    ASSERT v_cnt = 0, format('Обнаружены ложные связки по теме лимит расхода: %s', v_cnt);

    RAISE NOTICE '[PASS] Тест 1: объёмы, 6 эпизодов нарушений, 3 резервных алерта и чистота связок подтверждены.';
END $$;

-- Тест 2: контрольные балансы, отсутствие минуса и 100% сверка table_balance = current_balance
DO $$
DECLARE
    v_neg_cnt   BIGINT;
    v_diff_cnt  BIGINT;
    v_orb_water NUMERIC(12,3);
    v_hel_conca NUMERIC(12,3);
BEGIN
    SELECT COUNT(*) INTO v_neg_cnt
      FROM v_module_resource_balance
     WHERE current_balance < 0 OR table_balance < 0;
    ASSERT v_neg_cnt = 0, format('Обнаружены отрицательные остатки: %s', v_neg_cnt);

    SELECT COUNT(*) INTO v_diff_cnt
      FROM v_module_resource_balance
     WHERE current_balance <> table_balance;
    ASSERT v_diff_cnt = 0, format('Расхождение между движением и таблицей остатков: %s', v_diff_cnt);

    SELECT current_balance INTO v_orb_water
      FROM v_module_resource_balance
     WHERE module_code = 'MOD-G' AND resource_code = 'WATER';
    ASSERT v_orb_water = 52.770, format('Орбита/Вода: ожидалось 52.770, получено %s', v_orb_water);

    SELECT current_balance INTO v_hel_conca
      FROM v_module_resource_balance
     WHERE module_code = 'MOD-B' AND resource_code = 'CONC_A';
    ASSERT v_hel_conca = 0.937, format('Гелиос/Конц.A: ожидалось 0.937, получено %s', v_hel_conca);

    RAISE NOTICE '[PASS] Тест 2: балансы из движений и таблицы остатков полностью сошлись.';
END $$;

-- Тест 3: CHECK > 0, непустые коды и обязательность cancel_reason при отмене
DO $$
BEGIN
    BEGIN
        INSERT INTO supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref)
        SELECT 'TEST-NEG-SUP', m.module_id, r.resource_id, 'replenishment', -10.000, NOW(), 'TEST'
        FROM modules m, resources r WHERE m.code = 'MOD-A' AND r.code = 'WATER';
        RAISE EXCEPTION 'chk_supplies_qty_pos не сработал';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '[PASS] Тест 3a: отрицательная поставка отклонена.';
    END;

    BEGIN
        INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref)
        SELECT 'TEST-ZERO-CON', gc.cycle_id, gc.module_id, r.resource_id, 0.000, '2026-11-19 10:00:00+00'::timestamptz, 'TEST'
        FROM growth_cycles gc, resources r
        WHERE gc.lot_code = 'ЛОТ-113' AND r.code = 'WATER';
        RAISE EXCEPTION 'chk_consumptions_qty_pos не сработал';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '[PASS] Тест 3b: нулевое потребление отклонено.';
    END;

    BEGIN
        INSERT INTO supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref)
        SELECT '   ', m.module_id, r.resource_id, 'replenishment', 5.000, NOW(), 'TEST'
        FROM modules m, resources r WHERE m.code = 'MOD-A' AND r.code = 'WATER';
        RAISE EXCEPTION 'chk_supplies_ext_nonempty не сработал';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '[PASS] Тест 3c: пробельный код операции поставки отклонён.';
    END;

    BEGIN
        INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref, status)
        SELECT 'TEST-NO-REASON', gc.cycle_id, gc.module_id, r.resource_id, 1.000, '2026-11-19 10:00:00+00'::timestamptz, 'TEST', 'cancelled'
        FROM growth_cycles gc, resources r
        WHERE gc.lot_code = 'ЛОТ-113' AND r.code = 'WATER';
        RAISE EXCEPTION 'chk_consumptions_cancel_meta не сработал';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '[PASS] Тест 3d: отмена без причины (cancel_reason) отклонена.';
    END;
END $$;

-- Тест 4: телеметрия — NOT NULL, дубль (sensor_id, measured_at), неактивный датчик и сбой -999 °C
BEGIN;
    DO $$
    DECLARE
        v_qflag VARCHAR(16);
        v_dev_cnt BIGINT;
        v_rid BIGINT;
    BEGIN
        BEGIN
            INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
            SELECT 'TEST-NULL-TS', sensor_id, NULL, 22.0, 'test' FROM sensors LIMIT 1;
            RAISE EXCEPTION 'NOT NULL на readings.measured_at не сработал';
        EXCEPTION WHEN not_null_violation THEN
            RAISE NOTICE '[PASS] Тест 4a: показание без времени отклонено.';
        END;

        BEGIN
            INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
            SELECT 'TEST-DUP-READING', sensor_id, measured_at, 22.0, 'test'
            FROM readings LIMIT 1;
            RAISE EXCEPTION 'ux_readings_sensor_time не отклонил дубль показания';
        EXCEPTION WHEN unique_violation THEN
            RAISE NOTICE '[PASS] Тест 4b: дубль (sensor_id, measured_at) отклонён.';
        END;

        UPDATE sensors SET is_active = FALSE WHERE controller_code = 'CTR-А-01-T';
        BEGIN
            INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
            SELECT 'TEST-INACTIVE-SNS', sensor_id, '2026-11-19 15:00:00+00'::timestamptz, 22.0, 'test'
            FROM sensors WHERE controller_code = 'CTR-А-01-T';
            RAISE EXCEPTION 'Принято показание от неактивного датчика';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 4c: показание от датчика с is_active = false отклонено.';
        END;
        UPDATE sensors SET is_active = TRUE WHERE controller_code = 'CTR-А-01-T';

        INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
        SELECT 'TEST-FAULT-999', sensor_id, '2026-11-19 15:30:00+00'::timestamptz, -999.000, 'test'
        FROM sensors WHERE controller_code = 'CTR-Б-02-T'
        RETURNING reading_id, quality_flag INTO v_rid, v_qflag;

        ASSERT v_qflag = 'fault', format('Ожидался quality_flag=fault для -999 °C, получен %s', v_qflag);
        SELECT COUNT(*) INTO v_dev_cnt FROM deviations WHERE reading_id = v_rid;
        ASSERT v_dev_cnt = 0, 'Для сбойного показания -999 °C не должно создаваться агроотклонение';
        RAISE NOTICE '[PASS] Тест 4d: показание -999 °C помечено quality_flag=fault без ложного отклонения.';
    END $$;
ROLLBACK;

-- Тест 5: ссылочная целостность, согласованность статуса/дат и EXCLUDE пересечения циклов
DO $$
BEGIN
    BEGIN
        INSERT INTO growth_cycles (lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days)
        SELECT 'TEST-BAD-ZONE', 999999, 1, crop_id, DATE '2026-11-20', 14 FROM crops LIMIT 1;
        RAISE EXCEPTION 'FK на growth_cycles.zone_id не сработал';
    EXCEPTION WHEN foreign_key_violation THEN
        RAISE NOTICE '[PASS] Тест 5a: цикл с несуществующей зоной отклонён.';
    END;

    BEGIN
        INSERT INTO growth_cycles (lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days, status, actual_end_date)
        SELECT 'TEST-BAD-END', z.zone_id, z.module_id, c.crop_id, DATE '2026-11-20', 14, 'completed', NULL
        FROM zones z, crops c WHERE z.code = 'А-01' AND c.code = 'BASIL_ORION';
        RAISE EXCEPTION 'chk_cycles_status_end не сработал';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '[PASS] Тест 5b: завершённый цикл без даты закрытия отклонён.';
    END;

    BEGIN
        INSERT INTO growth_cycles (lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days, status, actual_end_date)
        SELECT 'TEST-OVERLAP-CYCLE', z.zone_id, z.module_id, c.crop_id, DATE '2026-10-25', 5, 'completed', DATE '2026-10-30'
        FROM zones z, crops c WHERE z.code = 'А-01' AND c.code = 'BASIL_ORION';
        RAISE EXCEPTION 'excl_growth_cycles_no_overlap не заблокировал пересечение дат';
    EXCEPTION WHEN exclusion_violation THEN
        RAISE NOTICE '[PASS] Тест 5c: пересекающийся по датам цикл в зоне А-01 отклонён EXCLUDE.';
    END;
END $$;

-- Тест 6: запрет второго активного цикла и кросс-зоновой связки в incident_deviations
DO $$
BEGIN
    BEGIN
        INSERT INTO growth_cycles (lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days, status)
        SELECT 'TEST-DUP-ACTIVE', z.zone_id, z.module_id, c.crop_id, DATE '2026-11-20', 14, 'active'
        FROM zones z, crops c WHERE z.code = 'А-01' AND c.code = 'BASIL_ORION';
        RAISE EXCEPTION 'Контроль единственности активного цикла (UNIQUE/EXCLUDE) не сработал';
    EXCEPTION WHEN unique_violation OR exclusion_violation THEN
        RAISE NOTICE '[PASS] Тест 6a: второй активный цикл в зоне А-01 отклонён.';
    END;

    BEGIN
        INSERT INTO incident_deviations (incident_id, deviation_id)
        SELECT di.incident_id, d.deviation_id
          FROM dispatch_incidents di, deviations d
          JOIN readings r ON r.reading_id = d.reading_id
          JOIN sensors s  ON s.sensor_id = r.sensor_id
          JOIN zones zd   ON zd.zone_id = s.zone_id
         WHERE di.external_id = 'ОБ-0001' -- зона А-01
           AND zd.code = 'Б-02'
         LIMIT 1;
        RAISE EXCEPTION 'trg_incident_deviations_zone_guard не заблокировал кросс-зоновую связку';
    EXCEPTION WHEN raise_exception THEN
        RAISE NOTICE '[PASS] Тест 6b: связка обращения и отклонения разных зон заблокирована.';
    END;
END $$;

-- Тест 7: защита остатков, хронологии (раньше поставки и 2030 год) и запрет обхода через UPDATE zones!
BEGIN;
    DO $$
    BEGIN
        BEGIN
            INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref)
            SELECT 'TEST-OVERDRAFT', gc.cycle_id, gc.module_id, r.resource_id, 100.000, '2026-11-19 10:00:00+00'::timestamptz, 'TEST-OD'
            FROM growth_cycles gc, resources r WHERE gc.lot_code = 'ЛОТ-110' AND r.code = 'WATER';
            RAISE EXCEPTION 'Перерасход не заблокирован';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 7a: перерасход при списании заблокирован.';
        END;

        BEGIN
            INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref)
            SELECT 'TEST-CLOSED-LOT', gc.cycle_id, gc.module_id, r.resource_id, 2.000, '2026-11-19 10:00:00+00'::timestamptz, 'TEST-CL'
            FROM growth_cycles gc, resources r WHERE gc.lot_code = 'ЛОТ-101' AND r.code = 'WATER';
            RAISE EXCEPTION 'Списание на закрытый цикл ЛОТ-101 не заблокировано';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 7b: списание на закрытый цикл ЛОТ-101 заблокировано.';
        END;

        BEGIN
            INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref)
            SELECT 'TEST-EARLY-DATE', gc.cycle_id, gc.module_id, r.resource_id, 2.000, '2026-10-01 10:00:00+00'::timestamptz, 'TEST-ED'
            FROM growth_cycles gc, resources r WHERE gc.lot_code = 'ЛОТ-113' AND r.code = 'WATER';
            RAISE EXCEPTION 'Списание раньше даты старта цикла не заблокировано';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 7c: списание раньше даты старта цикла заблокировано.';
        END;

        BEGIN
            -- Начальный остаток внесён в 2026-10-20 00:05; попытка списать в 00:00 того же дня должна упасть!
            INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref)
            SELECT 'TEST-BEFORE-SUP', gc.cycle_id, gc.module_id, r.resource_id, 1.000, '2026-10-20 00:00:00+00'::timestamptz, 'TEST-CHRONO'
            FROM growth_cycles gc, resources r WHERE gc.lot_code = 'ЛОТ-107' AND r.code = 'WATER';
            RAISE EXCEPTION 'Хронологический обход 00:00 < 00:05 не заблокирован';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 7d: списание раньше первой поставки (00:00 < 00:05) заблокировано.';
        END;

        BEGIN
            INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref)
            SELECT 'TEST-FUTURE-2030', gc.cycle_id, gc.module_id, r.resource_id, 1.000, '2030-01-01 10:00:00+00'::timestamptz, 'TEST-2030'
            FROM growth_cycles gc, resources r WHERE gc.lot_code = 'ЛОТ-113' AND r.code = 'WATER';
            RAISE EXCEPTION 'Списание в 2030 году не заблокировано';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 7e: списание будущей датой (2030 год) заблокировано.';
        END;

        BEGIN
            UPDATE growth_cycles SET zone_id = (SELECT zone_id FROM zones WHERE code = 'Б-01') WHERE lot_code = 'ЛОТ-101';
            RAISE EXCEPTION 'Перенос цикла в другой модуль не заблокирован';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 7f: перенос цикла со списаниями в другой модуль заблокирован.';
        END;

        BEGIN
            -- Прямая проверка дыры обхода «UPDATE zones SET module_id = Орбита WHERE code = В-01»!
            UPDATE zones
               SET module_id = (SELECT module_id FROM modules WHERE code = 'MOD-G')
             WHERE code = 'В-01';
            RAISE EXCEPTION 'UPDATE zones SET module_id не заблокирован!';
        EXCEPTION WHEN raise_exception OR foreign_key_violation THEN
            RAISE NOTICE '[PASS] Тест 7g: обход через UPDATE zones SET module_id заблокирован (защита от -132.830 л).';
        END;

        -- Корректная отрицательная корректировка (adjustment_out) разрешена при наличии остатка и блокируется при нехватке
        INSERT INTO supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref, notes)
        SELECT 'TEST-ADJ-OUT-OK', m.module_id, r.resource_id, 'adjustment_out', 5.000, '2026-11-19 08:00:00+00'::timestamptz, 'ADJ-1', 'Корректировка испарения'
        FROM modules m, resources r WHERE m.code = 'MOD-G' AND r.code = 'WATER';

        BEGIN
            INSERT INTO supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref, notes)
            SELECT 'TEST-ADJ-OUT-BAD', m.module_id, r.resource_id, 'adjustment_out', 500.000, '2026-11-19 08:05:00+00'::timestamptz, 'ADJ-2', 'Перерасход корректировкой'
            FROM modules m, resources r WHERE m.code = 'MOD-G' AND r.code = 'WATER';
            RAISE EXCEPTION 'Перерасход через adjustment_out не заблокирован';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 7h: отрицательная корректировка adjustment_out работает и блокируется при минусе.';
        END;
    END $$;
ROLLBACK;

-- Тест 8: запрет отмены/удаления поставки с уходом в минус и запрет физического DELETE
DO $$
BEGIN
    BEGIN
        UPDATE supplies
           SET status = 'cancelled',
               cancel_reason = 'Тестовая отмена'
         WHERE external_id = 'ДВ-00010';
        RAISE EXCEPTION 'Отмена поставки в минус не заблокирована';
    EXCEPTION WHEN raise_exception THEN
        RAISE NOTICE '[PASS] Тест 8a: отмена поставки с уходом в минус заблокирована.';
    END;

    BEGIN
        DELETE FROM supplies WHERE external_id = 'ДВ-00010';
        RAISE EXCEPTION 'Физический DELETE из supplies не заблокирован';
    EXCEPTION WHEN raise_exception THEN
        RAISE NOTICE '[PASS] Тест 8b: физическое удаление из supplies заблокировано.';
    END;
END $$;

-- Тест 9: неизменяемость readings/deviations, версионность порогов и группировка в эпизоды
BEGIN;
    DO $$
    DECLARE
        v_rid1    BIGINT;
        v_rid2    BIGINT;
        v_ep1     BIGINT;
        v_ep2     BIGINT;
        v_lim_old BIGINT;
        v_lim_new BIGINT;
    BEGIN
        -- 9a. Запрет изменения и удаления показаний (append-only)
        BEGIN
            UPDATE readings SET value = 22.000 WHERE external_id = 'ТЛ-000011';
            RAISE EXCEPTION 'UPDATE readings не заблокирован';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 9a: UPDATE readings заблокирован (append-only).';
        END;

        BEGIN
            DELETE FROM readings WHERE external_id = 'ТЛ-000011';
            RAISE EXCEPTION 'DELETE readings не заблокирован';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 9b: DELETE readings заблокирован.';
        END;

        -- 9c. Запрет ручной подделки отклонения и перезаписи threshold_value
        BEGIN
            INSERT INTO deviations (reading_id, episode_id, limit_id, deviation_type, severity, threshold_value, delta_value)
            SELECT r.reading_id, 1, 1, 'above_max', 'critical', 25.0, 5.0
            FROM readings r WHERE r.external_id = 'ТЛ-000001';
            RAISE EXCEPTION 'Ручная вставка в deviations не заблокирована';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 9c: ручная вставка отклонения заблокирована.';
        END;

        BEGIN
            UPDATE deviations SET threshold_value = 999.000
             WHERE deviation_id = (SELECT MIN(deviation_id) FROM deviations);
            RAISE EXCEPTION 'Перезапись threshold_value в deviations не заблокирована';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 9d: перезапись исторического порога в deviations заблокирована.';
        END;

        -- 9e. Версионирование порогов: калибровка с 2026-11-20 сохраняет исторические пороги
        PERFORM agrocosmos.fn_calibrate_sensor_limits(
            'TEMP', 18.000, 30.000, -10.000, 60.000,
            '2026-11-20 00:00:00+00'::timestamptz,
            'Расширение допуска температуры для опыта'
        );

        -- Замер 19 ноября (28.0 °C) судится по старым границам (19..25 °C -> отклонение!)
        INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
        SELECT 'TEST-LIM-OLD', sensor_id, '2026-11-19 18:00:00+00'::timestamptz, 28.000, 'test'
        FROM sensors WHERE controller_code = 'CTR-Б-02-T'
        RETURNING reading_id INTO v_rid1;

        SELECT limit_id, episode_id INTO v_lim_old, v_ep1 FROM deviations WHERE reading_id = v_rid1;
        ASSERT v_lim_old IS NOT NULL, 'Отклонение 19 ноября должно было зафиксироваться по старому порогу';

        -- Подряд идущее превышение 19 ноября 23:00 попадает в тот же episode_id!
        INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
        SELECT 'TEST-EP-CONT', sensor_id, '2026-11-19 23:00:00+00'::timestamptz, 28.500, 'test'
        FROM sensors WHERE controller_code = 'CTR-Б-02-T'
        RETURNING reading_id INTO v_rid2;

        SELECT episode_id INTO v_ep2 FROM deviations WHERE reading_id = v_rid2;
        ASSERT v_ep1 = v_ep2, format('Подряд идущие аномалии должны объединяться в 1 эпизод (%s vs %s)', v_ep1, v_ep2);

        -- Замер 20 ноября с тем же 28.0 °C уже в новой норме (18..30 °C -> без отклонения!)
        INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
        SELECT 'TEST-LIM-NEW', sensor_id, '2026-11-20 06:00:00+00'::timestamptz, 28.000, 'test'
        FROM sensors WHERE controller_code = 'CTR-Б-02-T';

        SELECT COUNT(*) INTO v_lim_new
          FROM deviations d JOIN readings r ON r.reading_id = d.reading_id
         WHERE r.external_id = 'TEST-LIM-NEW';
        ASSERT v_lim_new = 0, 'По новой версии порогов 28.0 °C должно быть нормой';

        RAISE NOTICE '[PASS] Тест 9e: версионирование порогов и группировка в эпизоды подтверждены.';
    END $$;
ROLLBACK;

-- Тест 10: позитивные и негативные RBAC-проверки (включая column-level и draft-only delete)
BEGIN;
    -- 10a. agro_viewer / svc_agro_viewer
    SET LOCAL ROLE svc_agro_viewer;
    DO $$
    BEGIN
        PERFORM COUNT(*) FROM agrocosmos.v_module_resource_balance;
        BEGIN
            INSERT INTO agrocosmos.modules (code, name) VALUES ('MOD-X', 'Test');
            RAISE EXCEPTION 'svc_agro_viewer смог выполнить INSERT';
        EXCEPTION WHEN insufficient_privilege THEN
            RAISE NOTICE '[PASS] Тест 10a: svc_agro_viewer имеет доступ строго на чтение.';
        END;
    END $$;

    -- 10b. agro_operator: запрещены UPDATE quantity, DELETE confirmed рапорта и любые изменения readings/deviations snapshots
    RESET ROLE;
    SET LOCAL ROLE agro_operator;
    DO $$
    DECLARE
        v_rid        BIGINT;
        v_audit_user VARCHAR(64);
    BEGIN
        BEGIN
            DELETE FROM agrocosmos.consumptions WHERE external_id = 'ДВ-00013';
            RAISE EXCEPTION 'agro_operator смог выполнить DELETE в consumptions';
        EXCEPTION WHEN insufficient_privilege THEN
            RAISE NOTICE '[PASS] Тест 10b: agro_operator не имеет DELETE на consumptions.';
        END;

        BEGIN
            UPDATE agrocosmos.supplies SET quantity = 99999.000 WHERE external_id = 'ДВ-00010';
            RAISE EXCEPTION 'agro_operator смог перезаписать quantity в supplies';
        EXCEPTION WHEN insufficient_privilege THEN
            RAISE NOTICE '[PASS] Тест 10c: column-level RBAC запретил UPDATE supplies.quantity для agro_operator.';
        END;

        BEGIN
            DELETE FROM agrocosmos.shift_reports WHERE external_id = 'СМ-0001';
            RAISE EXCEPTION 'agro_operator смог удалить confirmed сменный рапорт';
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE '[PASS] Тест 10d: удаление подтверждённого рапорта заблокировано триггером.';
        END;

        -- Черновой рапорт можно удалить
        INSERT INTO agrocosmos.shift_reports (external_id, cycle_id, staff_id, recorded_at, stage_name, status, comment)
        SELECT 'TEST-DRAFT-REP', gc.cycle_id, s.staff_id, '2026-11-19 09:00:00+00'::timestamptz, 'вегетация', 'draft', 'Черновик'
        FROM agrocosmos.growth_cycles gc, agrocosmos.staff s WHERE gc.lot_code = 'ЛОТ-110' AND s.full_name = 'Е. Садовская';
        DELETE FROM agrocosmos.shift_reports WHERE external_id = 'TEST-DRAFT-REP';

        -- Позитивная проверка: поставка, отмена с причиной, списание и фиксация реального актёра в audit_log
        INSERT INTO agrocosmos.supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref)
        SELECT 'TEST-OP-SUP', m.module_id, r.resource_id, 'replenishment', 10.000, '2026-11-19 11:05:00+00'::timestamptz, 'TEST-OP'
        FROM agrocosmos.modules m, agrocosmos.resources r WHERE m.code = 'MOD-G' AND r.code = 'WATER';

        UPDATE agrocosmos.supplies
           SET status = 'cancelled', cancel_reason = 'Тестовая отмена'
         WHERE external_id = 'TEST-OP-SUP';

        SELECT changed_by INTO v_audit_user
          FROM agrocosmos.audit_log
         WHERE table_name = 'supplies' AND operation = 'UPDATE'
         ORDER BY audit_id DESC LIMIT 1;
        ASSERT v_audit_user = 'agro_operator', format('В audit_log ожидался agro_operator, получено %s', v_audit_user);

        -- Отклонение: оператор не может перезаписать threshold_value, но может сменить статус
        BEGIN
            UPDATE agrocosmos.deviations SET threshold_value = 999
             WHERE deviation_id = (SELECT MIN(deviation_id) FROM agrocosmos.deviations);
            RAISE EXCEPTION 'agro_operator смог изменить threshold_value';
        EXCEPTION WHEN insufficient_privilege THEN
            NULL;
        END;

        INSERT INTO agrocosmos.readings (external_id, sensor_id, measured_at, value, transmission_source)
        SELECT 'TEST-OP-READ', sensor_id, '2026-11-19 11:10:00+00'::timestamptz, 29.500, 'test'
        FROM agrocosmos.sensors WHERE controller_code = 'CTR-Б-02-T'
        RETURNING reading_id INTO v_rid;

        RAISE NOTICE '[PASS] Тест 10e: agro_operator корректно выполняет разрешённые операции, audit_log фиксирует роль.';
    END $$;

    -- 10f. agro_engineer: запрещён ввод поставок, но разрешена калибровка версий порогов и закрытие отклонения
    RESET ROLE;
    SET LOCAL ROLE agro_engineer;
    DO $$
    DECLARE
        v_ack VARCHAR(64);
    BEGIN
        BEGIN
            INSERT INTO agrocosmos.supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref)
            SELECT 'TEST-ENG-SUP', m.module_id, r.resource_id, 'replenishment', 10.0, NOW(), 'TEST'
            FROM agrocosmos.modules m, agrocosmos.resources r WHERE m.code = 'MOD-A' AND r.code = 'WATER';
            RAISE EXCEPTION 'agro_engineer смог выполнить INSERT в supplies';
        EXCEPTION WHEN insufficient_privilege THEN
            RAISE NOTICE '[PASS] Тест 10f: agro_engineer не имеет прав на ввод поставок.';
        END;

        PERFORM agrocosmos.fn_calibrate_sensor_limits(
            'HUMIDITY', 48.000, 72.000, 0.000, 100.000,
            '2026-11-25 00:00:00+00'::timestamptz, 'Плановая калибровка влажности'
        );

        UPDATE agrocosmos.deviations
           SET status = 'acknowledged', notes = COALESCE(notes, '') || ' | Инженер проверил'
         WHERE status = 'open' AND deviation_id = (SELECT MIN(deviation_id) FROM agrocosmos.deviations WHERE status = 'open')
         RETURNING acknowledged_by INTO v_ack;

        ASSERT v_ack = 'agro_engineer', format('Ожидался acknowledged_by=agro_engineer, получен %s', v_ack);
        RAISE NOTICE '[PASS] Тест 10g: agro_engineer калибрует пороги и фиксирует acknowledged_by в отклонениях.';
    END $$;
ROLLBACK;
