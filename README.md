# 시장체온 (Market Temperature)

한국 주식시장의 온라인 군중 심리와 KOSPI 공포·탐욕 이력을 개인의 Mac에서만 집계·분석하는 네이티브 macOS 앱입니다. Swift, SwiftUI, Swift Charts, SQLite, URLSession으로 구성되며 macOS 14 이상을 대상으로 합니다. Electron과 WebView는 사용하지 않습니다.

KOSPI 공포·탐욕지수 산출식을 구현합니다. 7개 구성요소를 최근 5년 거래일의 평균순위 백분위로 바꾼 뒤 각각 `1/7` 동일가중합니다. 이미 계산된 외부 지수도 원본 값으로 가져올 수 있습니다.

## 실행

1. macOS 14 이상과 Xcode 15 이상을 설치합니다.
2. `HumanIndicator.xcodeproj`를 Xcode로 엽니다.
3. `HumanIndicator` 스킴과 `My Mac`을 선택해 실행합니다.

### DMG 만들기

스크립트는 `/Applications` 또는 `~/Downloads/Xcode-beta.app`의 Xcode를 자동으로 찾아 Release 빌드합니다. Xcode가 없으면 Apple Command Line Tools의 Swift 컴파일러로 대체 빌드합니다.

```sh
./scripts/build_dmg.sh
```

결과는 `dist/시장체온-1.0-arm64-YYYYMMDD-HHMMSS.dmg`입니다. 빌드 스크립트는 사용 가능한 `Developer ID Application` 또는 `Apple Development` 인증서로 앱을 고정 서명합니다. 인증서가 없으면 macOS가 빌드마다 다른 앱으로 등록하는 일을 막기 위해 빌드를 중단합니다. 특정 인증서를 사용하려면 `MARKET_TEMPERATURE_SIGNING_IDENTITY`에 인증서 이름이나 해시를 지정하세요. 다른 사람에게 배포하려면 `Developer ID Application` 인증서와 Apple 공증 절차가 필요합니다.

Xcode Debug 빌드는 배포 앱과 충돌하지 않도록 `HumanIndicator Debug` 이름과 `com.personal.HumanIndicator.debug` 번들 ID를 사용합니다. 배포용 Release 빌드만 `시장체온` 이름과 `com.personal.HumanIndicator` 번들 ID를 사용합니다.

DMG에서 `시장체온.app`을 Applications로 옮긴 뒤 앱을 한 번 실행합니다. 수동 **지수계산**은 번들된 계산 모듈을 앱이 직접 실행하고, 평일 18:10·18:30·19:00 예약도 첫 실행 때 앱이 자동으로 등록합니다. 별도 작업기나 `.command` 설치는 필요하지 않습니다. **데이터 관리 → 지수 자동 계산** 토글을 끄면 예약을 즉시 해제하고, 다시 켜면 재등록합니다.

앱 이름은 `시장체온`이며 두 곳에서 관리합니다.

- 화면 이름: `HumanIndicator/App/HumanIndicatorApp.swift`의 `AppIdentity.displayName`
- 번들 표시 이름: 프로젝트 Build Settings의 `INFOPLIST_KEY_CFBundleDisplayName`

## 데이터 가져오기

앱의 **데이터 관리 → 파일 선택…**에서 CSV, JSON, SQLite(`.sqlite`, `.sqlite3`, `.db`)를 선택합니다. 데이터는 사용자 Application Support의 `HumanIndicator/human_indicator.sqlite3`에 저장됩니다. 1.0 구버전의 샌드박스 컨테이너에 있던 기록은 첫 실행 때 새 위치로 복사하고 원본은 보존합니다.

### 웹 자동 집계

대시보드 또는 **데이터 관리 → 웹 자료 찾아 집계**를 누르면 별도 API 키 없이 다음 공개 자료를 읽어 최신 값을 계산합니다.

- 네이버 금융 공개 웹: KOSPI 일별 OHLC 이력, 52주 범위, 상승·하락 종목 수, 외국인 순매수
- FRED 공개 CSV: 미국 VIX 일별 값
- Google 뉴스 RSS: 최근 한국 증시 기사 제목의 긍정·중립·부정 표현

공개 웹 자동 집계는 시장 폭 25%, 20일 모멘텀 20%, 60일 추세 15%, 52주 가격 위치 15%, 미국 VIX 역점수 15%, 외국인 순매수 10%의 참고 추정치를 만듭니다. 인간지표는 기사 제목을 메모리에서만 분석하며 원문과 작성자 정보는 저장하지 않습니다.

공개 웹만으로는 산출에 필요한 유효 KOSPI 종목별 52주 고·저가, KOSPI200 전체 옵션 거래대금, 국고채 총수익지수, 회사채 등급별 금리를 모두 얻을 수 없습니다. 따라서 이 값은 화면에서 **잠정 참고 추정치**로 표시하며 정식 산출값으로 취급하지 않습니다. 이 기능은 개인·비상업 분석용이며 로그인, CAPTCHA, 브라우저 검증 또는 접근 제한을 우회하지 않습니다.

GPT/외부 원본 또는 산출 원자료로 계산한 값이 있으면 해당 확정값을 우선 표시합니다. 더 최근 날짜의 웹 참고 추정치가 있어도 확정값을 덮어쓰지 않으며, 상세 화면의 별도 참고 영역에만 표시합니다.

### KOSPI FGI v2.1 정식 원자료 자동 수집

`scripts/run_kospi_fgi.py`는 자료원별 모듈을 통해 KRX·ECOS 정식 원자료를 수집하고, 검증을 모두 통과한 날만 `data/kospi_fgi_v2_1_results.csv`에 `final` 결과를 기록합니다. KRX는 CSV 다운로드 요청을 먼저 사용하고 내부 JSON POST 조회로 폴백합니다. 두 직접 경로가 로그인 상태를 요구할 때만, 운영자가 `--enable-playwright`와 로그인된 전용 프로필을 명시한 경우에 한해 그 브라우저 세션의 쿠키로 동일한 공식 CSV 요청을 다시 시도합니다. DOM 선택자에 의존하지 않으며 로그인 입력, CAPTCHA 해결, 접근 제한 우회는 하지 않습니다.

템플릿 형태의 원자료 CSV를 자동 계산 저장소에도 누적하려면 `scripts/run_kospi_fgi.py --import-wide-csv <CSV 경로> --data-dir <데이터 폴더>`를 사용합니다. 이 명령은 원자료를 `date + field` 형식으로 변환하며, 빈 값은 결측 상태 그대로 보존합니다.

자료원 우선순위는 다음과 같습니다.

1. 기본값은 API 키 없이 KRX 공개 다운로드·내부 조회와 ECOS 구조화 응답으로 수집합니다.
2. 나중에 **v2.1 원자료 API (후순위)**를 켜고 주소를 입력하면 수집기만 `RemoteRawCollector`로 바뀝니다. API는 `date`, `field`, `value`, `status` 원자료를 반환해야 하며 S1~S7, 5년 평균순위 백분위, 동일가중 계산식은 그대로입니다. 이미 계산된 `fear_greed_score`만 반환하면 거부합니다.
3. 기존 **집계 API**는 이미 계산된 점수를 가져오는 별도 기능입니다. 원자료 API나 S1~S7 계산 입력으로 사용되지 않습니다.

현재 KRX가 로그인 세션을 요구하는 경우에는 Playwright를 설치한 뒤 `scripts/prepare_krx_playwright_profile.py`를 한 번 실행합니다. 열린 창에서 로그인은 사용자가 직접 수행하며, 앱에서 **로그인된 KRX Playwright 프로필 허용**을 켜면 수동·자동 계산에 같은 설정을 사용합니다. 자격증명은 프로그램이 입력하거나 저장하지 않고 KRX 전용 브라우저 프로필만 재사용합니다.

#### KRX Open API 인증키

**데이터 관리 → KRX Open API**에서 KRX Data Marketplace에서 발급받은 인증키를 저장할 수 있습니다. 키는 macOS Keychain에 별도 계정으로 보관되며, 계산할 때 자식 프로세스 환경으로만 전달되어 KRX 요청의 `AUTH_KEY` 헤더에 사용됩니다. 파일·로그·명령행에는 기록하지 않습니다. 기존 Bearer 토큰과는 다른 자격증명입니다.

지수 산출에는 KOSPI 시리즈 일별시세, 유가증권 일별매매정보, 유가증권 종목기본정보, 옵션 일별매매정보, 파생상품지수 시세정보, 채권지수 시세정보의 개별 활용신청 승인이 필요합니다. KRX Open API는 당일자가 아닌 최근 완료 거래일 자료를 제공하므로, 인증키를 사용한 계산은 자동으로 전 거래일을 대상으로 합니다. 예약 실행도 앱을 통해 Keychain의 인증키를 읽으므로 키를 LaunchAgent 파일에 저장하지 않습니다.

ECOS는 최신 일일지표의 구조화 응답과 과거 `StatisticSearch` 일별 시계열을 분리해 사용합니다. 공개 API의 `sample` 키는 제한된 단일 날짜 점검용이며 지속 운영에는 한국은행에서 무료로 발급받은 키를 `ECOS_API_KEY` 환경변수로 설정합니다. 구조화 주소가 확인되지 않은 KOFIA 항목은 빈값과 실패 상태로 남깁니다.

자동 실행은 `Asia/Seoul` 기준 거래일 18:10이며 실패한 날만 18:30, 19:00에 재시도합니다. 동일 날짜는 최대 3회이고 첫 성공 뒤의 예약 실행은 자동으로 건너뜁니다. 배포 앱은 첫 실행 때 번들된 LaunchAgent 템플릿을 검증하고 사용자 예약을 자동 등록합니다. 새 버전의 예약 정보가 달라지면 앱 실행 시 자동 갱신합니다.

작업은 KOSPI 종가 확정, 같은 날짜의 필수 자료, 전 거래일 연결, 종목 수 급변, 옵션 거래대금 분모, VKOSPI 날짜, 금리 단위, 채권 지수 계열을 검사합니다. 하나라도 실패하면 당일 `final`을 만들지 않으며 결측에 전일값·50점·보간값을 넣지 않습니다. 기존 `final` 원자료는 결측 또는 장중 상태로 덮어쓰지 않습니다. 원자료는 `date + field` 키로 `data/kospi_fgi_v2_1_raw.csv`에 갱신되고, 원응답·실패·검증 내역은 `data/raw_snapshots/YYYY-MM-DD.json`에 보관됩니다.

최근 5년 초기 구축 중 KRX 종목 일별 응답은 `KOSPIFGI/krx-open-api-cache`에 인증키 없이 gzip으로 저장합니다. 연결이 끊기면 다음 초기 구축 실행에서 이미 받은 날짜를 재사용하며, 일일 자동 실행의 3회 제한과 별개로 초기 구축은 완료될 때까지 다시 이어갈 수 있습니다. 종목별 252일 배열은 결과 CSV에 중복 저장하지 않고 신고가·신저가·상승·하락 등 산출에 필요한 일별 집계만 보존합니다.

초기 구축은 KRX KOSPI 응답으로 실제 거래일 1,432개(보수적 수집 목표)를 먼저 확인하므로 주말뿐 아니라 과거 임시공휴일·휴장일도 제외합니다. 첫 준비일은 전일 비교 없이 완전한 원자료 여부만 검사하고, 나머지 준비일은 전 거래일 연결까지 검증해 `raw_final`로 저장합니다. 준비기간 중에는 지수 계산을 반복하지 않으며 전체 원자료가 모인 마지막 대상일에서 한 번만 S1~S7과 최종 지수를 계산합니다.

앱의 수동 계산 버튼과 예약 호출은 둘 다 번들 안의 같은 계산 프로그램을 실행합니다. 따라서 별도 자동 계산 커맨드가 필요하지 않고, KRX 인증키와 선택한 후순위 원자료 API 설정도 동일하게 사용합니다.

### 집계 CSV

필수 열은 `date`/`timestamp` 중 하나와 지표 열 하나 이상입니다. 예시는 [`Examples/aggregated_template.csv`](Examples/aggregated_template.csv)에 있습니다.

기존 GPT 채팅에서 계산한 KOSPI 공포·탐욕 이력을 옮길 때는 [`Examples/kospi_fear_greed_gpt_template.csv`](Examples/kospi_fear_greed_gpt_template.csv)와 [`GPT_DATA_CONVERSION_PROMPT.md`](GPT_DATA_CONVERSION_PROMPT.md)를 사용하세요. 프롬프트는 기존 값을 재계산하지 않고 앱용 CSV로 정리하도록 설계되어 있습니다.

| 열 | 의미 | 범위 |
|---|---|---|
| `date` 또는 `timestamp` | 기준 시각 | ISO 8601, `yyyy-MM-dd`, `yyyy-MM-dd HH:mm:ss` |
| `human_raw_score` | 군중 심리 원점수 | 0~100 |
| `human_score` | 이미 계산된 최종 인간 역지표 | 0~100 |
| `confidence` | 분석 신뢰도 | 0~100 |
| `fear_greed_score` | 원본 KOSPI 공포·탐욕 값 | 0~100 |
| `kospi_open`, `kospi_high`, `kospi_low`, `kospi_close` | 해당 거래일 KOSPI 시가·고가·저가·종가. 네 값이 있으면 우측 가격축의 캔들로 표시 | 양수 |
| `post_count` | 분석 게시물 수 | 정수 |
| `positive_ratio`, `neutral_ratio`, `negative_ratio` | 감정 비율 | 0~100 또는 0~1 |
| `data_source` | 원본 출처 설명 | 문자열 |
| `status` 또는 `fear_greed_status` | 산출 상태 | `final`, `provisional_intraday`, `provisional_missing_data`, `carried_forward` |
| `calculated_at`, `data_cutoff_at` | 계산 시각과 원자료 기준 시각 | ISO 8601 |

한국어 열 이름(`날짜`, `공포탐욕지수`, `코스피`, `게시물수`, `긍정비율` 등)과 일부 일반 별칭도 인식합니다. 같은 날짜를 다시 가져오면 새 레코드를 중복 생성하지 않고, 파일에 들어 있는 필드만 기존 일별 레코드에 병합합니다.

### 원자료로 직접 산출

[`Examples/kospi_fgi_v2_1_raw_template.csv`](Examples/kospi_fgi_v2_1_raw_template.csv)의 열로 거래일별 원자료를 가져오면 앱 전용 SQLite의 `kospi_fgi_raw_inputs`에 날짜별로 누적·병합한 뒤 전체 이력으로 `fear_greed_score`, S1~S7 구성요소와 확정·잠정 상태를 다시 계산합니다. 여러 파일로 나누어 가져와도 기존 원자료와 이어집니다. 정확한 5년 롤링 백분위에는 대상일로부터 5년 전까지의 실제 거래일과 그 이전 S1 준비 이력 124거래일이 필요합니다. 1,432일은 보수적인 초기 수집 목표이며 백분위의 고정 분모가 아닙니다. 이력이나 옵션 거래대금이 부족하면 가져오기 결과에 부족한 일수와 결측 일수가 표시되고, 확정 그래프에는 반영하지 않습니다.

| 열 | 산출식 사용처 |
|---|---|
| `kospi_close` | S1 125일 이동평균 모멘텀, S6 20일 수익률 |
| `new_high_count`, `new_low_count`, `eligible_kospi_count` | S2 종가 기준 52주 신고가·신저가 강도 |
| `advances`, `declines` | S3 보합 제외 시장 폭 |
| `put_option_value`, `call_option_value` | S4 KOSPI200 풋·콜 거래대금 및 PCR5 |
| `vkospi` | S5 VKOSPI/50일 이동평균 |
| `ktb_total_return_index` | S6 국고채 종합 총수익지수 20일 수익률 |
| `government_bond_3y_yield`, `corporate_aa_3y_yield`, `corporate_bbb_3y_yield` | S7 신용 스프레드 |
| 각 `*_yield_unit` | `percent`, `percentage_point`, `basis_point`. 가져올 때 모두 `percent`로 환산해 저장하며, S7은 환산된 값으로 계산합니다. 열을 비우면 `percent`로 봅니다. 그 밖의 값은 가져오기를 거부합니다 |
| `is_intraday` | 장중 산출값을 잠정치로 표시 |
| `data_cutoff_at` | 해당 원자료의 마감 기준 시각 |

S2의 종목 수는 보통주만을 대상으로 하며 우선주·SPAC·ETF·ETN·리츠·관리/거래정지 종목 등 산출 제외 대상을 자료 준비 단계에서 걸러야 합니다.

### JSON

최상위 배열 또는 `{ "records": [...] }`, `{ "data": [...] }`를 받습니다. camelCase와 CSV 스타일 snake_case를 모두 인식합니다. 공포·탐욕의 세부 구성요소가 있다면 아래처럼 함께 넣을 수 있습니다. 전체 예시는 [`Examples/aggregated_template.json`](Examples/aggregated_template.json)에 있습니다.

```json
{
  "timestamp": "2026-08-01T15:30:00+09:00",
  "fearGreedScore": 76,
  "components": [
    { "name": "변동성", "score": 70, "weight": 0.25 }
  ]
}
```

### SQLite

모든 사용자 테이블을 읽기 전용으로 조사하고, 날짜 열과 인식 가능한 지표 열 또는 게시물 본문 열이 함께 있는 테이블만 가져옵니다. 열 이름은 CSV와 같습니다. 앱이 기존 DB를 수정하지 않습니다.

### 게시물 파일

`timestamp`, `source`, `content` 열이 있는 CSV/JSON도 받을 수 있습니다. 예시는 [`Examples/posts_template.csv`](Examples/posts_template.csv)에 있습니다. `content`는 가져오기 중 메모리에서만 처리하고 로컬 SQLite에는 다음 일별 집계만 저장합니다.

- 표본 수, 긍정·중립·부정 비율
- `매수`, `상한가`, `존버`, `손절`, `폭락`, `망했다` 등 표현 빈도
- 시간대별 게시물 수
- 출처별 점수와 기여도

`nickname`, `author`, `작성자` 열이 있어도 저장하지 않습니다. 앱 화면과 내보내기에도 게시물 원문·닉네임이 포함되지 않습니다.

## 집계 API

데이터 관리에서 사용자가 소유하거나 이용 권한이 있는 HTTPS JSON API를 연결할 수 있습니다. 앱은 `URLSession`으로 `GET` 요청을 보내며 위 JSON 스키마를 기대합니다. Bearer 토큰은 macOS Keychain에만 저장합니다. `localhost`와 `127.0.0.1`은 로컬 개발을 위해 HTTP를 허용합니다.

이 **집계 API**는 이미 계산된 일별 점수를 가져오는 기존 기능입니다. KRX 원자료 기반 v2.1 계산을 원하면 별도의 **v2.1 원자료 API (후순위)** 입력란을 사용해야 하며, 그 경우에도 계산식은 앱 내부 S1~S7 산식을 그대로 사용합니다.

앱은 웹사이트 로그인, CAPTCHA, 로봇 차단이나 접근 제한을 우회하는 수집기를 포함하지 않습니다. API/사이트의 이용약관과 호출 제한을 준수해야 합니다.

## 계산 규칙

산출 원자료가 포함된 파일은 다음 규칙으로 KOSPI 공포·탐욕지수를 계산합니다.

1. S1 시장 모멘텀, S2 주가 강세, S3 시장 폭, S6 안전자산 수요는 탐욕형 백분위를 사용합니다.
2. S4 풋·콜 옵션 심리, S5 시장 변동성, S7 신용위험 선호는 `100 - 백분위`로 역산합니다.
3. 백분위는 대상일에서 달력상 5년 전부터 당일까지의 실제 거래일에서 동률 평균순위를 사용해 `(평균순위 - 0.5) / N × 100`으로 계산합니다.
4. 최종 지수는 S1~S7 점수의 단순평균이며, 중간값을 반올림하지 않고 최종 표시값만 Decimal half-up으로 소수 첫째 자리에서 반올림합니다.
5. 결측 구성요소는 v2.1 12항을 따릅니다. 1개 결측은 그 구성요소만 전 거래일 점수를 유지한 채 당일 지수를 정상 산출하고, 2개 결측이거나 결측이 S1·S3이면 `provisional_close`로 표시합니다. 3개 이상 결측이면 신규 산출하지 않고 전 거래일 지수를 `carried_forward`로 유지하며, S1·S3·S5 중 2개 이상이 결측인 경우에도 신규 산출 없이 전 거래일 지수를 유지합니다. 이 규칙은 장중에도 적용하며, 전 거래일 결과가 없으면 산출을 중단합니다.
6. 결측을 50점·0점·보간값으로 채우거나, 확보된 구성요소만 평균해 분모를 7에서 바꾸지 않습니다. 승계한 구성요소는 출처 날짜와 함께 기록합니다.
7. v2.1 8항에 따라 옵션 만기일(위클리 월·목요일(각 상품 도입 이후)·월물 둘째 목요일, 휴장 시 직전 거래일)의 PCR이 직전 20거래일 평균에서 3표준편차 이상 벗어나면 전후 거래일 PCR의 평균으로 대체합니다. 익일값이 없으면 직전 거래일 값을 쓰고 그날은 잠정치가 됩니다. 만기일이 아닌 날의 등락은 보정하지 않습니다.
8. v2.1 9항에 따라 VKOSPI가 결측인 날만 KOSPI200 20거래일 실현변동성으로 대체할 수 있으며, 그날은 잠정치로 표시합니다. 12항에 따라 국고채 총수익지수 결측은 전 거래일 값으로 **1회에 한해** 잇고 연속 결측은 잇지 않습니다. 풋·콜 거래대금을 거래량으로 대체하지 않습니다.
9. 시간대는 `Asia/Seoul`로 고정하고 당일 정규장 자료는 18:05 KST 이전에 `final`이 될 수 없습니다. 주말은 신규 지수를 만들지 않습니다.
10. 기본 지수 그래프와 현재값은 `status == final`인 실제 거래일만 표시합니다.
11. S7의 금리와 스프레드는 연 %p 기준이며 0.001%p까지 유지합니다(1%p = 100bp). 내부 원지표와 감사 기록은 %p로 통일하며, bp 입력은 가져올 때 변환합니다.

산출 원자료가 없는 `fear_greed_score`는 외부에서 이미 계산된 원본 값으로 보존합니다. 게시물 원문 파일에는 다음 인간지표 계산을 적용합니다.

1. 핵심 표현 가중치를 게시물별 `-2.5...2.5`로 제한합니다.
2. 인간 심리 원점수 = `50 + 게시물 평균 가중치 × 20`(0~100 제한)
3. 최종 인간 역지표 = `100 - 인간 심리 원점수`
4. 종합 시장 점수 = `최종 인간 역지표 60% + (100 - 공포·탐욕) 40%`; 한 지표만 있으면 그 값을 사용합니다.

신호 구간은 `0..<20 강력 매도`, `20..<40 매도`, `40..<60 중립`, `60..<80 매수`, `80...100 강력 매수`입니다. 공포·탐욕 구간은 `0~25 극도의 공포`, `26~44 공포`, `45~55 중립`, `56~75 탐욕`, `76~100 극도의 탐욕`이며 **0은 극도의 공포, 100은 극도의 탐욕**입니다.

1·5·20거래일 적중률은 신호가 매수면 이후 KOSPI 종가 상승, 매도면 하락을 적중으로 봅니다. 중립은 수익률 절댓값 0.3% 이내를 적중으로 봅니다. KOSPI 종가가 함께 들어 있는 날짜만 표본으로 사용합니다. `데이터 지연`은 마지막 기준 시각이 36시간을 넘었을 때 표시합니다.

인간지표 및 공포·탐욕 상세 시계열에서 심리지표는 좌측 0~100 축, KOSPI는 우측 실제 가격 축을 사용합니다. KOSPI를 0~100으로 정규화하지 않습니다. 시가·고가·저가·종가가 모두 있으면 상승봉은 빨강, 하락봉은 파랑 캔들로 표시합니다. 종가만 있는 기존 행은 KOSPI 차트에서 점으로 대체하지 않으며, 웹 자동 집계를 다시 실행하면 최근 60거래일의 OHLC가 같은 날짜에 보강됩니다.

## 내보내기와 개인정보

KOSPI 공포·탐욕 화면에서 전체 집계를 CSV 또는 JSON으로 내보낼 수 있습니다. 내보내기에는 일별 점수, 산출 상태, S1~S7 구성요소와 집계 메타데이터가 포함되며 원문과 닉네임은 포함되지 않습니다. 이 앱은 개인 분석 도구이며 투자 권유나 자동매매 기능이 아닙니다.

## 프로젝트 구조

```text
HumanIndicator/
  App/           앱 진입점과 변경 가능한 표시 이름
  Models/        일별 집계 모델·신호 구간
  Services/      SQLite 저장, 가져오기, 로컬 분석, API, Keychain, 내보내기, 계산
  ViewModels/    파일/API 반영 상태와 SQLite upsert
  Views/         대시보드, 인간지표, 공포·탐욕, 데이터 관리
HumanIndicatorTests/
Examples/        가져오기 템플릿
collectors/      KRX·ECOS·KOFIA 자료원별 수집기
services/        거래일·검증·백분위·계산·저장·그래프 갱신
automation/      18:10·18:30·19:00 KST LaunchAgent 템플릿
tests/           파서·보호 규칙·결정성·그래프 회귀 테스트
```

산식 정합성 수정과 수치 규약은 [v2.1 산식 준수 보고서](docs/kospi_fgi_v2_1_conformance.md)를 참고하세요.

Python 수집기의 원자료 CSV에는 `ktb_total_return_index_series_id`로 실제 국고채 총수익지수 시리즈 식별자를 넣어야 합니다. 검증기는 서로 다른 채권 시리즈가 섞이지 않는지 확인합니다. `kospi200_close`는 VKOSPI 결측 시 실현변동성 대체를 위한 선택 열입니다.
