#!/usr/bin/env python3
"""
Генератор SQL-скрипта загрузки данных (sql/03_seed_data.sql) из CSV-файлов data/.
"""
from pathlib import Path
import pandas as pd


ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = ROOT / "data"
OUT_SQL = ROOT / "sql" / "03_seed_data.sql"


def sql_str(val) -> str:
    if val is None or (isinstance(val, float) and pd.isna(val)):
        return "NULL"
    s = str(val).replace("'", "''")
    return f"'{s}'"


def sql_ts(val: str) -> str:
    return f"'{val.strip()}:00+00'::timestamptz"


def main() -> None:
    r1 = pd.read_csv(DATA_DIR / "01_сменные_рапорты.csv", sep=";", encoding="utf-8-sig")
    r2 = pd.read_csv(DATA_DIR / "02_учётные_движения.csv", sep=";", encoding="utf-8-sig")
    r3 = pd.read_csv(DATA_DIR / "03_экспорт_телеметрии.csv", sep=";", encoding="utf-8-sig")
    r4 = pd.read_csv(DATA_DIR / "04_журнал_диспетчерских_решений.csv", sep=";", encoding="utf-8-sig")

    r1 = r1.drop_duplicates(subset=["Номер рапорта"])
    r2 = r2.drop_duplicates(subset=["Операция"])
    r3 = r3.drop_duplicates(subset=["Событие терминала"])
    r4 = r4.drop_duplicates(subset=["Код обращения"])

    lines: list[str] = [
        "-- =============================================================================",
        "-- Агрокосмос: PostgreSQL для автономной оранжереи",
        "-- 03_seed_data.sql — хронологическая идемпотентная загрузка данных из CSV",
        "-- =============================================================================",
        "",
        "BEGIN;",
        "SET search_path TO agrocosmos, public;",
        "",
    ]

    # 1. Модули
    module_meta = [
        ("MOD-A", "Купол «Аврора»", "Северный исследовательский купол (секции А-01..А-03)"),
        ("MOD-B", "Купол «Гелиос»", "Солнечный биомодуль (секции Б-01..Б-03)"),
        ("MOD-V", "Купол «Зенит»", "Модуль длительных циклов (секции В-01..В-03)"),
        ("MOD-G", "Купол «Орбита»", "Орбитальный экспериментальный модуль (секции Г-01..Г-03)"),
    ]
    lines.append("-- 1. Модули (4)")
    lines.append("INSERT INTO modules (code, name, description) VALUES")
    lines.append(",\n".join(
        f"    ({sql_str(c)}, {sql_str(n)}, {sql_str(d)})" for c, n, d in module_meta
    ) + "\nON CONFLICT (code) DO NOTHING;\n")

    # 2. Зоны
    zones_df = (
        r1[["Рабочий купол", "Участок на схеме"]]
        .drop_duplicates()
        .sort_values(["Рабочий купол", "Участок на схеме"])
    )
    lines.append("-- 2. Зоны выращивания (12)")
    for _, row in zones_df.iterrows():
        mod_name = row["Рабочий купол"]
        full_label = row["Участок на схеме"]
        z_code = full_label.split(" ")[0].strip()
        z_sec = full_label.split("(", 1)[1].rstrip(")").strip() if "(" in full_label else full_label
        lines.append(
            f"INSERT INTO zones (module_id, code, section) "
            f"SELECT module_id, {sql_str(z_code)}, {sql_str(z_sec)} "
            f"FROM modules WHERE name = {sql_str(mod_name)} ON CONFLICT (code) DO NOTHING;"
        )
    lines.append("")

    # 3. Персонал (все 6 сотрудников несут сменные дежурства — операторы и инженеры)
    staff_roles = {
        "Е. Садовская": "operator",
        "С. Лаврова": "operator",
        "К. Морозова": "operator",
        "Р. Миронов": "operator",
        "М. Пахомов": "engineer",
        "И. Руденко": "engineer",
    }
    staff_names = sorted(set(r1["Дежурный"].unique()) | set(r4["Ответственный по журналу"].unique()))
    lines.append("-- 3. Персонал станции (6)")
    lines.append("INSERT INTO staff (full_name, role_title) VALUES")
    lines.append(",\n".join(
        f"    ({sql_str(name)}, {sql_str(staff_roles.get(name, 'operator'))})" for name in staff_names
    ) + "\nON CONFLICT (full_name) DO NOTHING;\n")

    # 4. Культуры
    crop_codes = {
        "Микрозелень редиса «Рубин»": "RADISH_RUBIN",
        "Микрозелень гороха «Вектор»": "PEA_VECTOR",
        "Руккола «Спутник»": "ARUGULA_SPUTNIK",
        "Шпинат «Полюс»": "SPINACH_POLUS",
        "Базилик «Орион»": "BASIL_ORION",
        "Салат «Каскад»": "LETTUCE_KASKAD",
    }
    crop_dur = (
        r1.groupby("Наименование на лотке")["Ориентировочный срок, дней"]
        .median()
        .round()
        .astype(int)
        .to_dict()
    )
    lines.append("-- 4. Культуры (6)")
    lines.append("INSERT INTO crops (code, name, default_duration_days) VALUES")
    lines.append(",\n".join(
        f"    ({sql_str(code)}, {sql_str(name)}, {crop_dur[name]})"
        for name, code in crop_codes.items()
    ) + "\nON CONFLICT (code) DO NOTHING;\n")

    # 5. Ресурсы
    res_meta = [
        ("WATER", "Вода для полива", "л", "7.00"),
        ("CONC_A", "Концентрат A", "л", "5.00"),
        ("CONC_B", "Концентрат B", "л", "5.00"),
    ]
    lines.append("-- 5. Ресурсы (3)")
    lines.append("INSERT INTO resources (code, name, unit, min_reserve_days) VALUES")
    lines.append(",\n".join(
        f"    ({sql_str(c)}, {sql_str(n)}, {sql_str(u)}, {d})" for c, n, u, d in res_meta
    ) + "\nON CONFLICT (code) DO NOTHING;\n")

    # 6. Независимые агротехнологические нормы расхода (M:N)
    # Задаются как плановые регламентные значения, не выводимые из фактических списаний
    agronomic_norms = [
        ("RADISH_RUBIN",    "WATER",  "4.500"),
        ("RADISH_RUBIN",    "CONC_A", "0.110"),
        ("RADISH_RUBIN",    "CONC_B", "0.080"),
        ("PEA_VECTOR",      "WATER",  "4.500"),
        ("PEA_VECTOR",      "CONC_A", "0.110"),
        ("PEA_VECTOR",      "CONC_B", "0.080"),
        ("ARUGULA_SPUTNIK", "WATER",  "6.000"),
        ("ARUGULA_SPUTNIK", "CONC_A", "0.145"),
        ("ARUGULA_SPUTNIK", "CONC_B", "0.105"),
        ("BASIL_ORION",     "WATER",  "5.200"),
        ("BASIL_ORION",     "CONC_A", "0.130"),
        ("BASIL_ORION",     "CONC_B", "0.095"),
        ("LETTUCE_KASKAD",  "WATER",  "6.000"),
        ("LETTUCE_KASKAD",  "CONC_A", "0.145"),
        ("LETTUCE_KASKAD",  "CONC_B", "0.105"),
        ("SPINACH_POLUS",   "WATER",  "6.000"),
        ("SPINACH_POLUS",   "CONC_A", "0.145"),
        ("SPINACH_POLUS",   "CONC_B", "0.105"),
    ]
    lines.append("-- 6. Плановые регламентные нормы потребления ресурсов по культурам (M:N, 18)")
    for c_code, r_code, qty in agronomic_norms:
        lines.append(
            f"INSERT INTO crop_resource_norms (crop_id, resource_id, planned_daily_qty) "
            f"SELECT c.crop_id, r.resource_id, {qty} "
            f"FROM crops c, resources r "
            f"WHERE c.code = {sql_str(c_code)} AND r.code = {sql_str(r_code)} "
            f"ON CONFLICT (crop_id, resource_id) DO NOTHING;"
        )
    lines.append("")

    # 7. Типы датчиков и версионированные пороги (3 + 3)
    sensor_types_meta = [
        ("TEMP", "температура воздуха", "°C", "19.000", "25.000", "-10.000", "60.000"),
        ("HUMIDITY", "относительная влажность", "%", "50.000", "70.000", "0.000", "100.000"),
        ("EC", "электропроводность раствора", "мСм/см", "1.350", "2.200", "0.000", "10.000"),
    ]
    lines.append("-- 7. Типы датчиков и начальные версии порогов (3 + 3)")
    lines.append("INSERT INTO sensor_types (code, channel_name, unit) VALUES")
    lines.append(",\n".join(
        f"    ({sql_str(c)}, {sql_str(n)}, {sql_str(u)})"
        for c, n, u, _, _, _, _ in sensor_types_meta
    ) + "\nON CONFLICT (code) DO NOTHING;\n")
    for c, _, _, nlo, nhi, plo, phi in sensor_types_meta:
        lines.append(
            f"INSERT INTO sensor_type_limits "
            f"(sensor_type_id, normal_min, normal_max, plausible_min, plausible_max, valid_from, valid_to, notes) "
            f"SELECT st.sensor_type_id, {nlo}, {nhi}, {plo}, {phi}, "
            f"'2026-10-01 00:00:00+00'::timestamptz, NULL, 'Стартовые регламентные пороги станции' "
            f"FROM sensor_types st WHERE st.code = {sql_str(c)} "
            f"AND NOT EXISTS (SELECT 1 FROM sensor_type_limits l WHERE l.sensor_type_id = st.sensor_type_id AND l.valid_from = '2026-10-01 00:00:00+00'::timestamptz);"
        )
    lines.append("")

    # 8. Единая хронологическая лента: открытие циклов, поставки, списания, закрытие циклов
    # Это позволяет строгому триггеру trg_prevent_resource_overdraft валидировать
    # статус цикла (active), диапазон дат и остаток в реальной хронологии.
    r1_sorted = r1.sort_values(["Время записи (UTC)", "Номер рапорта"])
    timeline: list[tuple[str, int, str, str]] = []

    for lot_code, grp in r1_sorted.groupby("Маркировка посева", sort=True):
        last = grp.iloc[-1]
        z_code = last["Участок на схеме"].split(" ")[0].strip()
        crop_name = last["Наименование на лотке"]
        start_date = last["Дата запуска лотка"]
        planned_days = int(last["Ориентировочный срок, дней"])
        is_closed = last["Состояние по смене"] == "закрытие посева"

        # Событие запуска цикла (приоритет 0 в начале суток)
        stmt_open = (
            f"INSERT INTO growth_cycles (lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days, status) "
            f"SELECT {sql_str(lot_code)}, z.zone_id, z.module_id, c.crop_id, {sql_str(start_date)}::date, {planned_days}, 'active' "
            f"FROM zones z, crops c WHERE z.code = {sql_str(z_code)} AND c.name = {sql_str(crop_name)} "
            f"AND NOT EXISTS (SELECT 1 FROM growth_cycles WHERE lot_code = {sql_str(lot_code)});"
        )
        timeline.append((f"{start_date} 00:00", 0, lot_code, stmt_open))

        if is_closed:
            close_date = last["Время записи (UTC)"][:10]
            stmt_close = (
                f"UPDATE growth_cycles SET status = 'completed', actual_end_date = {sql_str(close_date)}::date "
                f"WHERE lot_code = {sql_str(lot_code)} AND status = 'active';"
            )
            timeline.append((f"{close_date} 23:59", 3, lot_code, stmt_close))

    r2_sorted = r2.sort_values(["Момент (UTC)", "Операция"])
    for _, row in r2_sorted.iterrows():
        op_type = row["Тип записи в журнале"]
        ext_id = row["Операция"]
        mod_name = row["Куда отнесено"]
        res_name = row["Номенклатура"]
        qty = f"{float(row['Количество']):.3f}"
        ts_raw = row["Момент (UTC)"]
        ts = sql_ts(ts_raw)
        doc_ref = row["Документ-основание"]
        notes = row["Пояснение диспетчера"]

        if op_type in ("ввод по инвентаризации", "поступление в купол"):
            s_type = "inventory_opening" if op_type == "ввод по инвентаризации" else "replenishment"
            stmt = (
                f"INSERT INTO supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref, notes) "
                f"SELECT {sql_str(ext_id)}, m.module_id, r.resource_id, {sql_str(s_type)}, {qty}, {ts}, {sql_str(doc_ref)}, {sql_str(notes)} "
                f"FROM modules m, resources r WHERE m.name = {sql_str(mod_name)} AND r.name = {sql_str(res_name)} "
                f"AND NOT EXISTS (SELECT 1 FROM supplies WHERE external_id = {sql_str(ext_id)});"
            )
            timeline.append((ts_raw, 1, ext_id, stmt))
        else:
            lot_code = row["Маркировка посева (если есть)"]
            stmt = (
                f"INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref, notes) "
                f"SELECT {sql_str(ext_id)}, gc.cycle_id, gc.module_id, r.resource_id, {qty}, {ts}, {sql_str(doc_ref)}, {sql_str(notes)} "
                f"FROM growth_cycles gc, resources r "
                f"WHERE gc.lot_code = {sql_str(lot_code)} AND r.name = {sql_str(res_name)} "
                f"AND NOT EXISTS (SELECT 1 FROM consumptions WHERE external_id = {sql_str(ext_id)});"
            )
            timeline.append((ts_raw, 2, ext_id, stmt))

    timeline.sort(key=lambda x: (x[0], x[1], x[2]))
    lines.append(f"-- 8. Хронологическая загрузка циклов (18) и движений ресурсов ({len(r2_sorted)})")
    for _, _, _, stmt in timeline:
        lines.append(stmt)
    lines.append("")

    # 9. Сменные рапорты
    lines.append(f"-- 9. Сменные рапорты ({len(r1_sorted)})")
    for _, row in r1_sorted.iterrows():
        lines.append(
            f"INSERT INTO shift_reports (external_id, cycle_id, staff_id, recorded_at, stage_name, comment) "
            f"SELECT {sql_str(row['Номер рапорта'])}, gc.cycle_id, s.staff_id, "
            f"{sql_ts(row['Время записи (UTC)'])}, {sql_str(row['Состояние по смене'])}, {sql_str(row['Комментарий смены'])} "
            f"FROM growth_cycles gc, staff s "
            f"WHERE gc.lot_code = {sql_str(row['Маркировка посева'])} AND s.full_name = {sql_str(row['Дежурный'])} "
            f"ON CONFLICT (external_id) DO NOTHING;"
        )
    lines.append("")

    # 10. Датчики
    sensors_df = (
        r3[["Код контроллера", "Место установки", "Канал наблюдения"]]
        .drop_duplicates()
        .sort_values("Код контроллера")
    )
    lines.append(f"-- 10. Датчики ({len(sensors_df)})")
    for _, row in sensors_df.iterrows():
        z_code = row["Место установки"].split(" ")[0].strip()
        lines.append(
            f"INSERT INTO sensors (controller_code, zone_id, sensor_type_id, installed_at) "
            f"SELECT {sql_str(row['Код контроллера'])}, z.zone_id, st.sensor_type_id, '2026-10-19 00:00:00+00'::timestamptz "
            f"FROM zones z, sensor_types st "
            f"WHERE z.code = {sql_str(z_code)} AND st.channel_name = {sql_str(row['Канал наблюдения'])} "
            f"ON CONFLICT (controller_code) DO NOTHING;"
        )
    lines.append("")

    # 11. Показания телеметрии
    r3_sorted = r3.sort_values(["Получено (UTC)", "Событие терминала"])
    lines.append(f"-- 11. Показания телеметрии ({len(r3_sorted)})")
    for _, row in r3_sorted.iterrows():
        lines.append(
            f"INSERT INTO readings (external_id, sensor_id, measured_at, value, transmission_source) "
            f"SELECT {sql_str(row['Событие терминала'])}, s.sensor_id, {sql_ts(row['Получено (UTC)'])}, "
            f"{float(row['Величина']):.3f}, {sql_str(row['Источник передачи'])} "
            f"FROM sensors s WHERE s.controller_code = {sql_str(row['Код контроллера'])} "
            f"AND NOT EXISTS (SELECT 1 FROM readings WHERE external_id = {sql_str(row['Событие терминала'])});"
        )
    lines.append("")

    # 12. Журнал диспетчерских обращений
    status_map = {
        "закрыто": "closed",
        "в работе": "in_progress",
        "открыто": "open",
    }
    r4_sorted = r4.sort_values(["Зафиксировано (UTC)", "Код обращения"])
    lines.append(f"-- 12. Диспетчерские обращения ({len(r4_sorted)})")
    for _, row in r4_sorted.iterrows():
        st = status_map[row["Текущая отметка"]]
        lines.append(
            f"INSERT INTO dispatch_incidents "
            f"(external_id, zone_id, staff_id, recorded_at, topic, message_text, action_summary, status, channel, due_at) "
            f"SELECT {sql_str(row['Код обращения'])}, z.zone_id, s.staff_id, "
            f"{sql_ts(row['Зафиксировано (UTC)'])}, {sql_str(row['Тема сообщения'])}, {sql_str(row['Текст сообщения'])}, "
            f"{sql_str(row['Что поручено / итог'])}, {sql_str(st)}, {sql_str(row['Канал получения'])}, "
            f"{sql_ts(row['Контрольная дата (UTC)'])} "
            f"FROM zones z, staff s "
            f"WHERE z.code = {sql_str(row['Локация, указанная сменой'])} AND s.full_name = {sql_str(row['Ответственный по журналу'])} "
            f"ON CONFLICT (external_id) DO NOTHING;"
        )
    lines.append("")

    # 13. Связка обращений и отклонений телеметрии (M:N) строго по соответствию «тема — канал» (±24ч)
    lines.extend([
        "-- 13. Связка нештатных обращений с отклонениями телеметрии по соответствию «тема — канал» (±24ч)",
        "INSERT INTO incident_deviations (incident_id, deviation_id)",
        "SELECT di.incident_id, d.deviation_id",
        "FROM dispatch_incidents di",
        "JOIN sensors s       ON s.zone_id = di.zone_id",
        "JOIN sensor_types st ON st.sensor_type_id = s.sensor_type_id",
        "JOIN readings r      ON r.sensor_id = s.sensor_id",
        "JOIN deviations d    ON d.reading_id = r.reading_id",
        "WHERE ABS(EXTRACT(EPOCH FROM (di.recorded_at - r.measured_at))) <= 86400",
        "  AND (",
        "        (di.topic IN ('контроль увлажнения', 'проветривание') AND st.code = 'HUMIDITY')",
        "     OR (di.topic = 'тепловая нагрузка' AND st.code = 'TEMP')",
        "     OR (di.topic IN ('калибровка', 'питательная смесь') AND st.code = 'EC')",
        "  )",
        "ON CONFLICT (incident_id, deviation_id) DO NOTHING;",
        "",
        "-- 14. Актуализация статусов отклонений на основе статусов связанных диспетчерских обращений",
        "UPDATE deviations d",
        "   SET status = 'resolved'",
        " WHERE d.status = 'open'",
        "   AND EXISTS (",
        "       SELECT 1 FROM incident_deviations idv",
        "       JOIN dispatch_incidents di ON di.incident_id = idv.incident_id",
        "       WHERE idv.deviation_id = d.deviation_id AND di.status = 'closed'",
        "   )",
        "   AND NOT EXISTS (",
        "       SELECT 1 FROM incident_deviations idv",
        "       JOIN dispatch_incidents di ON di.incident_id = idv.incident_id",
        "       WHERE idv.deviation_id = d.deviation_id AND di.status IN ('open', 'in_progress')",
        "   );",
        "",
        "UPDATE deviations d",
        "   SET status = 'acknowledged'",
        " WHERE d.status = 'open'",
        "   AND EXISTS (",
        "       SELECT 1 FROM incident_deviations idv",
        "       JOIN dispatch_incidents di ON di.incident_id = idv.incident_id",
        "       WHERE idv.deviation_id = d.deviation_id AND di.status = 'in_progress'",
        "   );",
        "",
        "-- 15. Дополнительные статусы для полноты демонстрационной модели (не влияют на проведённый баланс CSV)",
        "-- Запланированный цикл на будущую дату",
        "INSERT INTO growth_cycles (lot_code, zone_id, module_id, crop_id, start_date, planned_duration_days, status)",
        "SELECT 'ЛОТ-119-ПЛ', z.zone_id, z.module_id, c.crop_id, DATE '2026-11-25', 14, 'planned'",
        "FROM zones z, crops c WHERE z.code = 'А-01' AND c.code = 'RADISH_RUBIN'",
        "ON CONFLICT (lot_code) DO NOTHING;",
        "",
        "-- Сторнированная поставка (status = 'cancelled')",
        "INSERT INTO supplies (external_id, module_id, resource_id, supply_type, quantity, occurred_at, document_ref, status, notes, cancelled_by, cancelled_at, cancel_reason)",
        "SELECT 'ДВ-ОТМ-001', m.module_id, r.resource_id, 'replenishment', 25.000, '2026-11-12 06:15:00+00'::timestamptz, 'ПОП-А-ERR', 'cancelled', 'Отменённый дубль накладной', 'agro_operator', '2026-11-12 06:20:00+00'::timestamptz, 'Повторный ввод накладной'",
        "FROM modules m, resources r WHERE m.code = 'MOD-A' AND r.code = 'WATER'",
        "AND NOT EXISTS (SELECT 1 FROM supplies WHERE external_id = 'ДВ-ОТМ-001');",
        "",
        "-- Сторнированное списание (status = 'cancelled')",
        "INSERT INTO consumptions (external_id, cycle_id, module_id, resource_id, quantity, occurred_at, document_ref, status, notes, cancelled_by, cancelled_at, cancel_reason)",
        "SELECT 'ДВ-ОТМ-002', gc.cycle_id, gc.module_id, r.resource_id, 5.500, '2026-11-12 22:20:00+00'::timestamptz, 'НОР-ЛОТ-113-ERR', 'cancelled', 'Отменённый повторный ввод оператора', 'agro_operator', '2026-11-12 22:25:00+00'::timestamptz, 'Дублирующий ввод смены'",
        "FROM growth_cycles gc, resources r WHERE gc.lot_code = 'ЛОТ-113' AND r.code = 'WATER'",
        "AND NOT EXISTS (SELECT 1 FROM consumptions WHERE external_id = 'ДВ-ОТМ-002');",
        "",
        "COMMIT;",
        "",
    ])

    OUT_SQL.write_text("\n".join(lines), encoding="utf-8")
    print(f"Generated {OUT_SQL} ({OUT_SQL.stat().st_size:,} bytes, {len(lines):,} lines)")


if __name__ == "__main__":
    main()
