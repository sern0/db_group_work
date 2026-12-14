import os
import re
import secrets
import time
from datetime import date, datetime, timezone
from decimal import Decimal
from pathlib import Path
from typing import Any

import psycopg
from psycopg.rows import dict_row
from fastapi import Cookie, Depends, FastAPI, HTTPException, Response
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field

BASE_DIR = Path(__file__).resolve().parent
STATIC_DIR = BASE_DIR / "static"

SESSION_COOKIE = "agro_session"
ALLOWED_ACCOUNTS: dict[str, dict[str, str]] = {
    "svc_agro_admin": {"role": "agro_admin", "label": "Системный администратор"},
    "svc_agro_operator": {"role": "agro_operator", "label": "Оператор ввода и мониторинга"},
    "svc_agro_engineer": {"role": "agro_engineer", "label": "Инженер оборудования"},
    "svc_agro_viewer": {"role": "agro_viewer", "label": "Пользователь / аналитик"},
}
SHORT_USER_ALIASES = {
    "admin": "svc_agro_admin",
    "operator": "svc_agro_operator",
    "engineer": "svc_agro_engineer",
    "viewer": "svc_agro_viewer",
}

# Серверное хранилище активных сессий (токен -> учётная запись БД)
SESSIONS: dict[str, dict[str, str]] = {}

app = FastAPI(title="Агрокосмос — панель управления оранжереей", version="2.0.0")
app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")

_FORBIDDEN_DML = re.compile(
    r"\b(INSERT|UPDATE|DELETE|MERGE|TRUNCATE|CALL|DO|CREATE|ALTER|DROP|GRANT|REVOKE|COPY|VACUUM)\b",
    re.IGNORECASE,
)


def build_dsn(pg_user: str, pg_password: str) -> str:
    host = os.getenv("PGHOST", "localhost")
    port = os.getenv("PGPORT", "5432")
    dbname = os.getenv("PGDATABASE", "agrocosmos_db")
    return f"postgresql://{pg_user}:{pg_password}@{host}:{port}/{dbname}"


def require_session(agro_session: str | None = Cookie(default=None)) -> dict[str, str]:
    if not agro_session or agro_session not in SESSIONS:
        raise HTTPException(status_code=401, detail="Требуется вход в систему (POST /api/auth/login).")
    return SESSIONS[agro_session]


def serialize_value(val: Any) -> Any:
    if isinstance(val, Decimal):
        return float(val)
    if isinstance(val, (datetime, date)):
        return val.isoformat()
    return val


def serialize_rows(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [{k: serialize_value(v) for k, v in row.items()} for row in rows]


def handle_pg_error(exc: psycopg.Error, role: str) -> HTTPException:
    sqlstate = getattr(exc, "sqlstate", None)
    diag = getattr(exc, "diag", None)
    msg = (diag.message_primary if diag and diag.message_primary else str(exc)).strip()

    if sqlstate == "42501":
        return HTTPException(
            status_code=403,
            detail=f"Отказ RBAC (роль {role}): недостаточно прав — {msg}",
        )
    if sqlstate == "P0001":
        return HTTPException(status_code=409, detail=f"Бизнес-правило БД: {msg}")
    if sqlstate == "25006":
        return HTTPException(
            status_code=400,
            detail="SQL-консоль работает в режиме только для чтения (READ ONLY).",
        )
    if sqlstate in ("23505", "23503", "23514", "23502", "23P01"):
        constraint = diag.constraint_name if diag and diag.constraint_name else sqlstate
        return HTTPException(
            status_code=400,
            detail=f"Нарушение ограничения ({constraint}): {msg}",
        )
    return HTTPException(status_code=500, detail=f"Ошибка PostgreSQL ({sqlstate}): {msg}")


def run_query(
    session: dict[str, str],
    sql: str,
    params: tuple | dict | None = None,
    fetch: bool = True,
    read_only: bool = False,
) -> list[dict[str, Any]]:
    dsn = build_dsn(session["pg_user"], session["pg_password"])
    try:
        with psycopg.connect(dsn, row_factory=dict_row) as conn:
            with conn.cursor() as cur:
                if read_only:
                    cur.execute("SET TRANSACTION READ ONLY")
                cur.execute("SELECT set_config('search_path', %s, true)", ("agrocosmos, public",))
                cur.execute("SELECT set_config('statement_timeout', %s, true)", ("10000",))
                cur.execute(sql, params)
                rows = cur.fetchall() if fetch else []
            conn.commit()
            return serialize_rows(rows)
    except psycopg.Error as exc:
        raise handle_pg_error(exc, session["role"]) from exc


# -----------------------------------------------------------------------------
# Модели запросов
# -----------------------------------------------------------------------------

class LoginRequest(BaseModel):
    username: str = Field(..., min_length=2, max_length=64)
    password: str = Field(..., min_length=1, max_length=128)


class StartCycleRequest(BaseModel):
    lot_code: str = Field(..., min_length=2, max_length=32)
    zone_id: int
    crop_id: int
    start_date: date
    planned_duration_days: int = Field(..., gt=0)
    staff_id: int | None = None
    comment: str | None = None


class CloseCycleRequest(BaseModel):
    actual_end_date: date


class SupplyCreateRequest(BaseModel):
    external_id: str = Field(..., min_length=2, max_length=32)
    module_id: int
    resource_id: int
    supply_type: str = Field(
        default="replenishment",
        pattern="^(inventory_opening|replenishment|adjustment_in|adjustment_out)$",
    )
    quantity: float
    document_ref: str = Field(..., min_length=1, max_length=64)
    notes: str | None = None


class ConsumptionCreateRequest(BaseModel):
    external_id: str = Field(..., min_length=2, max_length=32)
    cycle_id: int
    resource_id: int
    quantity: float
    document_ref: str = Field(..., min_length=1, max_length=64)
    notes: str | None = None


class CancelMovementRequest(BaseModel):
    cancel_reason: str = Field(default="Отмена через веб-интерфейс", min_length=2, max_length=300)


class ReverseConsumptionRequest(BaseModel):
    external_id: str = Field(..., min_length=2, max_length=32)
    quantity: float = Field(..., gt=0)
    document_ref: str = Field(..., min_length=1, max_length=64)
    notes: str | None = "Сторнирование из веб-панели"


class ReadingCreateRequest(BaseModel):
    external_id: str = Field(..., min_length=2, max_length=32)
    sensor_id: int
    value: float
    measured_at: datetime | None = None
    transmission_source: str = "веб-интерфейс / оператор"


class DeviationStatusRequest(BaseModel):
    status: str = Field(..., pattern="^(open|acknowledged|resolved)$")
    notes: str | None = None


class IncidentCreateRequest(BaseModel):
    external_id: str = Field(..., min_length=2, max_length=32)
    zone_id: int
    staff_id: int
    topic: str = Field(..., min_length=2, max_length=80)
    message_text: str = Field(..., min_length=2)
    action_summary: str = Field(..., min_length=2)
    due_at: datetime
    deviation_id: int | None = None


class IncidentStatusRequest(BaseModel):
    status: str = Field(..., pattern="^(open|in_progress|closed)$")


class SqlRunRequest(BaseModel):
    sql: str = Field(..., min_length=6)


# -----------------------------------------------------------------------------
# Предустановленные аналитические запросы Q1–Q8
# -----------------------------------------------------------------------------

PRESET_QUERIES: dict[str, dict[str, str]] = {
    "Q1": {
        "title": "Q1: Текущий остаток каждого ресурса по модулю",
        "sql": """SELECT
    module_name AS "Модуль",
    resource_name AS "Ресурс",
    unit AS "Ед.",
    total_supplied AS "Поступило",
    total_consumed AS "Списано",
    current_balance AS "Остаток",
    table_balance AS "Контрольный остаток",
    ROUND(CASE WHEN total_supplied > 0 THEN (current_balance / total_supplied) * 100 ELSE 0 END, 1) AS "Остаток, %"
FROM v_module_resource_balance
ORDER BY CASE WHEN total_supplied > 0 THEN current_balance / total_supplied ELSE 0 END ASC, module_name, resource_name;""",
    },
    "Q2": {
        "title": "Q2: Культуры с наибольшим потреблением воды",
        "sql": """SELECT
    RANK() OVER (ORDER BY SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END) DESC) AS "Место",
    cr.name AS "Культура",
    COUNT(DISTINCT gc.cycle_id) AS "Циклов",
    COUNT(c.consumption_id) FILTER (WHERE c.consumption_type = 'usage') AS "Поливов",
    SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END) AS "Расход воды, л",
    ROUND(
        SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)
        / NULLIF(COUNT(DISTINCT (gc.cycle_id, (c.occurred_at AT TIME ZONE 'UTC')::date)), 0),
        3
    ) AS "Средний полив, л/сут",
    ROUND(
        SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END) * 100.0
        / SUM(SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)) OVER (),
        1
    ) AS "Доля, %"
FROM consumptions c
JOIN resources r ON r.resource_id = c.resource_id
JOIN growth_cycles gc ON gc.cycle_id = c.cycle_id
JOIN crops cr ON cr.crop_id = gc.crop_id
WHERE c.status = 'posted' AND r.code = 'WATER'
  AND c.occurred_at >= '2026-10-20 00:00:00+00'::timestamptz
GROUP BY cr.crop_id, cr.name
ORDER BY "Расход воды, л" DESC;""",
    },
    "Q3": {
        "title": "Q3: Зоны по числу эпизодов нарушения и отклонений",
        "sql": """SELECT
    m.name AS "Модуль",
    z.code AS "Зона",
    z.section AS "Секция",
    COUNT(DISTINCT d.episode_id) AS "Эпизодов",
    COUNT(d.deviation_id) AS "Замеров вне нормы",
    COUNT(d.deviation_id) FILTER (WHERE d.severity = 'critical') AS "Критических",
    COUNT(d.deviation_id) FILTER (WHERE d.severity = 'warning') AS "Предупреждений",
    STRING_AGG(DISTINCT st.channel_name, ', ' ORDER BY st.channel_name) AS "Каналы"
FROM deviations d
JOIN readings r ON r.reading_id = d.reading_id
JOIN sensors s ON s.sensor_id = r.sensor_id
JOIN sensor_types st ON st.sensor_type_id = s.sensor_type_id
JOIN zones z ON z.zone_id = s.zone_id
JOIN modules m ON m.module_id = z.module_id
GROUP BY m.module_id, m.name, z.zone_id, z.code, z.section
ORDER BY COUNT(DISTINCT d.episode_id) DESC, COUNT(d.deviation_id) DESC, z.code;""",
    },
    "Q4": {
        "title": "Q4: Циклы под риском нехватки ресурсов (прогноз автономии)",
        "sql": """WITH ref_date AS (
    SELECT COALESCE((MAX(occurred_at) AT TIME ZONE 'UTC')::date, CURRENT_DATE) AS as_of_date FROM consumptions WHERE status = 'posted'
),
active_cycle_need AS (
    SELECT
        gc.cycle_id, gc.lot_code, m.module_id, m.name AS module_name, z.code AS zone_code,
        cr.name AS crop_name, r.resource_id, r.name AS resource_name, r.min_reserve_days,
        GREATEST(1, (gc.start_date + gc.planned_duration_days) - rd.as_of_date) AS remaining_days,
        COALESCE(
            (
                SELECT SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)
                       / NULLIF(COUNT(DISTINCT (c.occurred_at AT TIME ZONE 'UTC')::date), 0)
                FROM consumptions c
                WHERE c.cycle_id = gc.cycle_id AND c.resource_id = r.resource_id AND c.status = 'posted'
            ),
            crn.planned_daily_qty
        )::NUMERIC(10,3) AS daily_burn_qty
    FROM growth_cycles gc
    CROSS JOIN ref_date rd
    JOIN zones z ON z.zone_id = gc.zone_id
    JOIN modules m ON m.module_id = gc.module_id
    JOIN crops cr ON cr.crop_id = gc.crop_id
    JOIN crop_resource_norms crn ON crn.crop_id = cr.crop_id
    JOIN resources r ON r.resource_id = crn.resource_id
    WHERE gc.status = 'active'
),
module_burn AS (
    SELECT module_id, resource_id, SUM(daily_burn_qty) AS module_daily_burn, SUM(daily_burn_qty * remaining_days) AS module_total_need
    FROM active_cycle_need GROUP BY module_id, resource_id
)
SELECT
    acn.module_name AS "Модуль", acn.zone_code AS "Зона", acn.lot_code AS "Цикл",
    acn.crop_name AS "Культура", acn.resource_name AS "Ресурс",
    acn.remaining_days AS "Дней до сбора", bal.current_balance AS "Остаток",
    ROUND(bal.current_balance / NULLIF(mb.module_daily_burn, 0), 1) AS "Автономия, дн",
    ROUND(GREATEST(0, mb.module_total_need - bal.current_balance), 3) AS "Дефицит",
    CASE
        WHEN bal.current_balance / NULLIF(mb.module_daily_burn, 0) < 3.5 THEN 'CRITICAL'
        WHEN bal.current_balance / NULLIF(mb.module_daily_burn, 0) < acn.min_reserve_days THEN 'HIGH'
        ELSE 'MEDIUM'
    END AS "Риск"
FROM active_cycle_need acn
JOIN module_burn mb ON mb.module_id = acn.module_id AND mb.resource_id = acn.resource_id
JOIN v_module_resource_balance bal ON bal.module_id = acn.module_id AND bal.resource_id = acn.resource_id
WHERE mb.module_total_need > bal.current_balance OR (bal.current_balance / NULLIF(mb.module_daily_burn, 0)) < acn.min_reserve_days
ORDER BY (bal.current_balance / NULLIF(mb.module_daily_burn, 0)) ASC, acn.lot_code;""",
    },
    "Q5": {
        "title": "Q5: Пропуски телеметрии по 12-часовой сетке (generate_series)",
        "sql": """WITH bounds AS (
    SELECT MIN(measured_at) AS min_ts, MAX(measured_at) AS max_ts FROM readings
),
expected_slots AS (
    SELECT gs AS measured_at FROM bounds, generate_series(bounds.min_ts, bounds.max_ts, INTERVAL '12 hours') AS gs
)
SELECT
    m.name AS "Модуль", z.code AS "Зона", s.controller_code AS "Контроллер",
    st.channel_name AS "Канал", COUNT(*) AS "Пропущено пакетов",
    MIN(es.measured_at) AS "Первый пропуск", MAX(es.measured_at) AS "Последний пропуск"
FROM sensors s
JOIN zones z ON z.zone_id = s.zone_id
JOIN modules m ON m.module_id = z.module_id
JOIN sensor_types st ON st.sensor_type_id = s.sensor_type_id
CROSS JOIN expected_slots es
LEFT JOIN readings r ON r.sensor_id = s.sensor_id AND r.measured_at = es.measured_at
WHERE s.is_active = TRUE AND r.reading_id IS NULL
GROUP BY m.name, z.code, s.controller_code, st.channel_name
ORDER BY COUNT(*) DESC, s.controller_code;""",
    },
    "Q6": {
        "title": "Q6: Активные диспетчерские обращения",
        "sql": """SELECT
    di.external_id AS "Код", m.name AS "Модуль", z.code AS "Зона", di.topic AS "Тема",
    di.status AS "Статус", st.full_name AS "Ответственный", di.due_at AS "Контроль (UTC)",
    COUNT(idv.deviation_id) AS "Отклонений"
FROM dispatch_incidents di
JOIN zones z ON z.zone_id = di.zone_id
JOIN modules m ON m.module_id = z.module_id
JOIN staff st ON st.staff_id = di.staff_id
LEFT JOIN incident_deviations idv ON idv.incident_id = di.incident_id
WHERE di.status IN ('open', 'in_progress')
GROUP BY di.incident_id, di.external_id, m.name, z.code, di.topic, di.status, st.full_name, di.due_at
ORDER BY CASE di.status WHEN 'open' THEN 1 ELSE 2 END, di.due_at ASC;""",
    },
    "Q7": {
        "title": "Q7: Фактический расход воды против нормы (M:N)",
        "sql": """WITH cycle_water AS (
    SELECT
        gc.cycle_id, gc.lot_code, m.name AS module_name, cr.name AS crop_name, gc.status,
        crn.planned_daily_qty,
        SUM(CASE WHEN c.consumption_type = 'usage' THEN c.quantity ELSE -c.quantity END)
            / NULLIF(COUNT(DISTINCT (c.occurred_at AT TIME ZONE 'UTC')::date), 0) AS fact_daily_qty
    FROM growth_cycles gc
    JOIN zones z ON z.zone_id = gc.zone_id
    JOIN modules m ON m.module_id = gc.module_id
    JOIN crops cr ON cr.crop_id = gc.crop_id
    JOIN resources r ON r.code = 'WATER'
    JOIN crop_resource_norms crn ON crn.crop_id = cr.crop_id AND crn.resource_id = r.resource_id
    JOIN consumptions c ON c.cycle_id = gc.cycle_id AND c.resource_id = r.resource_id AND c.status = 'posted'
    GROUP BY gc.cycle_id, gc.lot_code, m.name, cr.name, gc.status, crn.planned_daily_qty
)
SELECT
    lot_code AS "Цикл", module_name AS "Модуль", crop_name AS "Культура", status AS "Статус",
    ROUND(fact_daily_qty, 3) AS "Факт, л/сут", planned_daily_qty AS "Норма, л/сут",
    ROUND(((fact_daily_qty - planned_daily_qty) / planned_daily_qty) * 100, 1) AS "Отклонение, %"
FROM cycle_water
ORDER BY ((fact_daily_qty - planned_daily_qty) / planned_daily_qty) DESC;""",
    },
    "Q8": {
        "title": "Q8: Интегральная сводка рисков по модулям",
        "sql": """WITH mod_cycles AS (
    SELECT module_id, COUNT(*) AS active_cycles FROM growth_cycles WHERE status = 'active' GROUP BY module_id
),
mod_devs AS (
    SELECT module_id, COUNT(DISTINCT episode_id) AS episodes_cnt, COUNT(*) AS total_devs,
           COUNT(*) FILTER (WHERE severity = 'critical') AS crit_devs
    FROM v_telemetry_deviations GROUP BY module_id
),
mod_inc AS (
    SELECT z.module_id, COUNT(*) FILTER (WHERE di.status IN ('open', 'in_progress')) AS active_inc
    FROM dispatch_incidents di JOIN zones z ON z.zone_id = di.zone_id GROUP BY z.module_id
),
mod_alerts AS (
    SELECT module_id, COUNT(*) FILTER (WHERE status IN ('open', 'acknowledged')) AS reserve_alerts
    FROM resource_reserve_alerts GROUP BY module_id
)
SELECT
    m.name AS "Модуль", COALESCE(mc.active_cycles, 0) AS "Активных циклов",
    COALESCE(md.episodes_cnt, 0) AS "Эпизодов", COALESCE(md.total_devs, 0) AS "Отклонений",
    COALESCE(md.crit_devs, 0) AS "Критических", COALESCE(mi.active_inc, 0) AS "Инцидентов",
    COALESCE(ma.reserve_alerts, 0) AS "Алертов резерва"
FROM modules m
LEFT JOIN mod_cycles mc ON mc.module_id = m.module_id
LEFT JOIN mod_devs md ON md.module_id = m.module_id
LEFT JOIN mod_inc mi ON mi.module_id = m.module_id
LEFT JOIN mod_alerts ma ON ma.module_id = m.module_id
ORDER BY COALESCE(mi.active_inc, 0) DESC, COALESCE(md.crit_devs, 0) DESC;""",
    },
}


# -----------------------------------------------------------------------------
# Аутентификация (без суперпользователя и без клиентского заголовка роли)
# -----------------------------------------------------------------------------

@app.get("/")
def index():
    return FileResponse(STATIC_DIR / "index.html")


@app.get("/api/health")
def health():
    return {"status": "ok", "auth": "session-cookie"}


@app.post("/api/auth/login")
def login(req: LoginRequest, response: Response):
    raw_user = req.username.strip().lower()
    pg_user = SHORT_USER_ALIASES.get(raw_user, raw_user)
    if pg_user not in ALLOWED_ACCOUNTS:
        raise HTTPException(
            status_code=401,
            detail="Неизвестная учётная запись. Доступны: svc_agro_viewer, svc_agro_operator, svc_agro_engineer, svc_agro_admin.",
        )

    # Проверяем пароль непосредственным подключением к PostgreSQL от имени сервисной роли (не postgres)
    dsn = build_dsn(pg_user, req.password)
    try:
        with psycopg.connect(dsn, row_factory=dict_row) as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT current_database() AS db, current_user AS pg_user")
                info = cur.fetchone()
    except psycopg.Error as exc:
        raise HTTPException(status_code=401, detail="Неверный логин или пароль PostgreSQL.") from exc

    meta = ALLOWED_ACCOUNTS[pg_user]
    token = secrets.token_urlsafe(32)
    SESSIONS[token] = {
        "pg_user": pg_user,
        "pg_password": req.password,
        "role": meta["role"],
        "label": meta["label"],
        "db": info["db"],
    }
    response.set_cookie(
        key=SESSION_COOKIE,
        value=token,
        httponly=True,
        samesite="lax",
    )
    return {
        "authenticated": True,
        "pg_user": pg_user,
        "role": meta["role"],
        "label": meta["label"],
        "db": info["db"],
    }


@app.post("/api/auth/logout")
def logout(response: Response, agro_session: str | None = Cookie(default=None)):
    if agro_session:
        SESSIONS.pop(agro_session, None)
    response.delete_cookie(SESSION_COOKIE)
    return {"authenticated": False}


@app.get("/api/auth/me")
def me(agro_session: str | None = Cookie(default=None)):
    if not agro_session or agro_session not in SESSIONS:
        return {"authenticated": False}
    s = SESSIONS[agro_session]
    return {
        "authenticated": True,
        "pg_user": s["pg_user"],
        "role": s["role"],
        "label": s["label"],
        "db": s["db"],
    }


# -----------------------------------------------------------------------------
# Защищённые эндпоинты (роль определяется строго из серверной сессии)
# -----------------------------------------------------------------------------

@app.get("/api/catalogs")
def catalogs(session: dict[str, str] = Depends(require_session)):
    rows = run_query(
        session,
        """
        SELECT
          (SELECT COALESCE(json_agg(m ORDER BY m.code), '[]')
             FROM (SELECT module_id, code, name FROM modules) m) AS modules,
          (SELECT COALESCE(json_agg(z ORDER BY z.code), '[]')
             FROM (SELECT z.zone_id, z.code, z.section, z.full_label, z.module_id,
                          m.name AS module_name
                     FROM zones z JOIN modules m ON m.module_id = z.module_id) z) AS zones,
          (SELECT COALESCE(json_agg(c ORDER BY c.name), '[]')
             FROM (SELECT crop_id, code, name, default_duration_days FROM crops) c) AS crops,
          (SELECT COALESCE(json_agg(r ORDER BY r.code), '[]')
             FROM (SELECT resource_id, code, name, unit, min_reserve_days FROM resources) r) AS resources,
          (SELECT COALESCE(json_agg(s ORDER BY s.full_name), '[]')
             FROM (SELECT staff_id, full_name, role_title FROM staff) s) AS staff,
          (SELECT COALESCE(json_agg(sn ORDER BY sn.controller_code), '[]')
             FROM (SELECT s.sensor_id, s.controller_code, z.code AS zone_code,
                          m.name AS module_name, st.channel_name, st.unit,
                          st.normal_min, st.normal_max, st.plausible_min, st.plausible_max
                     FROM sensors s
                     JOIN zones z ON z.zone_id = s.zone_id
                     JOIN modules m ON m.module_id = z.module_id
                     JOIN v_sensor_types_current st ON st.sensor_type_id = s.sensor_type_id
                    WHERE s.is_active = TRUE) sn) AS sensors
        """,
    )[0]
    return rows


@app.get("/api/dashboard")
def dashboard(session: dict[str, str] = Depends(require_session)):
    balances = run_query(
        session,
        "SELECT module_id, module_code, module_name, resource_id, resource_code, resource_name, unit, "
        "total_supplied, total_consumed, current_balance, table_balance, "
        "ROUND(CASE WHEN total_supplied > 0 THEN (current_balance / total_supplied) * 100 ELSE 0 END, 1) AS balance_pct "
        "FROM v_module_resource_balance ORDER BY module_code, resource_code",
    )
    risks = run_query(session, PRESET_QUERIES["Q4"]["sql"])
    water_by_crop = run_query(session, PRESET_QUERIES["Q2"]["sql"])
    module_summary = run_query(session, PRESET_QUERIES["Q8"]["sql"])
    reserve_alerts = run_query(
        session,
        """SELECT ra.alert_id, m.name AS module_name, r.name AS resource_name, r.unit,
                  ra.balance_at_alert, ra.daily_burn_rate, ra.autonomy_days, ra.min_reserve_days,
                  ra.severity, ra.status, ra.occurred_at, ra.detected_at
           FROM resource_reserve_alerts ra
           JOIN modules m ON m.module_id = ra.module_id
           JOIN resources r ON r.resource_id = ra.resource_id
           WHERE ra.status IN ('open', 'acknowledged')
           ORDER BY ra.autonomy_days ASC""",
    )
    kpi = run_query(
        session,
        """SELECT
            (SELECT COUNT(*) FROM growth_cycles WHERE status = 'active') AS active_cycles,
            (SELECT COUNT(*) FROM deviation_episodes) AS total_episodes,
            (SELECT COUNT(*) FROM deviations) AS total_deviations,
            (SELECT COUNT(*) FROM deviations WHERE severity = 'critical' AND status <> 'resolved') AS open_critical_deviations,
            (SELECT COUNT(*) FROM dispatch_incidents WHERE status IN ('open', 'in_progress')) AS active_incidents,
            (SELECT COUNT(*) FROM resource_reserve_alerts WHERE status IN ('open', 'acknowledged')) AS open_reserve_alerts""",
    )[0]
    return {
        "kpi": kpi,
        "balances": balances,
        "risks": risks,
        "reserve_alerts": reserve_alerts,
        "water_by_crop": water_by_crop,
        "module_summary": module_summary,
    }


@app.get("/api/cycles")
def list_cycles(session: dict[str, str] = Depends(require_session)):
    return run_query(
        session,
        "SELECT * FROM v_growth_cycles_current ORDER BY CASE status WHEN 'active' THEN 1 ELSE 2 END, start_date DESC, lot_code",
    )


@app.post("/api/cycles")
def start_cycle(req: StartCycleRequest, session: dict[str, str] = Depends(require_session)):
    dsn = build_dsn(session["pg_user"], session["pg_password"])
    try:
        with psycopg.connect(dsn, row_factory=dict_row) as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT set_config('search_path', %s, true)", ("agrocosmos, public",))
                cur.execute("SELECT set_config('statement_timeout', %s, true)", ("10000",))
                cur.execute(
                    """INSERT INTO growth_cycles (lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days, status)
                       SELECT %s, z.zone_id, z.module_id, %s, %s, %s, 'active'
                         FROM zones z
                        WHERE z.zone_id = %s
                       RETURNING cycle_id, lot_code, zone_id, module_id, crop_id, start_date, status""",
                    (req.lot_code, req.crop_id, req.start_date, req.planned_duration_days, req.zone_id),
                )
                cycle = cur.fetchone()
                if not cycle:
                    raise HTTPException(status_code=400, detail="Выбранная зона не найдена.")
                if req.staff_id:
                    ext_rep = f"СМ-WEB-{cycle['cycle_id']}-{int(time.time() * 1000) % 100000}"
                    cur.execute(
                        """INSERT INTO shift_reports (external_id, cycle_id, staff_id, recorded_at, stage_name, status, comment)
                           VALUES (%s, %s, %s, %s, 'укоренение / проращивание', 'confirmed', %s)""",
                        (
                            ext_rep,
                            cycle["cycle_id"],
                            req.staff_id,
                            datetime.now(timezone.utc),
                            req.comment or "Запуск цикла из веб-панели",
                        ),
                    )
            conn.commit()
            return serialize_rows([cycle])[0]
    except psycopg.Error as exc:
        raise handle_pg_error(exc, session["role"]) from exc


@app.patch("/api/cycles/{cycle_id}/close")
def close_cycle(cycle_id: int, req: CloseCycleRequest, session: dict[str, str] = Depends(require_session)):
    rows = run_query(
        session,
        """UPDATE growth_cycles
              SET status = 'completed', actual_end_date = %s
            WHERE cycle_id = %s
           RETURNING cycle_id, lot_code, status, actual_end_date""",
        (req.actual_end_date, cycle_id),
    )
    if not rows:
        raise HTTPException(status_code=404, detail="Цикл не найден")
    return rows[0]


@app.get("/api/movements")
def list_movements(limit: int = 40, session: dict[str, str] = Depends(require_session)):
    safe_limit = min(max(limit, 1), 200)
    return run_query(
        session,
        """SELECT * FROM (
               SELECT
                   'supply' AS kind,
                   s.supply_id AS id,
                   s.external_id,
                   s.occurred_at,
                   m.name AS module_name,
                   NULL::varchar AS lot_code,
                   r.name AS resource_name,
                   r.unit,
                   s.quantity,
                   s.supply_type AS op_subtype,
                   s.status,
                   s.document_ref,
                   s.created_by,
                   s.cancel_reason,
                   s.notes
               FROM supplies s
               JOIN modules m ON m.module_id = s.module_id
               JOIN resources r ON r.resource_id = s.resource_id
               UNION ALL
               SELECT
                   'consumption' AS kind,
                   c.consumption_id AS id,
                   c.external_id,
                   c.occurred_at,
                   m.name AS module_name,
                   gc.lot_code,
                   r.name AS resource_name,
                   r.unit,
                   c.quantity,
                   c.consumption_type AS op_subtype,
                   c.status,
                   c.document_ref,
                   c.created_by,
                   c.cancel_reason,
                   c.notes
               FROM consumptions c
               JOIN growth_cycles gc ON gc.cycle_id = c.cycle_id
               JOIN modules m ON m.module_id = c.module_id
               JOIN resources r ON r.resource_id = c.resource_id
           ) t
           ORDER BY occurred_at DESC, id DESC
           LIMIT %s""",
        (safe_limit,),
    )


@app.post("/api/supplies")
def create_supply(req: SupplyCreateRequest, session: dict[str, str] = Depends(require_session)):
    rows = run_query(
        session,
        """INSERT INTO supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref, notes)
           VALUES (%s, %s, %s, %s, %s, %s, %s, %s)
           RETURNING supply_id, external_id, supply_type, quantity, status, created_by""",
        (req.external_id, req.module_id, req.resource_id, req.supply_type, req.quantity, datetime.now(timezone.utc), req.document_ref, req.notes),
    )
    return rows[0]


@app.patch("/api/supplies/{supply_id}/cancel")
def cancel_supply(
    supply_id: int,
    req: CancelMovementRequest | None = None,
    session: dict[str, str] = Depends(require_session),
):
    reason = req.cancel_reason if req else "Отмена через веб-интерфейс"
    rows = run_query(
        session,
        """UPDATE supplies
              SET status = 'cancelled',
                  cancel_reason = %s,
                  notes = COALESCE(notes, '') || ' [отменено]'
            WHERE supply_id = %s
           RETURNING supply_id, external_id, status, cancelled_by, cancelled_at, cancel_reason""",
        (reason, supply_id),
    )
    if not rows:
        raise HTTPException(status_code=404, detail="Поставка не найдена")
    return rows[0]


@app.post("/api/consumptions")
def create_consumption(req: ConsumptionCreateRequest, session: dict[str, str] = Depends(require_session)):
    rows = run_query(
        session,
        """INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref, notes)
           SELECT %s, gc.cycle_id, gc.module_id, %s, %s, %s, %s, %s
             FROM growth_cycles gc
            WHERE gc.cycle_id = %s
           RETURNING consumption_id, external_id, quantity, status, created_by""",
        (req.external_id, req.resource_id, req.quantity, datetime.now(timezone.utc), req.document_ref, req.notes, req.cycle_id),
    )
    if not rows:
        raise HTTPException(status_code=400, detail="Цикл выращивания не найден")
    return rows[0]


@app.patch("/api/consumptions/{consumption_id}/cancel")
def cancel_consumption(
    consumption_id: int,
    req: CancelMovementRequest | None = None,
    session: dict[str, str] = Depends(require_session),
):
    reason = req.cancel_reason if req else "Отмена через веб-интерфейс"
    rows = run_query(
        session,
        """UPDATE consumptions
              SET status = 'cancelled',
                  cancel_reason = %s,
                  notes = COALESCE(notes, '') || ' [отменено]'
            WHERE consumption_id = %s
           RETURNING consumption_id, external_id, status, cancelled_by, cancelled_at, cancel_reason""",
        (reason, consumption_id),
    )
    if not rows:
        raise HTTPException(status_code=404, detail="Списание не найдено")
    return rows[0]


@app.post("/api/consumptions/{consumption_id}/reverse")
def reverse_consumption(
    consumption_id: int,
    req: ReverseConsumptionRequest,
    session: dict[str, str] = Depends(require_session),
):
    rows = run_query(
        session,
        """INSERT INTO consumptions
               (external_id, cycle_id, module_id, resource_id, consumption_type, reversal_of_id, quantity, occurred_at, document_ref, notes)
           SELECT %s, c.cycle_id, c.module_id, c.resource_id, 'reversal', c.consumption_id, %s, %s, %s, %s
             FROM consumptions c
            WHERE c.consumption_id = %s
           RETURNING consumption_id, external_id, consumption_type, reversal_of_id, quantity""",
        (req.external_id, req.quantity, datetime.now(timezone.utc), req.document_ref, req.notes, consumption_id),
    )
    if not rows:
        raise HTTPException(status_code=404, detail="Исходное списание не найдено")
    return rows[0]


@app.delete("/api/consumptions/{consumption_id}")
def delete_consumption(consumption_id: int, session: dict[str, str] = Depends(require_session)):
    # Удаление всегда проверяется непосредственно в PostgreSQL (RBAC + триггер append-only)
    rows = run_query(
        session,
        "DELETE FROM consumptions WHERE consumption_id = %s RETURNING consumption_id, external_id",
        (consumption_id,),
    )
    if not rows:
        raise HTTPException(status_code=404, detail="Списание не найдено")
    return rows[0]


@app.get("/api/telemetry")
def telemetry_overview(session: dict[str, str] = Depends(require_session)):
    return {
        "by_zone": run_query(session, PRESET_QUERIES["Q3"]["sql"]),
        "episodes": run_query(
            session,
            """SELECT de.episode_id, m.name AS module_name, z.code AS zone_code,
                      s.controller_code, st.channel_name, st.unit,
                      de.deviation_type, de.severity, de.status,
                      de.started_at, de.last_reading_at, de.ended_at,
                      de.readings_count, de.peak_value, de.max_delta_value,
                      de.acknowledged_by, de.resolved_by
               FROM deviation_episodes de
               JOIN sensors s ON s.sensor_id = de.sensor_id
               JOIN sensor_types st ON st.sensor_type_id = s.sensor_type_id
               JOIN zones z ON z.zone_id = s.zone_id
               JOIN modules m ON m.module_id = z.module_id
               ORDER BY de.last_reading_at DESC, de.episode_id DESC""",
        ),
        "deviations": run_query(
            session,
            "SELECT * FROM v_telemetry_deviations ORDER BY measured_at DESC, deviation_id DESC LIMIT 60",
        ),
        "missing_packets": run_query(session, PRESET_QUERIES["Q5"]["sql"]),
        "incidents": run_query(
            session,
            """SELECT di.incident_id, di.external_id, m.name AS module_name, z.code AS zone_code,
                      di.topic, di.message_text, di.action_summary, di.status, di.recorded_at, di.due_at,
                      st.full_name AS responsible, COUNT(idv.deviation_id) AS linked_deviations
               FROM dispatch_incidents di
               JOIN zones z ON z.zone_id = di.zone_id
               JOIN modules m ON m.module_id = z.module_id
               JOIN staff st ON st.staff_id = di.staff_id
               LEFT JOIN incident_deviations idv ON idv.incident_id = di.incident_id
               WHERE di.topic NOT IN ('осмотр', 'инвентарная сверка', 'технический осмотр', 'согласование смены')
               GROUP BY di.incident_id, m.name, z.code, st.full_name
               ORDER BY CASE di.status WHEN 'open' THEN 1 WHEN 'in_progress' THEN 2 ELSE 3 END, di.recorded_at DESC""",
        ),
    }


@app.post("/api/readings")
def create_reading(req: ReadingCreateRequest, session: dict[str, str] = Depends(require_session)):
    ts = req.measured_at or datetime.now(timezone.utc)
    rows = run_query(
        session,
        """INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source)
           VALUES (%s, %s, %s, %s, %s)
           RETURNING reading_id, external_id, measured_at, value, quality_flag""",
        (req.external_id, req.sensor_id, ts, req.value, req.transmission_source),
    )
    reading = rows[0]
    devs = run_query(
        session,
        "SELECT deviation_id, episode_id, limit_id, deviation_type, severity, threshold_value, delta_value, status "
        "FROM deviations WHERE reading_id = %s",
        (reading["reading_id"],),
    )
    return {"reading": reading, "deviation": devs[0] if devs else None}


@app.patch("/api/deviations/{deviation_id}")
def update_deviation(
    deviation_id: int,
    req: DeviationStatusRequest,
    session: dict[str, str] = Depends(require_session),
):
    rows = run_query(
        session,
        """UPDATE deviations
              SET status = %s,
                  notes = CASE WHEN %s IS NOT NULL AND BTRIM(%s) <> '' THEN COALESCE(notes, '') || ' | ' || %s ELSE notes END
            WHERE deviation_id = %s
           RETURNING deviation_id, status, acknowledged_by, acknowledged_at, resolved_by, resolved_at, notes""",
        (req.status, req.notes, req.notes, req.notes, deviation_id),
    )
    if not rows:
        raise HTTPException(status_code=404, detail="Отклонение не найдено")
    return rows[0]


@app.post("/api/incidents")
def create_incident(req: IncidentCreateRequest, session: dict[str, str] = Depends(require_session)):
    dsn = build_dsn(session["pg_user"], session["pg_password"])
    try:
        with psycopg.connect(dsn, row_factory=dict_row) as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT set_config('search_path', %s, true)", ("agrocosmos, public",))
                cur.execute("SELECT set_config('statement_timeout', %s, true)", ("10000",))
                cur.execute(
                    """INSERT INTO dispatch_incidents
                           (external_id, zone_id, staff_id, recorded_at, topic, message_text, action_summary, status, channel, due_at)
                       VALUES (%s, %s, %s, %s, %s, %s, %s, 'open', 'веб-панель', %s)
                       RETURNING incident_id, external_id, status""",
                    (req.external_id, req.zone_id, req.staff_id, datetime.now(timezone.utc), req.topic, req.message_text, req.action_summary, req.due_at),
                )
                inc = cur.fetchone()
                if req.deviation_id:
                    cur.execute(
                        "INSERT INTO incident_deviations (incident_id, deviation_id) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                        (inc["incident_id"], req.deviation_id),
                    )
            conn.commit()
            return serialize_rows([inc])[0]
    except psycopg.Error as exc:
        raise handle_pg_error(exc, session["role"]) from exc


@app.patch("/api/incidents/{incident_id}")
def update_incident(
    incident_id: int,
    req: IncidentStatusRequest,
    session: dict[str, str] = Depends(require_session),
):
    rows = run_query(
        session,
        "UPDATE dispatch_incidents SET status = %s WHERE incident_id = %s RETURNING incident_id, external_id, status",
        (req.status, incident_id),
    )
    if not rows:
        raise HTTPException(status_code=404, detail="Обращение не найдено")
    return rows[0]


@app.get("/api/audit")
def list_audit(limit: int = 30, session: dict[str, str] = Depends(require_session)):
    safe_limit = min(max(limit, 1), 100)
    return run_query(
        session,
        """SELECT audit_id, table_name, record_pk, operation, changed_by, changed_at
           FROM audit_log
           ORDER BY audit_id DESC
           LIMIT %s""",
        (safe_limit,),
    )


@app.get("/api/sql/presets")
def sql_presets(session: dict[str, str] = Depends(require_session)):
    return [{"id": k, "title": v["title"], "sql": v["sql"]} for k, v in PRESET_QUERIES.items()]


@app.post("/api/sql/run")
def run_custom_sql(req: SqlRunRequest, session: dict[str, str] = Depends(require_session)):
    cleaned = req.sql.strip().rstrip(";")

    if not re.match(r"^(SELECT|WITH)\b", cleaned, re.IGNORECASE):
        raise HTTPException(status_code=400, detail="В SQL-консоли разрешены только запросы SELECT / WITH.")
    if _FORBIDDEN_DML.search(cleaned):
        raise HTTPException(status_code=400, detail="DML/DDL внутри запроса запрещены (только чтение).")
    if ";" in cleaned:
        raise HTTPException(status_code=400, detail="Допускается выполнение одного запроса за раз.")

    t0 = time.perf_counter()
    rows = run_query(session, cleaned, read_only=True)
    elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)

    MAX_ROWS = 1000
    truncated = len(rows) > MAX_ROWS
    rows = rows[:MAX_ROWS]

    columns = list(rows[0].keys()) if rows else []
    return {
        "columns": columns,
        "rows": rows,
        "row_count": len(rows),
        "truncated": truncated,
        "elapsed_ms": elapsed_ms,
        "role": session["role"],
    }
