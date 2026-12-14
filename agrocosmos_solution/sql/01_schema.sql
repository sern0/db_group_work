-- =============================================================================
-- Агрокосмос: PostgreSQL для автономной оранжереи
-- 01_schema.sql — схема БД, таблицы (3NF/BCNF + аудит/остатки/версии порогов),
--                 декларативные ограничения и полные индексы по всем FK
-- PostgreSQL 16
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS btree_gist SCHEMA public;

DROP SCHEMA IF EXISTS agrocosmos CASCADE;
CREATE SCHEMA agrocosmos;

SET search_path TO agrocosmos, public;

-- -----------------------------------------------------------------------------
-- 1. Инфраструктура и справочники
-- -----------------------------------------------------------------------------

CREATE TABLE modules (
    module_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code        VARCHAR(16)  NOT NULL UNIQUE,
    name        VARCHAR(100) NOT NULL UNIQUE,
    description TEXT,
    is_active   BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_modules_code_nonempty CHECK (BTRIM(code) <> ''),
    CONSTRAINT chk_modules_name_nonempty CHECK (BTRIM(name) <> '')
);

COMMENT ON TABLE modules IS 'Изолированные купола (модули) автономной оранжереи.';

CREATE TABLE zones (
    zone_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    module_id   BIGINT       NOT NULL REFERENCES modules(module_id) ON DELETE RESTRICT,
    code        VARCHAR(16)  NOT NULL UNIQUE,
    section     VARCHAR(100) NOT NULL,
    full_label  VARCHAR(120) GENERATED ALWAYS AS (code || ' (' || section || ')') STORED,
    is_active   BOOLEAN      NOT NULL DEFAULT TRUE,
    CONSTRAINT ux_zones_zone_module       UNIQUE (zone_id, module_id),
    CONSTRAINT chk_zones_code_nonempty    CHECK (BTRIM(code) <> ''),
    CONSTRAINT chk_zones_section_nonempty CHECK (BTRIM(section) <> '')
);

COMMENT ON TABLE zones IS 'Посадочные секции (зоны выращивания) внутри купола; ux_zones_zone_module блокирует перенос зоны с историей.';

CREATE TABLE staff (
    staff_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name   VARCHAR(100) NOT NULL UNIQUE,
    role_title  VARCHAR(60)  NOT NULL DEFAULT 'operator',
    is_active   BOOLEAN      NOT NULL DEFAULT TRUE,
    CONSTRAINT chk_staff_name_nonempty CHECK (BTRIM(full_name) <> ''),
    CONSTRAINT chk_staff_role          CHECK (role_title IN ('admin', 'operator', 'engineer', 'viewer'))
);

COMMENT ON TABLE staff IS 'Сотрудники станции, фиксирующие рапорты и диспетчерские решения.';

CREATE TABLE crops (
    crop_id                 BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code                    VARCHAR(32)  NOT NULL UNIQUE,
    name                    VARCHAR(120) NOT NULL UNIQUE,
    default_duration_days   INTEGER      NOT NULL,
    CONSTRAINT chk_crops_code_nonempty CHECK (BTRIM(code) <> ''),
    CONSTRAINT chk_crops_name_nonempty CHECK (BTRIM(name) <> ''),
    CONSTRAINT chk_crops_duration_pos  CHECK (default_duration_days > 0)
);

COMMENT ON TABLE crops IS 'Справочник культур и сортов оранжереи.';

CREATE TABLE resources (
    resource_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code               VARCHAR(32)   NOT NULL UNIQUE,
    name               VARCHAR(100)  NOT NULL UNIQUE,
    unit               VARCHAR(16)   NOT NULL,
    min_reserve_days   NUMERIC(6,2)  NOT NULL DEFAULT 5.00,
    CONSTRAINT chk_resources_code_nonempty CHECK (BTRIM(code) <> ''),
    CONSTRAINT chk_resources_name_nonempty CHECK (BTRIM(name) <> ''),
    CONSTRAINT chk_resources_unit_nonempty CHECK (BTRIM(unit) <> ''),
    CONSTRAINT chk_resources_reserve_pos   CHECK (min_reserve_days > 0)
);

COMMENT ON TABLE resources IS 'Учитываемые расходные ресурсы (вода, питательные концентраты).';

-- Связь M:N: плановый суточный расход ресурса для каждой культуры
CREATE TABLE crop_resource_norms (
    crop_id            BIGINT        NOT NULL REFERENCES crops(crop_id) ON DELETE CASCADE,
    resource_id        BIGINT        NOT NULL REFERENCES resources(resource_id) ON DELETE RESTRICT,
    planned_daily_qty  NUMERIC(10,3) NOT NULL,
    PRIMARY KEY (crop_id, resource_id),
    CONSTRAINT chk_crop_norm_qty_pos CHECK (planned_daily_qty > 0)
);

COMMENT ON TABLE crop_resource_norms IS 'Плановые суточные нормы потребления ресурсов по культурам (M:N).';

CREATE TABLE sensor_types (
    sensor_type_id  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code            VARCHAR(16)   NOT NULL UNIQUE,
    channel_name    VARCHAR(100)  NOT NULL UNIQUE,
    unit            VARCHAR(24)   NOT NULL,
    CONSTRAINT chk_sensor_types_code_nonempty    CHECK (BTRIM(code) <> ''),
    CONSTRAINT chk_sensor_types_channel_nonempty CHECK (BTRIM(channel_name) <> ''),
    CONSTRAINT chk_sensor_types_unit_nonempty    CHECK (BTRIM(unit) <> '')
);

COMMENT ON TABLE sensor_types IS 'Типы каналов телеметрии и единицы измерения.';

-- Версионируемые пороги нормы и диапазона правдоподобия для типов датчиков
CREATE TABLE sensor_type_limits (
    limit_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sensor_type_id  BIGINT        NOT NULL REFERENCES sensor_types(sensor_type_id) ON DELETE RESTRICT,
    normal_min      NUMERIC(10,3) NOT NULL,
    normal_max      NUMERIC(10,3) NOT NULL,
    plausible_min   NUMERIC(10,3) NOT NULL,
    plausible_max   NUMERIC(10,3) NOT NULL,
    valid_from      TIMESTAMPTZ   NOT NULL,
    valid_to        TIMESTAMPTZ,
    created_by      VARCHAR(64)   NOT NULL DEFAULT CURRENT_USER,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    notes           TEXT,
    CONSTRAINT chk_sensor_limits_bounds CHECK (
        plausible_min <= normal_min
        AND normal_min < normal_max
        AND normal_max <= plausible_max
    ),
    CONSTRAINT chk_sensor_limits_period CHECK (valid_to IS NULL OR valid_to > valid_from),
    CONSTRAINT excl_sensor_limits_no_overlap EXCLUDE USING gist (
        sensor_type_id WITH =,
        tstzrange(valid_from, valid_to, '[)') WITH &&
    )
);

COMMENT ON TABLE sensor_type_limits IS 'Версионированные нормативные границы и диапазоны правдоподобия без пересечений периодов.';

-- -----------------------------------------------------------------------------
-- 2. Циклы выращивания и сменные рапорты
-- -----------------------------------------------------------------------------

CREATE TABLE growth_cycles (
    cycle_id               BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    lot_code               VARCHAR(32) NOT NULL UNIQUE,
    zone_id                BIGINT      NOT NULL,
    module_id              BIGINT      NOT NULL,
    crop_id                BIGINT      NOT NULL REFERENCES crops(crop_id) ON DELETE RESTRICT,
    start_date             DATE        NOT NULL,
    planned_duration_days  INTEGER     NOT NULL,
    actual_end_date        DATE,
    status                 VARCHAR(20) NOT NULL DEFAULT 'active',
    CONSTRAINT fk_cycles_zone_module   FOREIGN KEY (zone_id, module_id)
        REFERENCES zones(zone_id, module_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT ux_cycles_cycle_module  UNIQUE (cycle_id, module_id),
    CONSTRAINT chk_cycles_lot_nonempty CHECK (BTRIM(lot_code) <> ''),
    CONSTRAINT chk_cycles_duration_pos CHECK (planned_duration_days > 0),
    CONSTRAINT chk_cycles_dates        CHECK (actual_end_date IS NULL OR actual_end_date >= start_date),
    CONSTRAINT chk_cycles_status       CHECK (status IN ('planned', 'active', 'completed', 'cancelled')),
    CONSTRAINT chk_cycles_status_end   CHECK (
        (status = 'completed' AND actual_end_date IS NOT NULL)
        OR (status <> 'completed' AND actual_end_date IS NULL)
    ),
    CONSTRAINT excl_growth_cycles_no_overlap EXCLUDE USING gist (
        zone_id WITH =,
        daterange(start_date, actual_end_date, '[)') WITH &&
    ) WHERE (status IN ('active', 'completed'))
);

COMMENT ON TABLE growth_cycles IS 'Циклы выращивания в зонах; EXCLUDE исключает пересечение интервалов, partial unique — не более 1 активного.';

CREATE UNIQUE INDEX ux_growth_cycles_one_active_per_zone
    ON growth_cycles (zone_id)
    WHERE status = 'active';

CREATE TABLE shift_reports (
    report_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    external_id    VARCHAR(32) NOT NULL UNIQUE,
    cycle_id       BIGINT      NOT NULL REFERENCES growth_cycles(cycle_id) ON DELETE RESTRICT,
    staff_id       BIGINT      NOT NULL REFERENCES staff(staff_id) ON DELETE RESTRICT,
    recorded_at    TIMESTAMPTZ NOT NULL,
    stage_name     VARCHAR(60) NOT NULL,
    status         VARCHAR(16) NOT NULL DEFAULT 'confirmed',
    comment        TEXT,
    created_by     VARCHAR(64) NOT NULL DEFAULT CURRENT_USER,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_shift_reports_ext_nonempty CHECK (BTRIM(external_id) <> ''),
    CONSTRAINT chk_shift_reports_status       CHECK (status IN ('draft', 'confirmed')),
    CONSTRAINT chk_shift_reports_stage        CHECK (stage_name IN (
        'укоренение / проращивание',
        'вегетация',
        'подготовка к сбору',
        'закрытие посева'
    ))
);

COMMENT ON TABLE shift_reports IS 'Журнал сменных осмотров; удаление разрешено только для черновых записей (status = draft).';

-- -----------------------------------------------------------------------------
-- 3. Движение ресурсов, контролируемые остатки и события дефицита
-- -----------------------------------------------------------------------------

-- Контролируемая таблица текущих остатков с декларативным CHECK (balance >= 0).
-- Обновляется исключительно триггерами движений в той же транзакции.
CREATE TABLE module_resource_balances (
    module_id    BIGINT        NOT NULL REFERENCES modules(module_id) ON DELETE RESTRICT,
    resource_id  BIGINT        NOT NULL REFERENCES resources(resource_id) ON DELETE RESTRICT,
    balance      NUMERIC(12,3) NOT NULL DEFAULT 0.000,
    updated_at   TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    PRIMARY KEY (module_id, resource_id),
    CONSTRAINT chk_module_balance_nonneg CHECK (balance >= 0)
);

COMMENT ON TABLE module_resource_balances IS 'Атомарно обновляемые остатки модуля с декларативным CHECK (balance >= 0) и блокировкой FOR UPDATE.';

CREATE TABLE supplies (
    supply_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    external_id     VARCHAR(32)   NOT NULL UNIQUE,
    module_id       BIGINT        NOT NULL REFERENCES modules(module_id) ON DELETE RESTRICT,
    resource_id     BIGINT        NOT NULL REFERENCES resources(resource_id) ON DELETE RESTRICT,
    supply_type     VARCHAR(32)   NOT NULL,
    reversal_of_id  BIGINT        REFERENCES supplies(supply_id) ON DELETE RESTRICT,
    quantity        NUMERIC(12,3) NOT NULL,
    occurred_at     TIMESTAMPTZ   NOT NULL,
    document_ref    VARCHAR(64)   NOT NULL,
    status          VARCHAR(16)   NOT NULL DEFAULT 'posted',
    notes           TEXT,
    created_by      VARCHAR(64)   NOT NULL DEFAULT CURRENT_USER,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    cancelled_by    VARCHAR(64),
    cancelled_at    TIMESTAMPTZ,
    cancel_reason   TEXT,
    CONSTRAINT chk_supplies_ext_nonempty CHECK (BTRIM(external_id) <> ''),
    CONSTRAINT chk_supplies_doc_nonempty CHECK (BTRIM(document_ref) <> ''),
    CONSTRAINT chk_supplies_qty_pos      CHECK (quantity > 0),
    CONSTRAINT chk_supplies_type         CHECK (supply_type IN (
        'inventory_opening', 'replenishment', 'adjustment_in', 'adjustment_out', 'reversal'
    )),
    CONSTRAINT chk_supplies_reversal_ref CHECK (
        (supply_type = 'reversal' AND reversal_of_id IS NOT NULL)
        OR (supply_type <> 'reversal' AND reversal_of_id IS NULL)
    ),
    CONSTRAINT chk_supplies_status       CHECK (status IN ('posted', 'cancelled')),
    CONSTRAINT chk_supplies_cancel_meta  CHECK (
        (status = 'cancelled' AND cancelled_at IS NOT NULL AND cancelled_by IS NOT NULL
            AND cancel_reason IS NOT NULL AND BTRIM(cancel_reason) <> '')
        OR (status <> 'cancelled' AND cancelled_at IS NULL AND cancelled_by IS NULL AND cancel_reason IS NULL)
    )
);

COMMENT ON TABLE supplies IS 'Поступления и корректировки ресурсов уровня модуля; изменения и удаление проведённых записей закрыты.';

-- Исторический модуль списания фиксируется явно и защищён составным FK (cycle_id, module_id)
CREATE TABLE consumptions (
    consumption_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    external_id      VARCHAR(32)   NOT NULL UNIQUE,
    cycle_id         BIGINT        NOT NULL,
    module_id        BIGINT        NOT NULL,
    resource_id      BIGINT        NOT NULL REFERENCES resources(resource_id) ON DELETE RESTRICT,
    consumption_type VARCHAR(32)   NOT NULL DEFAULT 'usage',
    reversal_of_id   BIGINT        REFERENCES consumptions(consumption_id) ON DELETE RESTRICT,
    quantity         NUMERIC(12,3) NOT NULL,
    occurred_at      TIMESTAMPTZ   NOT NULL,
    document_ref     VARCHAR(64)   NOT NULL,
    status           VARCHAR(16)   NOT NULL DEFAULT 'posted',
    notes            TEXT,
    created_by       VARCHAR(64)   NOT NULL DEFAULT CURRENT_USER,
    created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    cancelled_by     VARCHAR(64),
    cancelled_at     TIMESTAMPTZ,
    cancel_reason    TEXT,
    CONSTRAINT fk_consumptions_cycle_module   FOREIGN KEY (cycle_id, module_id)
        REFERENCES growth_cycles(cycle_id, module_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_consumptions_ext_nonempty  CHECK (BTRIM(external_id) <> ''),
    CONSTRAINT chk_consumptions_doc_nonempty  CHECK (BTRIM(document_ref) <> ''),
    CONSTRAINT chk_consumptions_qty_pos       CHECK (quantity > 0),
    CONSTRAINT chk_consumptions_type          CHECK (consumption_type IN ('usage', 'reversal')),
    CONSTRAINT chk_consumptions_reversal_ref  CHECK (
        (consumption_type = 'reversal' AND reversal_of_id IS NOT NULL)
        OR (consumption_type <> 'reversal' AND reversal_of_id IS NULL)
    ),
    CONSTRAINT chk_consumptions_status        CHECK (status IN ('posted', 'cancelled')),
    CONSTRAINT chk_consumptions_cancel_meta   CHECK (
        (status = 'cancelled' AND cancelled_at IS NOT NULL AND cancelled_by IS NOT NULL
            AND cancel_reason IS NOT NULL AND BTRIM(cancel_reason) <> '')
        OR (status <> 'cancelled' AND cancelled_at IS NULL AND cancelled_by IS NULL AND cancel_reason IS NULL)
    )
);

COMMENT ON TABLE consumptions IS 'Списания и сторно-корректировки на цикл с жёсткой фиксацией module_id через составной FK.';

-- Журнал событий снижения остатка ниже неснижаемого резерва
CREATE TABLE resource_reserve_alerts (
    alert_id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    module_id         BIGINT        NOT NULL REFERENCES modules(module_id) ON DELETE RESTRICT,
    resource_id       BIGINT        NOT NULL REFERENCES resources(resource_id) ON DELETE RESTRICT,
    balance_at_alert  NUMERIC(12,3) NOT NULL,
    daily_burn_rate   NUMERIC(10,3) NOT NULL,
    autonomy_days     NUMERIC(8,2)  NOT NULL,
    min_reserve_days  NUMERIC(6,2)  NOT NULL,
    severity          VARCHAR(16)   NOT NULL,
    status            VARCHAR(16)   NOT NULL DEFAULT 'open',
    occurred_at       TIMESTAMPTZ   NOT NULL,
    detected_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    acknowledged_by   VARCHAR(64),
    acknowledged_at   TIMESTAMPTZ,
    resolved_at       TIMESTAMPTZ,
    notes             TEXT,
    CONSTRAINT chk_reserve_alert_sev    CHECK (severity IN ('high', 'critical')),
    CONSTRAINT chk_reserve_alert_status CHECK (status IN ('open', 'acknowledged', 'resolved'))
);

CREATE UNIQUE INDEX ux_reserve_alerts_one_open
    ON resource_reserve_alerts (module_id, resource_id)
    WHERE status IN ('open', 'acknowledged');

COMMENT ON TABLE resource_reserve_alerts IS 'Сохранённые события падения запаса автономии ниже min_reserve_days.';

-- -----------------------------------------------------------------------------
-- 4. Телеметрия, эпизоды отклонений, инциденты и аудит
-- -----------------------------------------------------------------------------

CREATE TABLE sensors (
    sensor_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    controller_code VARCHAR(32) NOT NULL UNIQUE,
    zone_id         BIGINT      NOT NULL REFERENCES zones(zone_id) ON DELETE RESTRICT,
    sensor_type_id  BIGINT      NOT NULL REFERENCES sensor_types(sensor_type_id) ON DELETE RESTRICT,
    is_active       BOOLEAN     NOT NULL DEFAULT TRUE,
    installed_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_sensors_code_nonempty CHECK (BTRIM(controller_code) <> '')
);

CREATE UNIQUE INDEX ux_sensors_zone_type
    ON sensors (zone_id, sensor_type_id)
    WHERE is_active;

COMMENT ON TABLE sensors IS 'Установленные контроллеры телеметрии в зонах (не более 1 активного на канал).';

CREATE TABLE readings (
    reading_id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    external_id         VARCHAR(32)   NOT NULL UNIQUE,
    sensor_id           BIGINT        NOT NULL REFERENCES sensors(sensor_id) ON DELETE RESTRICT,
    measured_at         TIMESTAMPTZ   NOT NULL,
    value               NUMERIC(10,3) NOT NULL,
    transmission_source VARCHAR(80)   NOT NULL,
    quality_flag        VARCHAR(16)   NOT NULL DEFAULT 'valid',
    created_by          VARCHAR(64)   NOT NULL DEFAULT CURRENT_USER,
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    CONSTRAINT ux_readings_sensor_time      UNIQUE (sensor_id, measured_at),
    CONSTRAINT chk_readings_ext_nonempty    CHECK (BTRIM(external_id) <> ''),
    CONSTRAINT chk_readings_source_nonempty CHECK (BTRIM(transmission_source) <> ''),
    CONSTRAINT chk_readings_quality         CHECK (quality_flag IN ('valid', 'suspect', 'fault'))
);

COMMENT ON TABLE readings IS 'Append-only поток показаний с контролем уникальности (sensor_id, measured_at) и качества.';

CREATE TABLE deviation_episodes (
    episode_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sensor_id        BIGINT        NOT NULL REFERENCES sensors(sensor_id) ON DELETE RESTRICT,
    deviation_type   VARCHAR(16)   NOT NULL,
    severity         VARCHAR(16)   NOT NULL,
    status           VARCHAR(16)   NOT NULL DEFAULT 'open',
    started_at       TIMESTAMPTZ   NOT NULL,
    last_reading_at  TIMESTAMPTZ   NOT NULL,
    ended_at         TIMESTAMPTZ,
    readings_count   INTEGER       NOT NULL DEFAULT 1,
    peak_value       NUMERIC(10,3) NOT NULL,
    max_delta_value  NUMERIC(10,3) NOT NULL,
    acknowledged_by  VARCHAR(64),
    acknowledged_at  TIMESTAMPTZ,
    resolved_by      VARCHAR(64),
    resolved_at      TIMESTAMPTZ,
    notes            TEXT,
    CONSTRAINT chk_episodes_type      CHECK (deviation_type IN ('below_min', 'above_max')),
    CONSTRAINT chk_episodes_severity  CHECK (severity IN ('warning', 'critical')),
    CONSTRAINT chk_episodes_status    CHECK (status IN ('open', 'acknowledged', 'resolved')),
    CONSTRAINT chk_episodes_cnt_pos   CHECK (readings_count > 0),
    CONSTRAINT chk_episodes_delta_pos CHECK (max_delta_value > 0),
    CONSTRAINT chk_episodes_times     CHECK (last_reading_at >= started_at)
);

COMMENT ON TABLE deviation_episodes IS 'Непрерывные эпизоды нарушений по датчику, объединяющие серию аномальных замеров.';

CREATE TABLE deviations (
    deviation_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reading_id      BIGINT        NOT NULL UNIQUE REFERENCES readings(reading_id) ON DELETE RESTRICT,
    episode_id      BIGINT        NOT NULL REFERENCES deviation_episodes(episode_id) ON DELETE RESTRICT,
    limit_id        BIGINT        NOT NULL REFERENCES sensor_type_limits(limit_id) ON DELETE RESTRICT,
    deviation_type  VARCHAR(16)   NOT NULL,
    severity        VARCHAR(16)   NOT NULL,
    threshold_value NUMERIC(10,3) NOT NULL,
    delta_value     NUMERIC(10,3) NOT NULL,
    status          VARCHAR(16)   NOT NULL DEFAULT 'open',
    detected_at     TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    acknowledged_by VARCHAR(64),
    acknowledged_at TIMESTAMPTZ,
    resolved_by     VARCHAR(64),
    resolved_at     TIMESTAMPTZ,
    notes           TEXT,
    CONSTRAINT chk_deviations_type      CHECK (deviation_type IN ('below_min', 'above_max')),
    CONSTRAINT chk_deviations_severity  CHECK (severity IN ('warning', 'critical')),
    CONSTRAINT chk_deviations_delta_pos CHECK (delta_value > 0),
    CONSTRAINT chk_deviations_status    CHECK (status IN ('open', 'acknowledged', 'resolved'))
);

COMMENT ON TABLE deviations IS 'Неизменяемый исторический снимок отклонения с привязкой к версии порога (limit_id) и эпизоду.';

CREATE TABLE dispatch_incidents (
    incident_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    external_id      VARCHAR(32)  NOT NULL UNIQUE,
    zone_id          BIGINT       NOT NULL REFERENCES zones(zone_id) ON DELETE RESTRICT,
    staff_id         BIGINT       NOT NULL REFERENCES staff(staff_id) ON DELETE RESTRICT,
    recorded_at      TIMESTAMPTZ  NOT NULL,
    topic            VARCHAR(80)  NOT NULL,
    message_text     TEXT         NOT NULL,
    action_summary   TEXT         NOT NULL,
    status           VARCHAR(20)  NOT NULL,
    channel          VARCHAR(60)  NOT NULL,
    due_at           TIMESTAMPTZ  NOT NULL,
    CONSTRAINT chk_incidents_ext_nonempty   CHECK (BTRIM(external_id) <> ''),
    CONSTRAINT chk_incidents_topic_nonempty CHECK (BTRIM(topic) <> ''),
    CONSTRAINT chk_incidents_status         CHECK (status IN ('open', 'in_progress', 'closed')),
    CONSTRAINT chk_incidents_due            CHECK (due_at >= recorded_at)
);

COMMENT ON TABLE dispatch_incidents IS 'Журнал обращений смен, осмотров и поручений диспетчера.';

-- Связь M:N: диспетчерские обращения и отклонения телеметрии (согласованность зон контролируется триггером)
CREATE TABLE incident_deviations (
    incident_id   BIGINT      NOT NULL REFERENCES dispatch_incidents(incident_id) ON DELETE CASCADE,
    deviation_id  BIGINT      NOT NULL REFERENCES deviations(deviation_id) ON DELETE RESTRICT,
    linked_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (incident_id, deviation_id)
);

COMMENT ON TABLE incident_deviations IS 'Связь M:N между обращениями и отклонениями с контролем совпадения зоны.';

-- Общий неизменяемый журнал аудита критических таблиц
CREATE TABLE audit_log (
    audit_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name  VARCHAR(64) NOT NULL,
    record_pk   TEXT        NOT NULL,
    operation   VARCHAR(10) NOT NULL,
    changed_by  VARCHAR(64) NOT NULL DEFAULT CURRENT_USER,
    changed_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    old_data    JSONB,
    new_data    JSONB,
    CONSTRAINT chk_audit_op CHECK (operation IN ('INSERT', 'UPDATE', 'DELETE'))
);

COMMENT ON TABLE audit_log IS 'Неизменяемый аудит всех операций записи, отмены и смены статусов.';

-- -----------------------------------------------------------------------------
-- 5. Индексы (включая все внешние ключи)
-- -----------------------------------------------------------------------------

CREATE INDEX idx_zones_module_id                ON zones (module_id);
CREATE INDEX idx_crop_norms_resource_id         ON crop_resource_norms (resource_id);
CREATE INDEX idx_sensor_type_limits_type_time   ON sensor_type_limits (sensor_type_id, valid_from DESC);
CREATE INDEX idx_growth_cycles_zone_status      ON growth_cycles (zone_id, status);
CREATE INDEX idx_growth_cycles_module_id        ON growth_cycles (module_id);
CREATE INDEX idx_growth_cycles_crop_id          ON growth_cycles (crop_id);
CREATE INDEX idx_shift_reports_cycle_time       ON shift_reports (cycle_id, recorded_at DESC);
CREATE INDEX idx_shift_reports_staff_id         ON shift_reports (staff_id);
CREATE INDEX idx_module_balances_resource_id    ON module_resource_balances (resource_id);
CREATE INDEX idx_supplies_mod_res_status        ON supplies (module_id, resource_id, status);
CREATE INDEX idx_supplies_occurred_at           ON supplies (occurred_at);
CREATE INDEX idx_supplies_resource_id           ON supplies (resource_id);
CREATE INDEX idx_supplies_reversal_of           ON supplies (reversal_of_id) WHERE reversal_of_id IS NOT NULL;
CREATE INDEX idx_consumptions_cycle_res_stat    ON consumptions (cycle_id, resource_id, status);
CREATE INDEX idx_consumptions_mod_res_time      ON consumptions (module_id, resource_id, occurred_at);
CREATE INDEX idx_consumptions_occurred_at       ON consumptions (occurred_at);
CREATE INDEX idx_consumptions_resource_id       ON consumptions (resource_id);
CREATE INDEX idx_consumptions_reversal_of       ON consumptions (reversal_of_id) WHERE reversal_of_id IS NOT NULL;
CREATE INDEX idx_reserve_alerts_resource_id     ON resource_reserve_alerts (resource_id);
CREATE INDEX idx_sensors_zone_id                ON sensors (zone_id);
CREATE INDEX idx_sensors_type_id                ON sensors (sensor_type_id);
CREATE INDEX idx_readings_sensor_time           ON readings (sensor_id, measured_at DESC);
CREATE INDEX idx_readings_measured_at           ON readings (measured_at);
CREATE INDEX idx_deviation_episodes_sensor_stat ON deviation_episodes (sensor_id, status, last_reading_at DESC);
CREATE INDEX idx_deviations_status_severity     ON deviations (status, severity);
CREATE INDEX idx_deviations_episode_id          ON deviations (episode_id);
CREATE INDEX idx_deviations_limit_id            ON deviations (limit_id);
CREATE INDEX idx_dispatch_incidents_zone_stat   ON dispatch_incidents (zone_id, status, recorded_at DESC);
CREATE INDEX idx_dispatch_incidents_staff_id    ON dispatch_incidents (staff_id);
CREATE INDEX idx_incident_deviations_dev_id     ON incident_deviations (deviation_id);
CREATE INDEX idx_audit_log_table_time           ON audit_log (table_name, changed_at DESC);
