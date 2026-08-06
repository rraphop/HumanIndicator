# KOSPI FGI v2.1 자동 수집 구현 보고서

작성 기준: 2026-08-05 KST

## 자료원별 추출 방법

| 자료원 | 항목 | 직접 추출 | 보조 경로 | 2026-08-04 실조회 |
|---|---|---|---|---|
| KRX 정보데이터시스템 | KOSPI, KOSPI200, VKOSPI, 종목 기본·시세·252일 이력, KOSPI200 옵션 거래대금, 국고채 종합 TR | `GenerateOTP` 후 CSV 다운로드를 우선하고 실패 시 `getJsonData.cmd` JSON POST | 직접 경로가 인증을 요구할 때만 로그인된 Playwright 프로필의 쿠키로 같은 OTP/CSV 요청. 로그인·CAPTCHA 자동화 없음 | CSV는 로그인 요구, JSON은 HTTP 400. 모든 KRX 값은 결측과 `collector_auth_required`로 기록 |
| ECOS | 국고채 3년, 회사채 AA- 3년, 회사채 BBB- 3년 | 과거값은 `StatisticSearch/817Y002/D` | 최신값 확인만 `OSUUA03R02` 구조화 일일지표 응답 | 3.740%, 4.441%, 10.253% 확정 |
| KOFIA | ECOS 미제공 항목의 선택적 금리 | 운영자가 공개 구조화 주소와 항목 매핑을 설정한 경우만 JSON | 없음 | 미설정. 빈값을 유지하도록 구현 |

KRX 내부 데이터셋과 상품 식별자는 `config/kospi_fgi_v2_1.json`에 분리했다. 응답 행 0개, 필수 열 누락, HTML/로그인 전환, CAPTCHA, 파일 형식 변경은 값을 만들지 않고 오류가 된다.

## 자동 실행과 장애 처리

- 시간대: `Asia/Seoul`
- 최초 실행: 거래일 18:10
- 실패 재시도: 18:30, 19:00
- 동일 날짜 최대 3회; 첫 성공 뒤 나머지 예약 실행은 `already_final`로 건너뜀
- 18:05 이전, 미확정 KOSPI 종가, 필수 자료 미갱신, 검증 실패이면 결과 CSV와 그래프에 `final`을 만들지 않음
- 원자료는 `date + field`로 upsert하며 기존 `final`은 결측·장중·오류 상태로 덮어쓰지 않음
- 실패 필드, 자료원, 직접 요청별 오류, 검증 결과는 일별 JSON과 JSONL 로그에 보존

LaunchAgent 템플릿은 배포 앱에 번들된다. 앱은 첫 실행 때 템플릿과 호출 주소를 검증한 뒤 사용자 LaunchAgent를 자동 등록하며, 자동 계산 토글을 끄면 즉시 해제한다. Playwright는 기본 비활성이며 사용자가 앱에서 로그인 프로필 사용을 선택한 경우에만 활성화된다.

배포 앱은 번들 안의 계산 프로그램을 직접 실행한다. 구버전의 샌드박스 컨테이너 데이터는 첫 실행 때 일반 Application Support로 복사하며 원본은 보존한다. 첫 실행 시 앱이 `markettemperature://calculate` URL을 18:10·18:30·19:00에 호출하는 사용자 LaunchAgent를 자동 등록하므로 수동·자동 계산 모두 별도 설치 명령이 필요하지 않다.

## API 입력 확인 및 후순위 원자료 API

기존 데이터 관리의 **집계 API**를 확인한 결과, `RemoteAPIClient`로 이미 계산된 일별 JSON을 내려받아 `DataImporter`로 저장하는 기능이었다. 이 경로는 KRX 원자료를 S1~S7에 전달하지 않는다.

별도의 `RemoteRawCollector`와 **v2.1 원자료 API (후순위)** 설정을 추가했다. 이 경로는 `date + field + value + status` 공통 원자료만 받고, 공개자료 수집 때와 동일한 `DailyFGIPipeline`과 `FGICalculator`를 사용한다. 따라서 API를 나중에 입력해도 산식은 바뀌지 않는다. 계산된 `fear_greed_score`만 반환하는 응답은 원자료가 아니므로 `collector_schema_changed`로 거부한다. 기본 모드는 계속 API 키 없는 공개 다운로드·내부 조회다.

## 주요 생성 파일과 함수

- `collectors/base.py`: `CollectorRecord`, `CollectionBatch`, `CollectorError`, 구조화 파서 공통 함수
- `collectors/krx_client.py`: `KRXDataClient.download_csv`, `fetch_json`, `fetch_rows`
- `collectors/krx_index_collector.py`: `KRXIndexCollector.collect`, `parse_rows`
- `collectors/krx_stock_collector.py`: 종목 필터, 252일 이력, 신고가·신저가·등락 집계
- `collectors/krx_derivatives_collector.py`: 모든 만기·행사가 풋/콜 거래대금 합계
- `collectors/krx_vkopsi_collector.py`, `collectors/bond_index_collector.py`
- `collectors/ecos_rate_collector.py`: 최신 일일지표와 과거 통계검색 분리
- `collectors/kofia_rate_collector.py`: 선택적 공개 JSON 수집기
- `collectors/playwright_fallback.py`: 로그인된 프로필을 쓰는 KRX CSV 폴백
- `collectors/remote_raw_collector.py`: 선택적 후순위 원자료 API 공통 레코드 파서
- `services/trading_calendar.py`: 거래일, 18:05 확정 제한, 예약 시각
- `services/raw_data_validator.py`: 날짜·상태·단위·전일·급변·계열 검증
- `services/percentile_calculator.py`, `services/fgi_calculator.py`: 평균순위 백분위, S1~S7, 동일가중, Decimal half-up
- `services/result_writer.py`: 원자료·결과 upsert, final 보호, 원자적 저장, 스냅샷·로그
- `services/chart_refresher.py`: final 전용 캐시 재생성, 최신 날짜 확인, 앱 SQLite 갱신
- `services/pipeline.py`: 수집→검증→계산→저장→그래프 오케스트레이션과 최대 3회 상태
- `scripts/run_kospi_fgi.py`: 일일 실행 진입점
- `HumanIndicator/Services/FGIAutomationService.swift`: 번들 계산 프로그램 실행과 결과 연결
- `automation/com.personal.kospi-fgi-v2-1.packaged.plist.template`: 앱이 자동 등록하는 세 차례 예약 실행
- `scripts/prepare_krx_playwright_profile.py`: 사용자가 직접 로그인하는 선택적 프로필 준비

앱 쪽 `KOSPIFearGreedEngine`도 결측 구성요소나 전일값으로 점수를 만들지 않도록 변경했다. 데이터 관리 화면에는 즉시 계산, 최근 5년 초기 구축, 강제 재계산, 자동 계산 토글, 대상일·실패 항목 표시를 추가했다. `SnapshotStore`는 외부 자동 작업이 앱 SQLite에 반영한 뒤 최대 30초 안에 다시 읽는다.

## 2026-08-04 재수집 및 계산

실수집은 두 차례 실행했다. ECOS 세 값은 두 번 모두 동일했다. KRX는 두 번 모두 인증 요구/HTTP 400으로 실패했으며 브라우저 프로필은 사용하지 않았다. 따라서 다음과 같이 처리했다.

- `data/kospi_fgi_v2_1_raw.csv`: ECOS 3개는 `final`, KRX 12개 필드는 값 없이 `collector_auth_required`
- `data/raw_snapshots/2026-08-04.json`: 원응답, 5개 KRX 수집기 실패, 13개 검증 이슈 저장
- S1~S7: 계산하지 않음
- 최종 지수: 생성하지 않음
- 기존 앱의 2026-08-04 `final` 값: 덮어쓰지 않음
- 그래프: 새 `final`이 없으므로 갱신하지 않음

`tests/fixtures/2026-08-04_observed_raw.json`에는 이 불완전 상태를 고정했다. 별도의 `synthetic_determinism_only` 픽스처는 계산기 결정성만 검증하며 실제 시장값으로 사용되지 않는다. 이 합성 회귀값은 S1 2.1031746032, S2 17.2222222222, S3 95.0, S4 89.4841269841, S5 88.9682539683, S6 0.0396825397, S7 59.9603174603, 최종 50.4로 두 실행에서 동일했다.

## 검증 결과

- Python: 40개 수집·검증·중복·final 보호·결측·결정성·그래프 테스트 통과
- macOS 앱: 47개 XCTest 통과
- 그래프 자동 갱신: 합성 완전 원자료로 final 전용 캐시 재생성과 최신 날짜 일치 검증 통과
- 실제 2026-08-04 그래프: KRX 필수 원자료가 없어 의도대로 미갱신

## 패키징 결과

- 생성물: `dist/시장체온-1.0-arm64-20260806-230821.dmg`
- SHA-256: `e0a2515589c19d137180df30d894cf951a9a798c0056090e37c536505c0479cb`
- `hdiutil verify`: 체크섬 정상
- 앱 번들 `codesign --verify --deep --strict`: 정상
- DMG 내부 수집기 `--self-check`: `kospi_fgi_v2_1` 정상
- DMG 내부 확인: `시장체온.app`과 Applications 바로가기만 노출. 앱 번들에 `run_kospi_fgi.py`, LaunchAgent 템플릿 포함
- 서명 방식: Apple Development 고정 서명, Apple 공증 없음
