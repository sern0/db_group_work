-- =============================================================================
-- Агрокосмос: PostgreSQL для автономной оранжереи
-- 06_roles_and_access.sql — ролевая модель доступа (RBAC), права уровня столбцов
--                           и сервисные LOGIN-учётки без прав суперпользователя
-- =============================================================================

DO $$
BEGIN
    -- Групповые бизнес-роли
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'agro_admin') THEN
        CREATE ROLE agro_admin NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'agro_operator') THEN
        CREATE ROLE agro_operator NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'agro_engineer') THEN
        CREATE ROLE agro_engineer NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'agro_viewer') THEN
        CREATE ROLE agro_viewer NOLOGIN;
    END IF;

    -- Сервисные LOGIN-учётки для веб-приложения (строго без SUPERUSER/CREATEDB/CREATEROLE)
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'svc_agro_admin') THEN
        CREATE ROLE svc_agro_admin LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT PASSWORD 'agro_admin_pass';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'svc_agro_operator') THEN
        CREATE ROLE svc_agro_operator LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT PASSWORD 'agro_operator_pass';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'svc_agro_engineer') THEN
        CREATE ROLE svc_agro_engineer LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT PASSWORD 'agro_engineer_pass';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'svc_agro_viewer') THEN
        CREATE ROLE svc_agro_viewer LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT PASSWORD 'agro_viewer_pass';
    END IF;
END
$$;

GRANT agro_admin    TO svc_agro_admin;
GRANT agro_operator TO svc_agro_operator;
GRANT agro_engineer TO svc_agro_engineer;
GRANT agro_viewer   TO svc_agro_viewer;

REVOKE ALL ON SCHEMA agrocosmos FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA agrocosmos FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA agrocosmos FROM PUBLIC;

-- Системный администратор
GRANT ALL PRIVILEGES ON SCHEMA agrocosmos TO agro_admin;
GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA agrocosmos TO agro_admin;
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA agrocosmos TO agro_admin;
GRANT ALL PRIVILEGES ON ALL FUNCTIONS IN SCHEMA agrocosmos TO agro_admin;

-- Пользователь / аналитик (только чтение)
GRANT USAGE ON SCHEMA agrocosmos TO agro_viewer;
GRANT SELECT ON ALL TABLES IN SCHEMA agrocosmos TO agro_viewer;
GRANT EXECUTE ON FUNCTION agrocosmos.fn_get_module_resource_balance(BIGINT, BIGINT, TIMESTAMPTZ) TO agro_viewer;
GRANT EXECUTE ON FUNCTION agrocosmos.fn_actor_name() TO agro_viewer;

-- Оператор ввода и мониторинга (ограничения на уровне столбцов; нет прямого INSERT/DELETE в deviations и readings UPDATE)
GRANT agro_viewer TO agro_operator;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA agrocosmos TO agro_operator;

GRANT INSERT, UPDATE ON
    agrocosmos.growth_cycles,
    agrocosmos.dispatch_incidents,
    agrocosmos.incident_deviations
TO agro_operator;

GRANT INSERT, UPDATE, DELETE ON agrocosmos.shift_reports TO agro_operator;

-- В supplies и consumptions разрешено добавлять записи, а UPDATE — только для отмены/комментария (status, cancel_reason, notes)
GRANT INSERT ON agrocosmos.supplies, agrocosmos.consumptions TO agro_operator;
GRANT UPDATE (status, cancel_reason, notes) ON agrocosmos.supplies, agrocosmos.consumptions TO agro_operator;

-- Показания телеметрии только append-only (INSERT)
GRANT INSERT ON agrocosmos.readings TO agro_operator;

-- Отклонения: оператор не может вставлять или переписывать снимки — только менять статус/заметки
GRANT UPDATE (status, notes) ON agrocosmos.deviations TO agro_operator;
GRANT UPDATE (status, notes) ON agrocosmos.resource_reserve_alerts TO agro_operator;

-- Инженер обслуживания оборудования
GRANT agro_viewer TO agro_engineer;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA agrocosmos TO agro_engineer;

GRANT INSERT, UPDATE ON
    agrocosmos.sensors,
    agrocosmos.dispatch_incidents,
    agrocosmos.incident_deviations
TO agro_engineer;

-- Версии порогов: инженер может добавлять новые версии и закрывать valid_to (через калибровку), без перезаписи нормативов
GRANT INSERT ON agrocosmos.sensor_type_limits TO agro_engineer;
GRANT UPDATE (valid_to, notes) ON agrocosmos.sensor_type_limits TO agro_engineer;
GRANT EXECUTE ON FUNCTION agrocosmos.fn_calibrate_sensor_limits(
    VARCHAR, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TIMESTAMPTZ, TEXT
) TO agro_engineer;

GRANT INSERT ON agrocosmos.readings TO agro_engineer;
GRANT UPDATE (status, notes) ON agrocosmos.deviations TO agro_engineer;
GRANT UPDATE (status, notes) ON agrocosmos.resource_reserve_alerts TO agro_engineer;

ALTER DEFAULT PRIVILEGES IN SCHEMA agrocosmos
    GRANT SELECT ON TABLES TO agro_viewer;
