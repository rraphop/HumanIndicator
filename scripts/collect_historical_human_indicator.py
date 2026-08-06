#!/usr/bin/env python3
"""Backfill daily human-indicator aggregates from Google News RSS titles.

Article titles are held in memory only. The output contains daily aggregate
metrics compatible with the app's CSV importer; titles and authors are never
written to disk.
"""

from __future__ import annotations

import argparse
import csv
import email.utils
import json
import math
import sqlite3
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Dict, Iterable, List, Sequence, Tuple
from zoneinfo import ZoneInfo


SEOUL = ZoneInfo("Asia/Seoul")
RSS_ENDPOINT = "https://news.google.com/rss/search"
BASE_QUERY = "(코스피 OR 코스닥 OR 증시 OR 주식시장)"
DATA_SOURCE = "Google 뉴스 RSS 일별 공개 기사 제목 집계(개인·비상업 분석용)"

# Keep this table synchronized with SentimentAnalyzer.keywordWeights.
KEYWORD_WEIGHTS: Dict[str, float] = {
    "매수": 1.0,
    "상한가": 2.0,
    "존버": 0.6,
    "가즈아": 1.5,
    "대박": 1.2,
    "반등": 1.1,
    "상승": 0.8,
    "급등": 1.6,
    "강세": 1.0,
    "신고가": 1.4,
    "회복": 0.8,
    "호재": 1.2,
    "랠리": 1.2,
    "돌파": 0.9,
    "유입": 0.5,
    "손절": -1.3,
    "폭락": -2.0,
    "망했다": -2.0,
    "하한가": -2.0,
    "물렸다": -1.2,
    "하락": -0.8,
    "급락": -1.7,
    "약세": -1.0,
    "공포": -1.3,
    "반대매매": -1.6,
    "서킷브레이커": -2.0,
    "투매": -1.7,
    "위기": -1.1,
    "충격": -1.0,
    "매도": -0.8,
    "불안": -0.8,
    "붕괴": -1.8,
    "쇼크": -1.4,
    "패닉": -1.8,
}


@dataclass(frozen=True)
class NewsItem:
    timestamp: datetime
    title: str
    source: str


@dataclass
class DailyAggregate:
    day: date
    human_raw_score: float
    human_score: float
    confidence: float
    post_count: int
    positive_ratio: float
    neutral_ratio: float
    negative_ratio: float
    keywords: List[dict]
    sources: List[dict]
    hourly: List[dict]


def clamp(value: float, lower: float = 0.0, upper: float = 100.0) -> float:
    return min(upper, max(lower, value))


def dates_inclusive(start: date, end: date) -> Iterable[date]:
    current = start
    while current <= end:
        yield current
        current += timedelta(days=1)


def rss_url(window_day: date) -> str:
    next_day = window_day + timedelta(days=1)
    query = f"{BASE_QUERY} after:{window_day.isoformat()} before:{next_day.isoformat()}"
    params = urllib.parse.urlencode(
        {"q": query, "hl": "ko", "gl": "KR", "ceid": "KR:ko"}
    )
    return f"{RSS_ENDPOINT}?{params}"


def parse_rss(payload: bytes) -> List[NewsItem]:
    root = ET.fromstring(payload)
    items: List[NewsItem] = []
    for node in root.findall(".//item"):
        title = (node.findtext("title") or "").strip()
        source = (node.findtext("source") or "Google 뉴스").strip() or "Google 뉴스"
        published = (node.findtext("pubDate") or "").strip()
        if not title or not published:
            continue
        timestamp = email.utils.parsedate_to_datetime(published)
        if timestamp.tzinfo is None:
            timestamp = timestamp.replace(tzinfo=timezone.utc)
        items.append(NewsItem(timestamp.astimezone(SEOUL), title, source))
    return items


def fetch_window(window_day: date, retries: int = 4) -> Tuple[date, List[NewsItem]]:
    request = urllib.request.Request(
        rss_url(window_day),
        headers={
            "Accept": "application/rss+xml, application/xml",
            "User-Agent": "HumanIndicator/1.1 (personal macOS historical aggregation)",
        },
    )
    last_error: Exception | None = None
    for attempt in range(retries):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return window_day, parse_rss(response.read())
        except Exception as error:  # Retry transient HTTP, TLS, and parse failures.
            last_error = error
            if attempt + 1 < retries:
                time.sleep(1.5 * (2**attempt))
    raise RuntimeError(f"{window_day.isoformat()} RSS 수집 실패: {last_error}")


def collect_items(start: date, end: date, workers: int) -> Dict[date, List[NewsItem]]:
    # A Seoul calendar day spans two UTC dates. Fetch one extra UTC window on
    # the left, then bucket strictly by the RSS item's Asia/Seoul timestamp.
    window_days = list(dates_inclusive(start - timedelta(days=1), end))
    by_day: Dict[date, List[NewsItem]] = defaultdict(list)
    failures: List[str] = []

    with ThreadPoolExecutor(max_workers=workers) as executor:
        futures = {executor.submit(fetch_window, day): day for day in window_days}
        completed = 0
        for future in as_completed(futures):
            completed += 1
            try:
                _, items = future.result()
                for item in items:
                    item_day = item.timestamp.date()
                    if start <= item_day <= end:
                        by_day[item_day].append(item)
            except Exception as error:
                failures.append(str(error))
            if completed % 10 == 0 or completed == len(window_days):
                print(f"RSS 조회 {completed}/{len(window_days)}", flush=True)

    if failures:
        raise RuntimeError("\n".join(failures))

    # Match the app: title-level deduplication within each aggregation day.
    for day, items in by_day.items():
        seen = set()
        unique: List[NewsItem] = []
        for item in sorted(items, key=lambda value: value.timestamp):
            if item.title not in seen:
                seen.add(item.title)
                unique.append(item)
        by_day[day] = unique
    return by_day


def post_weight(title: str) -> Tuple[float, List[str]]:
    folded = title.casefold()
    matched = [keyword for keyword in KEYWORD_WEIGHTS if keyword.casefold() in folded]
    value = sum(KEYWORD_WEIGHTS[keyword] for keyword in matched)
    return clamp(value, -2.5, 2.5), matched


def aggregate_day(
    day: date, items: Sequence[NewsItem], previous_counts: Dict[str, int] | None
) -> DailyAggregate:
    keyword_counts = {keyword: 0 for keyword in KEYWORD_WEIGHTS}
    source_weights: Dict[str, List[float]] = defaultdict(list)
    hours = [0] * 24
    weights: List[float] = []

    positive = neutral = negative = 0
    for item in items:
        weight, matched = post_weight(item.title)
        weights.append(weight)
        source_weights[item.source].append(weight)
        hours[item.timestamp.hour] += 1
        for keyword in matched:
            keyword_counts[keyword] += 1
        if weight > 0.15:
            positive += 1
        elif weight < -0.15:
            negative += 1
        else:
            neutral += 1

    count = len(items)
    average = sum(weights) / count
    raw_score = clamp(50 + average * 20)
    diversity = min(20.0, len(source_weights) * 5.0)
    confidence = clamp(min(70.0, math.log10(count + 1) * 25.0) + diversity + 10.0)

    keywords = []
    for keyword in sorted(KEYWORD_WEIGHTS):
        metric = {"keyword": keyword, "count": keyword_counts[keyword]}
        if previous_counts is not None:
            metric["previousCount"] = previous_counts.get(keyword, 0)
        keywords.append(metric)

    sources = []
    for source, values in source_weights.items():
        source_average = sum(values) / len(values)
        sources.append(
            {
                "source": source,
                "score": round(clamp(50 + source_average * 20), 6),
                "contribution": round(len(values) / count * 100, 6),
                "count": len(values),
            }
        )
    sources.sort(key=lambda value: (-value["count"], value["source"]))

    return DailyAggregate(
        day=day,
        human_raw_score=raw_score,
        human_score=100 - raw_score,
        confidence=confidence,
        post_count=count,
        positive_ratio=positive / count * 100,
        neutral_ratio=neutral / count * 100,
        negative_ratio=negative / count * 100,
        keywords=keywords,
        sources=sources,
        hourly=[{"hour": hour, "count": value} for hour, value in enumerate(hours)],
    )


def aggregate_range(
    start: date, end: date, by_day: Dict[date, List[NewsItem]]
) -> List[DailyAggregate]:
    aggregates: List[DailyAggregate] = []
    previous_counts: Dict[str, int] | None = None
    missing: List[str] = []

    for day in dates_inclusive(start, end):
        items = by_day.get(day, [])
        if not items:
            missing.append(day.isoformat())
            continue
        aggregate = aggregate_day(day, items, previous_counts)
        aggregates.append(aggregate)
        previous_counts = {value["keyword"]: value["count"] for value in aggregate.keywords}

    if missing:
        raise RuntimeError(f"기사 표본이 없는 날짜: {', '.join(missing)}")
    return aggregates


def compact_json(value: object) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def write_csv(path: Path, aggregates: Sequence[DailyAggregate]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fields = [
        "date",
        "human_raw_score",
        "human_score",
        "confidence",
        "post_count",
        "positive_ratio",
        "neutral_ratio",
        "negative_ratio",
        "data_source",
        "keywords",
        "sources",
        "hourly",
    ]
    with path.open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields, lineterminator="\n")
        writer.writeheader()
        for value in aggregates:
            writer.writerow(
                {
                    "date": value.day.isoformat(),
                    "human_raw_score": f"{value.human_raw_score:.6f}",
                    "human_score": f"{value.human_score:.6f}",
                    "confidence": f"{value.confidence:.6f}",
                    "post_count": value.post_count,
                    "positive_ratio": f"{value.positive_ratio:.6f}",
                    "neutral_ratio": f"{value.neutral_ratio:.6f}",
                    "negative_ratio": f"{value.negative_ratio:.6f}",
                    "data_source": DATA_SOURCE,
                    "keywords": compact_json(value.keywords),
                    "sources": compact_json(value.sources),
                    "hourly": compact_json(value.hourly),
                }
            )


def upsert_database(database: Path, aggregates: Sequence[DailyAggregate]) -> None:
    imported_at = datetime.now(tz=timezone.utc).timestamp()
    sql = """
    INSERT INTO market_snapshots (
        day_key, timestamp, human_raw_score, human_score, confidence,
        fear_greed_score, fear_greed_status, kospi_open, kospi_high,
        kospi_low, kospi_close, post_count, positive_ratio, neutral_ratio,
        negative_ratio, data_source, imported_at, keyword_metrics,
        source_metrics, hourly_metrics, component_metrics
    ) VALUES (?, ?, ?, ?, ?, NULL, NULL, NULL, NULL, NULL, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(day_key) DO UPDATE SET
        timestamp=MAX(timestamp, excluded.timestamp),
        human_raw_score=excluded.human_raw_score,
        human_score=excluded.human_score,
        confidence=excluded.confidence,
        post_count=excluded.post_count,
        positive_ratio=excluded.positive_ratio,
        neutral_ratio=excluded.neutral_ratio,
        negative_ratio=excluded.negative_ratio,
        data_source=CASE
            WHEN market_snapshots.data_source = excluded.data_source THEN market_snapshots.data_source
            WHEN INSTR(market_snapshots.data_source, excluded.data_source) > 0 THEN market_snapshots.data_source
            WHEN market_snapshots.data_source = '' THEN excluded.data_source
            ELSE market_snapshots.data_source || ' · ' || excluded.data_source
        END,
        imported_at=excluded.imported_at,
        keyword_metrics=excluded.keyword_metrics,
        source_metrics=excluded.source_metrics,
        hourly_metrics=excluded.hourly_metrics
    """
    connection = sqlite3.connect(str(database), timeout=30)
    try:
        connection.execute("PRAGMA journal_mode=WAL")
        connection.execute("BEGIN IMMEDIATE")
        for value in aggregates:
            timestamp = datetime(
                value.day.year, value.day.month, value.day.day, tzinfo=SEOUL
            ).timestamp()
            connection.execute(
                sql,
                (
                    value.day.isoformat(),
                    timestamp,
                    value.human_raw_score,
                    value.human_score,
                    value.confidence,
                    value.post_count,
                    value.positive_ratio,
                    value.neutral_ratio,
                    value.negative_ratio,
                    DATA_SOURCE,
                    imported_at,
                    sqlite3.Binary(compact_json(value.keywords).encode("utf-8")),
                    sqlite3.Binary(compact_json(value.sources).encode("utf-8")),
                    sqlite3.Binary(compact_json(value.hourly).encode("utf-8")),
                    sqlite3.Binary(b"[]"),
                ),
            )
        connection.commit()
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


def backup_database(database: Path, backup: Path) -> None:
    backup.parent.mkdir(parents=True, exist_ok=True)
    source_connection = sqlite3.connect(str(database), timeout=30)
    backup_connection = sqlite3.connect(str(backup), timeout=30)
    try:
        source_connection.backup(backup_connection)
    finally:
        backup_connection.close()
        source_connection.close()


def parse_day(value: str) -> date:
    try:
        return date.fromisoformat(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError("날짜는 YYYY-MM-DD 형식이어야 합니다.") from error


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--start", required=True, type=parse_day)
    parser.add_argument("--end", required=True, type=parse_day)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--database", type=Path)
    parser.add_argument("--backup", type=Path)
    args = parser.parse_args()

    if args.start > args.end:
        parser.error("시작일은 종료일보다 늦을 수 없습니다.")
    if not 1 <= args.workers <= 8:
        parser.error("workers는 1~8이어야 합니다.")
    if args.backup and not args.database:
        parser.error("--backup은 --database와 함께 사용해야 합니다.")

    by_day = collect_items(args.start, args.end, args.workers)
    aggregates = aggregate_range(args.start, args.end, by_day)
    write_csv(args.output, aggregates)

    if args.database:
        if not args.database.exists():
            raise RuntimeError(f"앱 데이터베이스가 없습니다: {args.database}")
        if args.backup:
            backup_database(args.database, args.backup)
        upsert_database(args.database, aggregates)

    total_posts = sum(value.post_count for value in aggregates)
    scores = [value.human_score for value in aggregates]
    print(f"완료: {len(aggregates)}일, 기사 {total_posts}건")
    print(f"인간지표 범위 {min(scores):.2f}~{max(scores):.2f}, 평균 {sum(scores) / len(scores):.2f}")
    print(f"CSV: {args.output}")
    if args.database:
        print(f"앱 DB 반영: {args.database}")
    if args.backup:
        print(f"DB 백업: {args.backup}")


if __name__ == "__main__":
    main()
