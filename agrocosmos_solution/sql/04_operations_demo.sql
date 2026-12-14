-- =============================================================================
-- Агрокосмос: PostgreSQL для автономной оранжереи
-- 04_operations_demo.sql — сквозной бизнес-сценарий под рабочими ролями RBAC
-- Выполняется внутри транзакции с ROLLBACK для многократного воспроизведения.
-- =============================================================================

BEGIN;
SET search_path TO agrocosmos, public;

-- Переключаемся на рабочую роль оператора (все операции ниже идут НЕ от суперпользователя)
SET LOCAL ROLE agro_operator;

-- -----------------------------------------------------------------------------
-- Сценарий 1: Блокировка дубля активного цикла, закрытие ЛОТ-113 и запуск ЛОТ-120
-- -----------------------------------------------------------------------------

-- 1.1. Попытка запустить второй активный цикл в занятой зоне А-01 блокируется индексом
DO $$
BEGIN
    INSERT INTO growth_cycles (lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days, status)
    SELECT 'ЛОТ-DUP-DEMO', z.zone_id, z.module_id, c.crop_id, DATE '2026-11-19', 16, 'active'
    FROM zones z, crops c WHERE z.code = 'А-01' AND c.code = 'ARUGULA_SPUTNIK';
    RAISE EXCEPTION 'Ожидалась блокировка второго активного цикла в зоне А-01';
EXCEPTION WHEN unique_violation OR exclusion_violation THEN
    RAISE NOTICE '[DEMO] Второй активный цикл в занятой зоне А-01 заблокирован (EXCLUDE / UNIQUE).';
END $$;

-- 1.2. Закрываем текущий активный цикл ЛОТ-113 в зоне А-01
UPDATE growth_cycles
   SET status = 'completed',
       actual_end_date = DATE '2026-11-19'
 WHERE lot_code = 'ЛОТ-113'
RETURNING cycle_id, lot_code, status, actual_end_date;

-- 1.3. Запускаем новый цикл ЛОТ-120 (Руккола «Спутник») в освободившейся зоне А-01
INSERT INTO growth_cycles (
    lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days, status
)
SELECT
    'ЛОТ-120',
    z.zone_id,
    z.module_id,
    c.crop_id,
    DATE '2026-11-19',
    16,
    'active'
FROM zones z, crops c
WHERE z.code = 'А-01'
  AND c.code = 'ARUGULA_SPUTNIK'
RETURNING cycle_id, lot_code, zone_id, module_id, crop_id, start_date, status;

-- 1.4. Регистрируем подтверждённый сменный рапорт по новому циклу
INSERT INTO shift_reports (external_id, cycle_id, staff_id, recorded_at, stage_name, status, comment)
SELECT
    'СМ-9001',
    gc.cycle_id,
    s.staff_id,
    '2026-11-19 08:00:00+00'::timestamptz,
    'укоренение / проращивание',
    'confirmed',
    'Цикл ЛОТ-120 запущен в зоне А-01 после закрытия ЛОТ-113'
FROM growth_cycles gc, staff s
WHERE gc.lot_code = 'ЛОТ-120'
  AND s.full_name = 'Е. Садовская'
RETURNING report_id, external_id, status, created_by;

SELECT lot_code, module_name, zone_code, crop_name, status, current_stage
  FROM v_growth_cycles_current
 WHERE lot_code IN ('ЛОТ-113', 'ЛОТ-120')
 ORDER BY lot_code;

-- -----------------------------------------------------------------------------
-- Сценарий 2: Контроль остатков, перерасход, поставка, сторнирование, отмена, черновик
-- -----------------------------------------------------------------------------

-- 2.1. Исходный остаток воды в Куполе «Орбита» (52.770 л) и активный резервный алерт
SELECT module_name, resource_name, current_balance, table_balance, unit
  FROM v_module_resource_balance
 WHERE module_code = 'MOD-G' AND resource_code = 'WATER';

-- 2.2. Попытка списания 100 л воды (при остатке 52.770 л) блокируется триггером перерасхода
DO $$
BEGIN
    INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref)
    SELECT 'ДВ-DEMO-OD', gc.cycle_id, gc.module_id, r.resource_id, 100.000, '2026-11-19 05:00:00+00'::timestamptz, 'DEMO-OD'
    FROM growth_cycles gc, resources r
    WHERE gc.lot_code = 'ЛОТ-110' AND r.code = 'WATER';
    RAISE EXCEPTION 'Ожидалась блокировка перерасхода';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE '[DEMO] Перерасход 100 л воды в Куполе «Орбита» заблокирован триггером: %', SQLERRM;
END $$;

-- 2.3. Попытка списания на закрытый цикл ЛОТ-101 также блокируется триггером
DO $$
BEGIN
    INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref)
    SELECT 'ДВ-DEMO-CLOSED', gc.cycle_id, gc.module_id, r.resource_id, 5.000, '2026-11-19 05:05:00+00'::timestamptz, 'DEMO-CL'
    FROM growth_cycles gc, resources r
    WHERE gc.lot_code = 'ЛОТ-101' AND r.code = 'WATER';
    RAISE EXCEPTION 'Ожидалась блокировка списания на закрытый цикл';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE '[DEMO] Списание на закрытый цикл ЛОТ-101 заблокировано: %', SQLERRM;
END $$;

-- 2.4. Пополнение воды на 120 л в Купол «Орбита» (автоматически закрывает открытый алерт дефицита!)
INSERT INTO supplies (
    external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref, notes
)
SELECT
    'ДВ-99001',
    m.module_id,
    r.resource_id,
    'replenishment',
    120.000,
    '2026-11-19 06:00:00+00'::timestamptz,
    'ПОП-Г-19/11',
    'Внеплановое пополнение воды в Куполе «Орбита»'
FROM modules m, resources r
WHERE m.code = 'MOD-G' AND r.code = 'WATER'
RETURNING supply_id, external_id, quantity, status, created_by;

-- 2.5. Плановое списание 6.250 л воды на активный цикл ЛОТ-110
INSERT INTO consumptions (
    external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref, notes
)
SELECT
    'ДВ-99002',
    gc.cycle_id,
    gc.module_id,
    r.resource_id,
    6.250,
    '2026-11-19 10:00:00+00'::timestamptz,
    'НОР-ЛОТ-110-31-а',
    'Плановый полив по счётчику'
FROM growth_cycles gc, resources r
WHERE gc.lot_code = 'ЛОТ-110' AND r.code = 'WATER'
RETURNING consumption_id, external_id, quantity, status, created_by;

-- 2.6. Частичное исправление через сторнирующую запись (reversal) на 1.250 л без редактирования ДВ-99002
INSERT INTO consumptions (
    external_id, cycle_id, module_id, resource_id, consumption_type, reversal_of_id,
    quantity, occurred_at, document_ref, notes
)
SELECT
    'ДВ-99002-REV',
    c.cycle_id,
    c.module_id,
    c.resource_id,
    'reversal',
    c.consumption_id,
    1.250,
    '2026-11-19 10:05:00+00'::timestamptz,
    'СТР-ЛОТ-110-31',
    'Сторнирование пересчитанной поправки счётчика (-1.250 л к расходу)'
FROM consumptions c
WHERE c.external_id = 'ДВ-99002'
RETURNING consumption_id, external_id, consumption_type, reversal_of_id, quantity;

-- 2.7. Ошибочный повторный ввод (15 л) и его отмена с обязательной причиной
INSERT INTO consumptions (
    external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref, notes
)
SELECT
    'ДВ-99003',
    gc.cycle_id,
    gc.module_id,
    r.resource_id,
    15.000,
    '2026-11-19 10:15:00+00'::timestamptz,
    'НОР-ЛОТ-110-ERR',
    'Ошибочный повторный ввод оператора'
FROM growth_cycles gc, resources r
WHERE gc.lot_code = 'ЛОТ-110' AND r.code = 'WATER';

-- Остаток до отмены (52.770 + 120.000 - 6.250 + 1.250 - 15.000 = 152.770 л)
SELECT module_name, resource_name, current_balance AS balance_before_cancel, table_balance, unit
  FROM v_module_resource_balance
 WHERE module_code = 'MOD-G' AND resource_code = 'WATER';

UPDATE consumptions
   SET status = 'cancelled',
       cancel_reason = 'Ошибочный повторный ввод смены',
       notes = notes || ' [отменено диспетчером]'
 WHERE external_id = 'ДВ-99003'
RETURNING consumption_id, external_id, quantity, status, cancelled_by, cancelled_at, cancel_reason;

-- Остаток после отмены (восстановлен до 167.770 л)
SELECT module_name, resource_name, current_balance AS balance_after_cancel, table_balance, unit
  FROM v_module_resource_balance
 WHERE module_code = 'MOD-G' AND resource_code = 'WATER';

-- 2.8. Физическое удаление разрешено ТОЛЬКО для чернового сменного рапорта (status = 'draft')
INSERT INTO shift_reports (external_id, cycle_id, staff_id, recorded_at, stage_name, status, comment)
SELECT
    'СМ-9999-DRAFT',
    gc.cycle_id,
    s.staff_id,
    '2026-11-19 08:05:00+00'::timestamptz,
    'укоренение / проращивание',
    'draft',
    'Черновой ввод'
FROM growth_cycles gc, staff s
WHERE gc.lot_code = 'ЛОТ-120' AND s.full_name = 'Е. Садовская';

DELETE FROM shift_reports
 WHERE external_id = 'СМ-9999-DRAFT'
RETURNING report_id, external_id, status;

-- -----------------------------------------------------------------------------
-- Сценарий 3: Телеметрия (сбой датчика vs аномалия), эпизоды и работа инженера
-- -----------------------------------------------------------------------------

-- 3.1. Сбойное показание -999 °C маркируется quality_flag = 'fault' и НЕ создаёт агроотклонение
INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
SELECT
    'ТЛ-990000-FAULT',
    s.sensor_id,
    '2026-11-19 07:00:00+00'::timestamptz,
    -999.000,
    'шлюз станции / обрыв линии'
FROM sensors s
WHERE s.controller_code = 'CTR-Б-02-T'
RETURNING reading_id, external_id, value, quality_flag;

-- 3.2. Поступление показания 28.4 °C (норма 19..25 °C) создаёт эпизод и отклонение с привязкой к limit_id
INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
SELECT
    'ТЛ-990001',
    s.sensor_id,
    '2026-11-19 07:30:00+00'::timestamptz,
    28.400,
    'шлюз станции / цикл утро'
FROM sensors s
WHERE s.controller_code = 'CTR-Б-02-T'
RETURNING reading_id, external_id, measured_at, value, quality_flag;

SELECT reading_code, episode_id, limit_id, module_name, zone_code, channel_name,
       value, normal_max, delta_value, severity, status
  FROM v_telemetry_deviations
 WHERE reading_code = 'ТЛ-990001';

-- 3.3. Регистрация диспетчерского обращения и связка M:N с отклонением той же зоны
INSERT INTO dispatch_incidents (
    external_id, zone_id, staff_id, recorded_at, topic, message_text,
    action_summary, status, channel, due_at
)
SELECT
    'ОБ-9001',
    z.zone_id,
    st.staff_id,
    '2026-11-19 08:10:00+00'::timestamptz,
    'тепловая нагрузка',
    'Повторный перегрев секции Б-02 до 28.4 °C по датчику CTR-Б-02-T',
    'Внеплановая ревизия клапана охлаждения Б-02',
    'open',
    'диспетчерский терминал',
    '2026-11-19 14:00:00+00'::timestamptz
FROM zones z, staff st
WHERE z.code = 'Б-02' AND st.full_name = 'М. Пахомов'
RETURNING incident_id, external_id, topic, status;

INSERT INTO incident_deviations (incident_id, deviation_id)
SELECT di.incident_id, d.deviation_id
  FROM dispatch_incidents di, deviations d
  JOIN readings r ON r.reading_id = d.reading_id
 WHERE di.external_id = 'ОБ-9001'
   AND r.external_id = 'ТЛ-990001'
RETURNING incident_id, deviation_id, linked_at;

-- 3.4. Инженер (agro_engineer) берёт инцидент в работу, подтверждает отклонение и проверяет audit_log
RESET ROLE;
SET LOCAL ROLE agro_engineer;

UPDATE dispatch_incidents
   SET status = 'in_progress'
 WHERE external_id = 'ОБ-9001'
RETURNING external_id, status;

UPDATE deviations d
   SET status = 'acknowledged',
       notes = COALESCE(d.notes, '') || ' | Принято в работу (ОБ-9001).'
  FROM readings r
 WHERE d.reading_id = r.reading_id
   AND r.external_id = 'ТЛ-990001'
RETURNING d.deviation_id, d.status, d.acknowledged_by, d.acknowledged_at;

SELECT table_name, operation, changed_by, record_pk
  FROM audit_log
 ORDER BY audit_id DESC
 LIMIT 8;

ROLLBACK;
