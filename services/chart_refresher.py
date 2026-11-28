from __future__ import annotations

import csv
import gzip
import json
import sqlite3
from datetime import date, datetime, time
from pathlib import Path
from typing import Any, Mapping, Sequence

from collectors.base import CollectorRecord
from .result_writer import RESULT_COLUMNS, ResultWriter
from .trading_calendar import SEOUL


class ChartRefreshError(RuntimeError):
    pass


class ChartRefresher:
    def __init__(self, writer: ResultWriter, *, app_database_path: Path | None = None) -> None:
        self.writer = writer
        self.cache_path = writer.data_directory / "kospi_fgi_v2_1_chart.csv"
        self.app_database_path = app_database_path

    def refresh(self, raw_records: Sequence[CollectorRecord] | None = None) -> date:
        stored_rows = self.writer.read_csv(self.writer.results_path)
        rows = sorted((row for row in stored_rows if row.get("status") == "final"), key=lambda row: row["date"])
        displayable = self._app_database_rows(stored_rows)
        if not displayable:
            raise ChartRefreshError("그래프에 반영할 산출 결과가 없습니다.")
        latest_result_date = date.fromisoformat(displayable[-1]["date"])
        records = self.writer.load_raw_records() if raw_records is None else raw_records
        observed = {r.date for r in records if r.value is not None
                    and r.status in {"final", "provisional_close", "provisional_intraday"}}
        holding = displayable[-1].get("status") == "carried_forward" and any(day < latest_result_date for day in observed)
        if latest_result_date not in observed and not holding:
            raise ChartRefreshError(f"그래프 결과의 대상일 원자료가 없습니다: {latest_result_date}")
        # Section 12 permits incomplete raw for a final result. Do not impose a
        # second contradictory completeness policy here. Validate before writing.
        if self.writer.read_csv(self.cache_path) != rows:
            ResultWriter.write_csv_atomic(self.cache_path, RESULT_COLUMNS, rows)
        if self.app_database_path:
            # 확정치 캐시(CSV)와 달리 앱에는 잠정치도 넘긴다. 앱이 그 단계를
            # 표시할 수 있어야 장중·장 종료 후 값이 화면에 나온다. 확정된 날을
            # 잠정치로 되돌리는 일은 upsert 쪽에서 막는다.
            for row in self._app_database_rows(stored_rows):
                self._upsert_app_database(row)
            self._upsert_kospi_candles()
        reread = self.writer.read_csv(self.cache_path)
        if reread != rows:
            raise ChartRefreshError("그래프 캐시의 최신 표시 날짜 검증에 실패했습니다.")
        return latest_result_date

    @staticmethod
    def _app_database_rows(stored_rows: Sequence[Mapping[str, str]]) -> list[Mapping[str, str]]:
        """Result rows the app should see, one per date, newest status winning.

        A date can hold only one row in the result store, so this is really just
        a filter: every calculated status the app knows how to display, in date
        order, with the ones it has no rendering for left out.
        """

        displayable = {"final", "provisional_close", "intraday_provisional", "carried_forward"}
        rows = [row for row in stored_rows if row.get("status") in displayable]
        rows.sort(key=lambda row: row["date"])
        return rows

    def _latest_complete_raw_date(
        self, raw_records: Sequence[CollectorRecord] | None = None
    ) -> date:
        from .raw_data_validator import REQUIRED_FIELDS

        # The caller usually already holds the parsed raw store; reparsing it
        # here doubled the cost of every single refresh.
        records = self.writer.load_raw_records() if raw_records is None else raw_records
        by_day: dict[date, set[str]] = {}
        for record in records:
            if record.status == "final" and record.value is not None:
                by_day.setdefault(record.date, set()).add(record.field)
        complete = [day for day, fields in by_day.items() if REQUIRED_FIELDS.issubset(fields)]
        if not complete:
            raise ChartRefreshError("필수 원자료가 모두 final인 날짜가 없습니다.")
        return max(complete)

    def kospi_daily_candles(self) -> dict[date, tuple[float, float, float, float]]:
        """KOSPI OHLC per session, read from the KRX Open API disk cache.

        S1~S7 only need the close, so the collectors store just that. The chart
        wants candles, and the cached index responses already carry open, high
        and low alongside it -- reading them back costs no request.
        """

        directory = self.writer.data_directory / "krx-open-api-cache" / "idx__kospi_dd_trd"
        if not directory.is_dir():
            return {}
        candles: dict[date, tuple[float, float, float, float]] = {}
        for path in sorted(directory.glob("*.json.gz")):
            stem = path.name.split(".", 1)[0]
            if len(stem) != 8 or not stem.isdigit():
                continue
            try:
                with gzip.open(path, "rt", encoding="utf-8") as handle:
                    rows = json.load(handle).get("rows", [])
            except (OSError, json.JSONDecodeError):
                continue
            row = next(
                (item for item in rows
                 if isinstance(item, Mapping)
                 and str(item.get("IDX_NM", "")).strip() in {"코스피", "KOSPI"}),
                None,
            )
            if row is None:
                continue
            values = [self._number(row.get(key)) for key in
                      ("OPNPRC_IDX", "HGPRC_IDX", "LWPRC_IDX", "CLSPRC_IDX")]
            if any(value is None for value in values):
                continue
            candles[date(int(stem[:4]), int(stem[4:6]), int(stem[6:]))] = tuple(values)  # type: ignore[arg-type]
        return candles

    def _upsert_kospi_candles(self) -> None:
        """Fill the chart's KOSPI columns for every session we hold.

        The index itself only exists once the five-year warm-up is satisfied, so
        the price series reaches much further back than the score does. Rows are
        created for those earlier sessions with no score attached.
        """

        candles = self.kospi_daily_candles()
        if not candles or self.app_database_path is None:
            return
        connection = sqlite3.connect(self.app_database_path, timeout=30)
        try:
            connection.execute("BEGIN IMMEDIATE")
            for day, (open_price, high, low, close) in candles.items():
                key = day.isoformat()
                timestamp = datetime.combine(day, time(15, 30), SEOUL).timestamp()
                updated = connection.execute(
                    """UPDATE market_snapshots
                    SET kospi_open=?, kospi_high=?, kospi_low=?, kospi_close=?
                    WHERE day_key=?""",
                    (open_price, high, low, close, key),
                ).rowcount
                if not updated:
                    connection.execute(
                        """INSERT INTO market_snapshots (
                        day_key,timestamp,kospi_open,kospi_high,kospi_low,kospi_close,
                        post_count,data_source,imported_at,
                        keyword_metrics,source_metrics,hourly_metrics,component_metrics
                        ) VALUES (?,?,?,?,?,?,0,'KRX',?,
                        CAST('[]' AS BLOB),CAST('[]' AS BLOB),CAST('[]' AS BLOB),CAST('[]' AS BLOB))""",
                        (key, timestamp, open_price, high, low, close, datetime.now().timestamp()),
                    )
            connection.commit()
        except Exception:
            connection.rollback()
            raise
        finally:
            connection.close()

    @staticmethod
    def _number(value: Any) -> float | None:
        text = str(value or "").replace(",", "").strip()
        if not text:
            return None
        try:
            return float(text)
        except ValueError:
            return None

    def _upsert_app_database(self, row: Mapping[str, str]) -> None:
        path = self.app_database_path
        if path is None or not path.exists():
            raise ChartRefreshError(f"앱 SQLite를 찾을 수 없습니다: {path}")
        day = date.fromisoformat(row["date"])
        timestamp = datetime.combine(day, time(15, 30), SEOUL).timestamp()
        calculated_at = datetime.fromisoformat(row["calculated_at"]).timestamp()
        cutoff = datetime.fromisoformat(row["data_cutoff_at"]).timestamp()
        components = json.loads(row["components_json"])
        component_names = {
            "S1": "S1 시장 모멘텀", "S2": "S2 주가 강세", "S3": "S3 시장 폭",
            "S4": "S4 풋·콜 옵션 심리", "S5": "S5 시장 변동성",
            "S6": "S6 안전자산 수요", "S7": "S7 신용위험 선호",
        }
        metrics = [
            {
                "name": component_names[item["code"]],
                "score": item["score"], "weight": 1 / 7,
                "rawValue": item["raw_value"], "percentile": item["percentile"],
                # 결측 구성요소는 전 거래일 점수를 잇는다. 계산 결과가 이미
                # 구성요소별 실제 출처일을 들고 있으므로, 앱 DB로 옮길 때 그
                # 날짜를 대상일로 덮으면 완성도와 '전일 승계' 안내가 모두 틀린다.
                "sourceDate": item.get("source_date") or row["date"],
                "source": row["data_source"],
                "note": item.get("note") or ("결측 · 전 거래일 점수 유지" if item.get("is_fallback") else None),
            }
            for item in components
        ]
        encoded = json.dumps(metrics, ensure_ascii=False, separators=(",", ":")).encode()
        status = row.get("status") or "final"
        connection = sqlite3.connect(path, timeout=30)
        try:
            connection.execute("BEGIN IMMEDIATE")
            connection.execute(
                """CREATE TABLE IF NOT EXISTS fear_greed_stage_snapshots (
                stage TEXT PRIMARY KEY NOT NULL,
                day_key TEXT NOT NULL,
                timestamp REAL NOT NULL,
                fear_greed_score REAL NOT NULL,
                fear_greed_status TEXT NOT NULL,
                calculated_at REAL,
                data_cutoff_at REAL,
                data_source TEXT NOT NULL,
                imported_at REAL NOT NULL,
                component_metrics BLOB NOT NULL
                )"""
            )
            stage = self._stage_for_status(status)
            if stage is not None:
                # 단계별 마지막 값을 따로 보존한다. 장 종료 후 값이나 확정치가
                # 들어와도 장중 값은 그대로 남고, 다음 장중 계산만 그 칸을 바꾼다.
                connection.execute(
                    """INSERT INTO fear_greed_stage_snapshots (
                    stage,day_key,timestamp,fear_greed_score,fear_greed_status,
                    calculated_at,data_cutoff_at,data_source,imported_at,component_metrics
                    ) VALUES (?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(stage) DO UPDATE SET
                    day_key=excluded.day_key,timestamp=excluded.timestamp,
                    fear_greed_score=excluded.fear_greed_score,
                    fear_greed_status=excluded.fear_greed_status,
                    calculated_at=excluded.calculated_at,
                    data_cutoff_at=excluded.data_cutoff_at,
                    data_source=excluded.data_source,
                    imported_at=excluded.imported_at,
                    component_metrics=excluded.component_metrics
                    WHERE excluded.day_key > fear_greed_stage_snapshots.day_key
                       OR (excluded.day_key = fear_greed_stage_snapshots.day_key
                           AND COALESCE(excluded.calculated_at, 0)
                               >= COALESCE(fear_greed_stage_snapshots.calculated_at, 0))""",
                    (
                        stage, row["date"], timestamp, float(row["fear_greed_score"]),
                        status, calculated_at, cutoff, row["data_source"],
                        datetime.now().timestamp(), encoded,
                    ),
                )
            existing = connection.execute(
                """SELECT fear_greed_score,fear_greed_status,calculated_at,
                   data_cutoff_at,data_source,component_metrics
                   FROM market_snapshots WHERE day_key = ?""",
                (row["date"],),
            ).fetchone()
            if existing:
                # 확정된 날은 잠정치로 되돌리지 않는다. 같은 날을 장중에 여러 번
                # 계산하고 마감 후 확정으로 올리는 순서만 허용된다.
                if existing[1] == "final" and status != "final":
                    connection.commit()
                    return
                unchanged = (
                    existing[0] == float(row["fear_greed_score"])
                    and existing[1] == status
                    and existing[2] == calculated_at
                    and existing[3] == cutoff
                    and existing[4] == row["data_source"]
                    and existing[5] == encoded
                )
                if not unchanged:
                    connection.execute(
                        """UPDATE market_snapshots SET fear_greed_score=?, fear_greed_status=?,
                        calculated_at=?, data_cutoff_at=?, data_source=?, component_metrics=?, imported_at=?
                        WHERE day_key=?""",
                        (float(row["fear_greed_score"]), status, calculated_at, cutoff, row["data_source"], encoded, datetime.now().timestamp(), row["date"]),
                    )
            else:
                connection.execute(
                    """INSERT INTO market_snapshots (
                    day_key,timestamp,fear_greed_score,fear_greed_status,calculated_at,data_cutoff_at,
                    post_count,data_source,imported_at,keyword_metrics,source_metrics,hourly_metrics,component_metrics
                    ) VALUES (?,?,?,?,?,?,0,?,?,CAST('[]' AS BLOB),CAST('[]' AS BLOB),CAST('[]' AS BLOB),?)""",
                    (row["date"], timestamp, float(row["fear_greed_score"]), status, calculated_at, cutoff, row["data_source"], datetime.now().timestamp(), encoded),
                )
            connection.commit()
        except Exception:
            connection.rollback()
            raise
        finally:
            connection.close()

    @staticmethod
    def _stage_for_status(status: str) -> str | None:
        if status in {"intraday_provisional", "provisional_intraday"}:
            return "intraday"
        if status == "provisional_close":
            return "close"
        if status == "final":
            return "final"
        return None
