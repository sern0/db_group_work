#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

PG_CONTAINER=""

resolve_psql_target() {
  if command -v psql >/dev/null 2>&1; then
    return 0
  fi

  if ! command -v docker >/dev/null 2>&1; then
    echo "Ошибка: локальный psql не найден, а Docker недоступен." >&2
    exit 1
  fi

  if docker ps --filter "status=running" --format '{{.Names}}' 2>/dev/null | grep -qx 'agrocosmos_pg'; then
    PG_CONTAINER="agrocosmos_pg"
    echo "[INFO] Локальный psql не найден — выполняем через контейнер Docker ($PG_CONTAINER)."
    return 0
  fi

  local compose_cid=""
  compose_cid="$(docker compose ps --status running -q postgres 2>/dev/null | head -n 1 || true)"
  if [ -n "$compose_cid" ]; then
    PG_CONTAINER="$compose_cid"
    echo "[INFO] Локальный psql не найден — выполняем через контейнер Docker ($PG_CONTAINER)."
    return 0
  fi

  echo "Ошибка: локальный psql не найден, а контейнер agrocosmos_pg не запущен." >&2
  echo "Запустите Docker-стенд командой: docker compose up -d --build" >&2
  exit 1
}

run_sql_file() {
  local sql_file="$1"
  if [ -z "$PG_CONTAINER" ]; then
    psql -v ON_ERROR_STOP=1 -f "$sql_file"
  else
    MSYS_NO_PATHCONV=1 docker exec -i -e "PGPASSWORD=${PGPASSWORD:-agrocosmos_dev_password}" "$PG_CONTAINER" \
      psql -U "${PGUSER:-postgres}" -d "${PGDATABASE:-agrocosmos_db}" -v ON_ERROR_STOP=1 < "$sql_file"
  fi
}

resolve_psql_target

echo "[1/7] Создание схемы, таблиц и ограничений (sql/01_schema.sql)"
run_sql_file sql/01_schema.sql

echo "[2/7] Создание представлений и триггеров (sql/02_views_and_triggers.sql)"
run_sql_file sql/02_views_and_triggers.sql

echo "[3/7] Загрузка первичных данных (sql/03_seed_data.sql)"
run_sql_file sql/03_seed_data.sql

echo "[4/7] Настройка ролей доступа RBAC (sql/06_roles_and_access.sql)"
run_sql_file sql/06_roles_and_access.sql

echo "[5/7] Выполнение автоматических тестов (sql/07_verification_tests.sql)"
run_sql_file sql/07_verification_tests.sql

echo "[6/7] Выполнение аналитических запросов (sql/05_analytics_queries.sql)"
run_sql_file sql/05_analytics_queries.sql

echo "[7/7] Демонстрация операционных сценариев (sql/04_operations_demo.sql)"
run_sql_file sql/04_operations_demo.sql

echo "Готово: все скрипты и проверки выполнены успешно."
