# Агрокосмос: PostgreSQL для автономной оранжереи

База данных `agrocosmos_db` (схема `agrocosmos`, PostgreSQL 16) и веб-интерфейс FastAPI для учёта циклов выращивания культур в изолированных куполах автономной станции, хронологического балансового контроля ограниченных ресурсов, версионированной телеметрии датчиков, эпизодов нарушений, диспетчерских обращений и неизменяемого аудита.

![ER-диаграмма БД Агрокосмос](docs/er_diagram.png)

## 1. Границы процесса, события и роли пользователей

### Границы предметной области

- **В контуре БД:** топология станции (модули и зоны), справочники культур, ресурсов, персонала и типов датчиков; версионируемые пороги телеметрии; жизненный цикл посевов и сменные рапорты (`draft`/`confirmed`); инвентаризация, поставки/корректировки и списания/сторно; контролируемые остатки и события падения ниже резерва; поток показаний, эпизоды нарушений и журнал диспетчерских обращений; общий неизменяемый аудит.
- **Вне контура БД:** нижнеуровневое управление исполнительными механизмами (ПЛК клапанов и насосов), внешняя транспортная логистика доставки грузов на станцию, кадровый учёт и расчёт оплаты труда.

### Матрица ролей доступа (`sql/06_roles_and_access.sql`)

| Роль / учётка PostgreSQL | Бизнес-роль | Права доступа (включая column-level RBAC) |
| :--- | :--- | :--- |
| `agro_admin` (`svc_agro_admin`) | Системный администратор | Полные права (`ALL PRIVILEGES`) на схему, таблицы, последовательности и функции (триггеры append-only/аудита и неизменяемости истории всё равно действуют как инварианты БД). |
| `agro_operator` (`svc_agro_operator`) | Оператор ввода и мониторинга | Чтение всех таблиц и витрин; `INSERT`/`UPDATE` циклов и обращений; `INSERT` рапортов и `DELETE` **только** черновиков (`status = 'draft'`); `INSERT` в `supplies`/`consumptions` и `UPDATE` **только столбцов** `(status, cancel_reason, notes)`; `INSERT` (append-only) в `readings`; `UPDATE (status, notes)` в `deviations` и `resource_reserve_alerts`. |
| `agro_engineer` (`svc_agro_engineer`) | Инженер обслуживания оборудования | Чтение всех таблиц; `INSERT`/`UPDATE` датчиков и обращений; `INSERT` и `UPDATE (valid_to, notes)` в `sensor_type_limits` (калибровка без переписывания прошлых норм); `INSERT` (append-only) в `readings`; `UPDATE (status, notes)` в `deviations` и `resource_reserve_alerts`. |
| `agro_viewer` (`svc_agro_viewer`) | Пользователь / аналитик | Только чтение (`SELECT`) всех таблиц и представлений + вызов read-only функций остатка и актёра. |

> **Подключение веб-интерфейса:** FastAPI никогда не подключается под суперпользователем `postgres` и не принимает роль из клиентских HTTP-заголовков. Авторизация (`POST /api/auth/login`) проверяет логин/пароль прямым подключением к PostgreSQL от имени сервисного аккаунта (`svc_agro_*` с правами `NOSUPERUSER`) и хранит сессию на сервере (`HttpOnly` cookie).

### Ключевые события процесса

| Событие предметной области | Инициатор (роль) | Затрагиваемые таблицы |
| :--- | :--- | :--- |
| Ввод модуля, зоны, культуры, ресурса или нормы | `agro_admin` | `modules`, `zones`, `crops`, `resources`, `crop_resource_norms` |
| Запуск, обновление или закрытие цикла выращивания | `agro_operator` | `growth_cycles`, `shift_reports`, `audit_log` |
| Поставка, корректировка или отмена с причиной / сторно | `agro_operator` | `supplies`, `module_resource_balances`, `resource_reserve_alerts`, `audit_log` |
| Списание на цикл, сторнирование или отмена с причиной | `agro_operator` | `consumptions`, `module_resource_balances`, `resource_reserve_alerts`, `audit_log` |
| Калибровка порогов с периодом действия и настройка датчика | `agro_engineer` | `sensors`, `sensor_type_limits`, `audit_log` |
| Приём показания телеметрии, фильтр качества и эпизоды | `agro_operator` / `agro_engineer` | `readings`, `deviation_episodes`, `deviations`, `audit_log` |
| Оформление и обработка диспетчерского обращения | `agro_operator` / `agro_engineer` | `dispatch_incidents`, `incident_deviations`, `audit_log` |
| Контроль остатков, рисков и аналитическая отчётность | `agro_viewer` (и все роли) | `v_module_resource_balance`, `v_growth_cycles_current`, `v_telemetry_deviations` |

---

## 2. Проектирование модели и обоснование нормализации (3NF / BCNF)

Схема содержит **21 таблицу**: 9 базовых сущностей кейса (`modules`, `zones`, `crops`, `growth_cycles`, `resources`, `supplies`, `consumptions`, `sensors`, `readings`), 10 таблиц нормализации, контроля и аудита (`staff`, `sensor_types`, `sensor_type_limits`, `shift_reports`, `module_resource_balances`, `resource_reserve_alerts`, `deviation_episodes`, `deviations`, `dispatch_incidents`, `audit_log`) и **2 таблицы связей `M:N`** (`crop_resource_norms`, `incident_deviations`).

### Приведение всех 4 первичных CSV к 3NF / BCNF и контролируемые инварианты

1. **`01_сменные_рапорты.csv` → `modules`, `zones`, `crops`, `staff`, `growth_cycles`, `shift_reports`:**
   - Составная строка участка `А-01 (северная секция)` разделена на атомарные поля `code` и `section`, а `full_label` реализовано как вычисляемый столбец `GENERATED ALWAYS AS (code || ' (' || section || ')') STORED`.
   - Параметры посева вынесены из ежедневных рапортов в `growth_cycles`. Текущая стадия цикла вычисляется представлением `v_growth_cycles_current` по последнему рапорту.
   - В `shift_reports` добавлен `status` (`draft` / `confirmed`), что позволяет удалять только черновики (`draft`) и делает подтверждённые рапорты неизменяемыми.
2. **`02_учётные_движения.csv` → `resources`, `supplies`, `consumptions`, `module_resource_balances`, `resource_reserve_alerts`:**
   - Смешанный журнал разделён на движения уровня модуля (`supplies`: приходы, корректировки `adjustment_in`/`adjustment_out` и сторно `reversal`) и списания уровня цикла (`consumptions`: `usage` и `reversal`).
   - В `consumptions` и `growth_cycles` добавлен `module_id` с составными внешними ключами `(zone_id, module_id)` и `(cycle_id, module_id)` (`ON UPDATE RESTRICT`): исторический факт «из какого модуля списано» зафиксирован явно, поэтому даже перенос зоны или цикла в другой купол физически заблокирован и не может перебросить историю задним числом.
   - Остаток одновременно рассчитывается из движений в `v_module_resource_balance` (требование кейса) и синхронно поддерживается в таблице `module_resource_balances` с декларативным `CHECK (balance >= 0)` и блокировкой `FOR UPDATE` в той же транзакции.
   - Падение автономии ниже `resources.min_reserve_days` автоматически сохраняется как событие в `resource_reserve_alerts`.
3. **`03_экспорт_телеметрии.csv` → `sensor_types`, `sensor_type_limits`, `sensors`, `readings`, `deviation_episodes`, `deviations`:**
   - Пороги нормы и диапазоны физического правдоподобия вынесены из `sensor_types` в версионируемую таблицу `sensor_type_limits` (`valid_from`, `valid_to`, `EXCLUDE` без пересечений). Калибровка создаёт новую версию без искажения истории.
   - В `readings` добавлен `UNIQUE (sensor_id, measured_at)` и признак `quality_flag` (`valid`, `suspect`, `fault`): физически неправдоподобные значения (например, `-999 °C`) помечаются `fault` и не создают ложных агроотклонений.
   - Подряд идущие аномалии объединяются в непрерывные эпизоды `deviation_episodes`, а `deviations` хранит неизменяемый снимок с привязкой к `episode_id` и `limit_id`, истинным временем обнаружения `detected_at = NOW()` и трассировкой `acknowledged_by`/`resolved_at`.
4. **`04_журнал_диспетчерских_решений.csv` → `dispatch_incidents`, `incident_deviations`:**
   - Персонал объединен в `staff`; обращения привязаны к зонам через `zone_id`.
   - Связка `M:N` (`incident_deviations`) заполняется строго по паре «тема — канал» в окне `±24 ч` и защищена триггером совпадения `zone_id` между обращением и датчиком.

### Связи и кратности

- `modules (1) ── (N) zones`, `modules (1) ── (N) supplies`, `modules (1) ── (N) module_resource_balances`, `modules (1) ── (N) resource_reserve_alerts`
- `zones (1) ── (N) growth_cycles` (`EXCLUDE` от пересечения интервалов + `1` активный цикл на зону)
- `growth_cycles (1) ── (N) consumptions` (по составному FK `(cycle_id, module_id)`), `growth_cycles (1) ── (N) shift_reports`
- `crops (M) ── (N) resources` через `crop_resource_norms`
- `sensor_types (1) ── (N) sensor_type_limits`, `sensor_types (1) ── (N) sensors (1) ── (N) readings (1) ── (0..1) deviations`
- `deviation_episodes (1) ── (N) deviations`, `sensor_type_limits (1) ── (N) deviations`
- `dispatch_incidents (M) ── (N) deviations` через `incident_deviations`

---

## 3. Ограничения целостности, неизменяемость и бизнес-правила

| Бизнес-правило / инвариант | Реализация в PostgreSQL 16 |
| :--- | :--- |
| Количество поставленного / потреблённого ресурса > 0 | `CHECK (quantity > 0)` на `supplies` и `consumptions` (отрицательные корректировки задаются типом `adjustment_out` / `reversal`) |
| Неотрицательность остатка и хронология операций | Декларативный `CHECK (balance >= 0)` в `module_resource_balances` + `fn_check_chronological_ledger` (контроль нарастающего остатка на каждую точку времени и запрет будущих дат) |
| Запрет переброса истории при изменении топологии | Составные FK `(zone_id, module_id)` и `(cycle_id, module_id)` с `ON UPDATE RESTRICT` + триггеры на `zones` и `growth_cycles` |
| Неизменяемость журналов, трассировка и сторно | Column-level RBAC + триггеры запрета `UPDATE` реквизитов и `DELETE` для `supplies`/`consumptions`/`readings`/`deviations`; поля `created_by/at`, `cancelled_by/at/reason`; общий неизменяемый `audit_log` |
| Удаление только черновых рапортов | `shift_reports.status IN ('draft', 'confirmed')` + триггер `trg_shift_reports_guard` |
| Пересечение циклов в зоне и лимит 1 активного | `EXCLUDE USING gist (zone_id WITH =, daterange(...) WITH &&)` + partial unique index `ux_growth_cycles_one_active_per_zone` |
| Версионированные пороги, качество и эпизоды | `sensor_type_limits` (`EXCLUDE`), `UNIQUE (sensor_id, measured_at)`, проверка `is_active`, диапазон `plausible_min..max` (`quality_flag = 'fault'`), `deviation_episodes` |
| Согласованность зон в связке `incident_deviations` | Триггер `trg_incident_deviations_zone_guard` + запрет смены `zone_id` у обращения/датчика с историей |
| Полная индексация всех внешних ключей | Явные `CREATE INDEX` для всех одиночных и вторых столбцов составных FK (включая `incident_deviations(deviation_id)` и `crop_resource_norms(resource_id)`) |

---

## 4. Состав проекта

```text
agrocosmos_solution/
├── README.md                        # Архитектура, нормализация, инварианты и запуск
├── docker-compose.yml               # PostgreSQL 16 (автоинициализация) + веб-интерфейс FastAPI
├── run_all.sh                       # Последовательный прогон всех SQL-скриптов и автотестов
├── web/
│   ├── Dockerfile                   # Образ веб-панели (Python 3.12 + FastAPI + psycopg3)
│   ├── requirements.txt             # Зависимости веб-приложения
│   ├── app.py                       # REST API с серверными сессиями под сервисными ролями (не postgres)
│   └── static/
│       ├── index.html               # Веб-панель (форма входа, дашборд, операции, телеметрия, SQL, аудит)
│       └── styles.css               # Стили (тёмная и светлая темы)
├── sql/
│   ├── 01_schema.sql                # DDL: 21 таблица, ограничения целостности, EXCLUDE, индексы всех FK
│   ├── 02_views_and_triggers.sql    # Представления, хронологический контроль, эпизоды, алерты, аудит
│   ├── 03_seed_data.sql             # Хронологическая загрузка всех 4 CSV
│   ├── 04_operations_demo.sql       # Сквозной сценарий под ролями agro_operator и agro_engineer
│   ├── 05_analytics_queries.sql     # Аналитические запросы Q1–Q8 (с эпизодами нарушений и алертами)
│   ├── 06_roles_and_access.sql      # RBAC (4 групповые роли + 4 не-superuser LOGIN-аккаунта + column grants)
│   └── 07_verification_tests.sql    # 10 комплексных автотестов (включая обходы, хронологию, версии и RBAC)
├── scripts/
│   └── generate_seed.py             # Генератор sql/03_seed_data.sql из data/*.csv
├── docs/
│   └── er_diagram.png               # Актуальная ER-диаграмма (21 таблица)
└── data/                            # Первичные CSV-файлы станции
```

---

## 5. Запуск и воспроизведение (PostgreSQL 16)

### Через Docker Compose (PostgreSQL 16 + веб-интерфейс)

```bash
docker compose up -d --build
```

Веб-интерфейс доступен по адресу **http://localhost:8000** (демо-учётные записи для входа: `svc_agro_operator` / `agro_operator_pass`, `svc_agro_engineer` / `agro_engineer_pass`, `svc_agro_viewer` / `agro_viewer_pass`, `svc_agro_admin` / `agro_admin_pass`).

Полный прогон всех SQL-скриптов и автотестов (если локальный `psql` не установлен, скрипт автоматически подключится к запущенному контейнеру `agrocosmos_pg`):

```bash
bash ./run_all.sh
```

### На локальном сервере PostgreSQL 16 (без Docker)

```bash
createdb agrocosmos_db
psql -d agrocosmos_db -v ON_ERROR_STOP=1 -f sql/01_schema.sql
psql -d agrocosmos_db -v ON_ERROR_STOP=1 -f sql/02_views_and_triggers.sql
psql -d agrocosmos_db -v ON_ERROR_STOP=1 -f sql/03_seed_data.sql
psql -d agrocosmos_db -v ON_ERROR_STOP=1 -f sql/06_roles_and_access.sql
psql -d agrocosmos_db -v ON_ERROR_STOP=1 -f sql/07_verification_tests.sql
psql -d agrocosmos_db -v ON_ERROR_STOP=1 -f sql/05_analytics_queries.sql
psql -d agrocosmos_db -v ON_ERROR_STOP=1 -f sql/04_operations_demo.sql
```

---

## 6. Основные результаты аналитики по данным станции

По итогам загрузки первичных документов (`372` подтверждённых рапорта, `40` проведённых поставок, `1062` проведённых списания, `2148` валидных показаний, `140` обращений) на дату `2026-11-18`:

1. **Остатки ресурсов (Q1):** отрицательных остатков нет, расхождения между движениями и `module_resource_balances` равны `0`; минимальные запасы — **Концентрат A в Куполе «Гелиос» (`0.937 л`)**, **Вода в Куполе «Орбита» (`52.770 л`)** и **Концентрат B в Куполе «Зенит» (`1.421 л`)**. По всем трём автоматически открыты события в `resource_reserve_alerts`.
2. **Потребление воды по культурам (Q2):** лидеры — **Шпинат «Полюс» (`552.70 л`)**, **Салат «Каскад» (`535.78 л`)** и **Базилик «Орион» (`490.09 л`)**; далее Руккола «Спутник» (`205.11 л`), Микрозелень гороха «Вектор» (`133.01 л`) и Микрозелень редиса «Рубин» (`114.03 л`).
3. **Эпизоды и отклонения по зонам (Q3 — `6` непрерывных эпизодов, `43` аномальных замера):**
   - **Г-01 (Купол «Орбита»):** `1` эпизод (`11` замеров, 8 критических) — снижение электропроводности (`0.74–1.30 мСм/см`).
   - **Б-02 (Купол «Гелиос»):** `1` эпизод (`10` критических замеров) — перегрев воздуха (`27.1–29.5 °C`).
   - **А-03 (Купол «Аврора»):** `1` эпизод (`10` замеров, 9 критических) — падение влажности (`31.0–48.3 %`).
   - Локальные эпизоды (`1` эпизод / `4` замера в каждой): **Б-03** (влажность), **А-01** (электропроводность), **В-03** (охлаждение до `16.1 °C`).
4. **Циклы под риском дефицита ресурсов (Q4):**
   - **CRITICAL (`2.2 дня` автономии):** **ЛОТ-116, ЛОТ-117, ЛОТ-118** в Куполе «Гелиос» (Концентрат A, дефицит `7.875 л`).
   - **CRITICAL (`3.0 дня` автономии):** **ЛОТ-110, ЛОТ-111, ЛОТ-112** в Куполе «Орбита» (Вода для полива, дефицит `177.798 л`).
   - **HIGH (`4.6 дня` автономии):** **ЛОТ-107, ЛОТ-108, ЛОТ-109** в Куполе «Зенит» (Концентрат B, дефицит `2.635 л`).
5. **Потери телеметрии по 12-часовой сетке (Q5):** выявлено `12` пропущенных пакетов, включая суточный обрыв в **В-03** (`2026-10-31`) и вечерний пропуск в **Г-02** (`2026-11-15`), что коррелирует с обращениями `ОБ-0045` и `ОБ-0110`.
