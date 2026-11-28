from __future__ import annotations

import csv
import json
import os
import tempfile
from datetime import date, datetime, time
from decimal import Decimal
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from collectors.base import CollectorRecord
from .fgi_calculator import FGIComponent, FGIResult
from .trading_calendar import SEOUL


RAW_COLUMNS = [
    "date", "field", "value", "source", "source_url_or_dataset",
    "retrieved_at_kst", "status", "unit", "metadata_json",
]
RESULT_COLUMNS = [
    "date", "fear_greed_score", "S1", "S2", "S3", "S4", "S5", "S6", "S7",
    "status", "coverage", "calculated_at", "data_cutoff_at", "data_source",
    "raw_snapshot_path", "components_json",
]
WIDE_RAW_FIELDS = (
    "kospi_close", "new_high_count", "new_low_count", "eligible_kospi_count",
    "advances", "declines", "put_option_value", "call_option_value", "vkospi",
    "kospi200_close", "ktb_total_return_index", "government_bond_3y_yield",
    "corporate_aa_3y_yield", "corporate_bbb_3y_yield",
)
COUNT_FIELDS = {
    "new_high_count", "new_low_count", "eligible_kospi_count", "advances", "declines",
}
# The template ships a `<field>_unit` column for every yield. Values are
# normalized to percent on import so S7 keeps consuming a single unit and the
# validator's percent requirement stays meaningful.
YIELD_UNIT_TO_PERCENT = {
    "percent": Decimal(1),
    "percentage_point": Decimal(1),
    "basis_point": Decimal("0.01"),
    "bp": Decimal("0.01"),
}


class ResultWriter:
    def __init__(self, data_directory: Path) -> None:
        self.data_directory = data_directory
        self.raw_path = data_directory / "kospi_fgi_v2_1_raw.csv"
        self.results_path = data_directory / "kospi_fgi_v2_1_results.csv"
        self.snapshot_directory = data_directory / "raw_snapshots"
        self.log_path = data_directory / "kospi_fgi_v2_1_collection.log.jsonl"
        self.data_directory.mkdir(parents=True, exist_ok=True)
        self.snapshot_directory.mkdir(parents=True, exist_ok=True)

    def upsert_raw(self, records: Sequence[CollectorRecord]) -> int:
        rows = self.read_csv(self.raw_path)
        by_key = {(row.get("date", ""), row.get("field", "")): row for row in rows}
        changed = 0
        for record in records:
            incoming = self._raw_row(record)
            key = (incoming["date"], incoming["field"])
            existing = by_key.get(key)
            if existing and existing.get("status") == "final" and incoming["status"] != "final":
                continue
            if existing and existing.get("status") == "final" and not incoming["value"]:
                continue
            # 값이 없는 기록은 수집 실패 자리표시자다. 그것이 이미 들어온 실제
            # 숫자를 지우면, 증권사 두 곳을 걸어 두었을 때 뒤에 도는 쪽이
            # 실패하기만 해도 앞에서 받아 둔 값이 사라진다.
            if existing and existing.get("value") and not incoming["value"]:
                continue
            if existing != incoming:
                by_key[key] = incoming
                changed += 1
        # Rewriting the whole raw store costs a full serialize of every record
        # ever collected. Skip it when the batch changed nothing.
        if not changed:
            return 0
        ordered = [by_key[key] for key in sorted(by_key)]
        self.write_csv_atomic(self.raw_path, RAW_COLUMNS, ordered)
        return changed

    def load_raw_records(self) -> list[CollectorRecord]:
        result: list[CollectorRecord] = []
        for row in self.read_csv(self.raw_path):
            raw_value = row.get("value", "")
            metadata_raw = row.get("metadata_json", "")
            result.append(
                CollectorRecord(
                    date=date.fromisoformat(row["date"]),
                    field=row["field"],
                    value=Decimal(raw_value) if raw_value not in (None, "") else None,
                    source=row.get("source", ""),
                    source_url_or_dataset=row.get("source_url_or_dataset", ""),
                    retrieved_at_kst=datetime.fromisoformat(row["retrieved_at_kst"]),
                    status=row.get("status", "missing"),
                    unit=row.get("unit") or None,
                    metadata=json.loads(metadata_raw) if metadata_raw else {},
                )
            )
        return result

    def records_for_date(self, day: date) -> list[CollectorRecord]:
        return [record for record in self.load_raw_records() if record.date == day]

    def final_result_dates(self) -> set[date]:
        return {
            date.fromisoformat(row["date"])
            for row in self.read_csv(self.results_path)
            if row.get("status") == "final" and row.get("date")
        }

    def load_result(self, day: date) -> FGIResult | None:
        """Rebuild a stored result so its components can be carried forward.

        v2.1 12항 keeps a missing component at the previous trading day's score,
        which means the previous day's scores have to be readable back out of the
        result store rather than recomputed.
        """

        key = day.isoformat()
        row = next((row for row in self.read_csv(self.results_path) if row.get("date") == key), None)
        if row is None or not row.get("fear_greed_score"):
            return None
        try:
            payload = json.loads(row.get("components_json") or "[]")
        except json.JSONDecodeError:
            return None
        components = tuple(
            FGIComponent(
                code=item["code"],
                raw_value=Decimal(str(item["raw_value"])),
                percentile=Decimal(str(item["percentile"])),
                score=Decimal(str(item["score"])),
                source_date=date.fromisoformat(item["source_date"]) if item.get("source_date") else day,
                is_fallback=bool(item.get("is_fallback", False)),
                note=item.get("note"),
            )
            for item in payload
            if {"code", "raw_value", "percentile", "score"} <= set(item)
        )
        if len(components) != 7:
            return None
        return FGIResult(
            date=day,
            fear_greed_score=Decimal(row["fear_greed_score"]),
            components=components,
            status=row.get("status", "final"),
            calculated_at=datetime.fromisoformat(row["calculated_at"]),
            data_cutoff_at=datetime.fromisoformat(row["data_cutoff_at"]),
            data_source=row.get("data_source", ""),
            raw_snapshot_path=row.get("raw_snapshot_path", ""),
            coverage=Decimal(row["coverage"]) if row.get("coverage") else Decimal(100),
        )

    def import_wide_raw_csv(self, path: Path) -> dict[str, Any]:
        rows = self.read_csv(path)
        if not rows:
            raise ValueError("가져올 원자료 행이 없습니다.")
        header = set(rows[0])
        required_columns = {
            "date", "kospi_close", "new_high_count", "new_low_count",
            "eligible_kospi_count", "advances", "declines", "put_option_value",
            "call_option_value", "vkospi", "ktb_total_return_index",
            "government_bond_3y_yield", "corporate_aa_3y_yield",
            "corporate_bbb_3y_yield",
        }
        missing_columns = sorted(required_columns - header)
        if missing_columns:
            raise ValueError(f"원자료 CSV 필수 열이 없습니다: {', '.join(missing_columns)}")

        records: list[CollectorRecord] = []
        imported_dates: set[date] = set()
        missing_by_field: dict[str, int] = {}
        for row in rows:
            day = date.fromisoformat(str(row.get("date") or "").strip())
            imported_dates.add(day)
            cutoff_raw = str(row.get("data_cutoff_at") or "").strip()
            retrieved_at = datetime.fromisoformat(cutoff_raw) if cutoff_raw else datetime.combine(day, time(15, 30), SEOUL)
            source = str(row.get("data_source") or "wide_raw_csv_import").strip()
            is_intraday = str(row.get("is_intraday") or "false").strip().casefold() in {"1", "true", "yes", "y"}
            for field in WIDE_RAW_FIELDS:
                if field not in row:
                    continue
                raw_value = str(row.get(field) or "").strip().replace(",", "")
                value = Decimal(raw_value) if raw_value else None
                if value is not None and (not value.is_finite() or (field in COUNT_FIELDS and (value < 0 or value != value.to_integral_value()))):
                    raise ValueError(f"{day} {field}: 유한한 숫자/음수가 아닌 정수가 필요합니다.")
                if value is None:
                    missing_by_field[field] = missing_by_field.get(field, 0) + 1
                unit = (
                    "count" if field in COUNT_FIELDS
                    else "percent" if field.endswith("_yield")
                    else "KRW" if field in {"put_option_value", "call_option_value"}
                    else "index_point"
                )
                if value is not None and field.endswith("_yield"):
                    value = self._yield_as_percent(row, field, value)
                records.append(CollectorRecord(
                    day,
                    field,
                    int(value) if value is not None and field in COUNT_FIELDS else value,
                    source,
                    str(path),
                    retrieved_at,
                    status="provisional_intraday" if is_intraday else "final" if value is not None else "missing",
                    unit=unit,
                    metadata={"imported_from_wide_csv": path.name, "series_id": str(row.get("ktb_total_return_index_series_id") or "")},
                ))
        changed = self.upsert_raw(records)
        return {
            "imported_trading_days": len(imported_dates),
            "changed_raw_records": changed,
            "missing_by_field": dict(sorted(missing_by_field.items())),
        }

    @staticmethod
    def _yield_as_percent(row: Mapping[str, Any], field: str, value: Decimal) -> Decimal:
        declared = str(row.get(f"{field}_unit") or "").strip().casefold().replace(" ", "_")
        if not declared:
            return value
        try:
            return value * YIELD_UNIT_TO_PERCENT[declared]
        except KeyError:
            raise ValueError(
                f"{field}_unit 값을 해석할 수 없습니다: {declared!r}. "
                f"허용 단위: {', '.join(sorted(YIELD_UNIT_TO_PERCENT))}"
            ) from None

    def write_snapshot(
        self,
        target_date: date,
        records: Sequence[CollectorRecord],
        *,
        collector_payloads: Mapping[str, Any],
        failures: Sequence[Mapping[str, Any]],
        validation_issues: Sequence[Mapping[str, Any]] = (),
    ) -> Path:
        path = self.snapshot_directory / f"{target_date.isoformat()}.json"
        payload = {
            "date": target_date.isoformat(),
            "records": [record.as_dict() for record in sorted(records, key=lambda value: value.field)],
            "collector_payloads": collector_payloads,
            "failures": list(failures),
            "validation_issues": list(validation_issues),
        }
        self._write_json_atomic(path, payload)
        return path

    def upsert_result(self, result: FGIResult) -> bool:
        rows = self.read_csv(self.results_path)
        by_date = {row.get("date", ""): row for row in rows}
        incoming = self._result_row(result)
        existing = by_date.get(incoming["date"])
        if existing and existing.get("status") == "final" and incoming["status"] != "final":
            return False
        if existing == incoming:
            return False
        by_date[incoming["date"]] = incoming
        self.write_csv_atomic(self.results_path, RESULT_COLUMNS, [by_date[key] for key in sorted(by_date)])
        return True

    def append_log(self, event: Mapping[str, Any]) -> None:
        self.log_path.parent.mkdir(parents=True, exist_ok=True)
        with self.log_path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(dict(event), ensure_ascii=False, sort_keys=True, default=str) + "\n")

    @staticmethod
    def _raw_row(record: CollectorRecord) -> dict[str, str]:
        value = "" if record.value is None else format(record.value, "f") if isinstance(record.value, Decimal) else str(record.value)
        return {
            "date": record.date.isoformat(),
            "field": record.field,
            "value": value,
            "source": record.source,
            "source_url_or_dataset": record.source_url_or_dataset,
            "retrieved_at_kst": record.retrieved_at_kst.isoformat(),
            "status": record.status,
            "unit": record.unit or "",
            "metadata_json": json.dumps(dict(record.metadata), ensure_ascii=False, sort_keys=True, separators=(",", ":")),
        }

    @staticmethod
    def _result_row(result: FGIResult) -> dict[str, str]:
        components = {component.code: component for component in result.components}
        return {
            "date": result.date.isoformat(),
            "fear_greed_score": format(result.fear_greed_score, "f"),
            **{code: format(components[code].score, "f") for code in ("S1", "S2", "S3", "S4", "S5", "S6", "S7")},
            "status": result.status,
            "coverage": format(result.coverage, "f"),
            "calculated_at": result.calculated_at.isoformat(),
            "data_cutoff_at": result.data_cutoff_at.isoformat(),
            "data_source": result.data_source,
            "raw_snapshot_path": result.raw_snapshot_path,
            "components_json": json.dumps([component.as_dict() for component in result.components], ensure_ascii=False, sort_keys=True, separators=(",", ":")),
        }

    @staticmethod
    def read_csv(path: Path) -> list[dict[str, str]]:
        if not path.exists() or path.stat().st_size == 0:
            return []
        with path.open(encoding="utf-8-sig", newline="") as handle:
            return list(csv.DictReader(handle))

    @staticmethod
    def write_csv_atomic(path: Path, fieldnames: Sequence[str], rows: Iterable[Mapping[str, Any]]) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary: str | None = None
        try:
            with tempfile.NamedTemporaryFile("w", encoding="utf-8-sig", newline="", dir=path.parent, delete=False) as handle:
                temporary = handle.name
                writer = csv.DictWriter(handle, fieldnames=fieldnames, extrasaction="ignore")
                writer.writeheader()
                writer.writerows(rows)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temporary, path)
        finally:
            if temporary and os.path.exists(temporary):
                os.unlink(temporary)

    @staticmethod
    def _write_json_atomic(path: Path, payload: Mapping[str, Any]) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary: str | None = None
        try:
            with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as handle:
                temporary = handle.name
                json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True, default=str)
                handle.write("\n")
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temporary, path)
        finally:
            if temporary and os.path.exists(temporary):
                os.unlink(temporary)
