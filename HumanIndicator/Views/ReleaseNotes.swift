import SwiftUI

/// 한 번의 배포에서 바뀐 내용.
struct ReleaseNote: Identifiable {
    enum Kind: String {
        case major = "메이저"
        case minor = "기능"
        case patch = "버그 수정"

        var color: Color {
            switch self {
            case .major: .purple
            case .minor: .teal
            case .patch: .orange
            }
        }
    }

    let version: String
    let date: String
    let kind: Kind
    let summary: String
    let details: [String]

    var id: String { version }
}

/// 버전 규칙과 지금까지의 변경 내역.
///
/// 앱 버전은 `Packaging/Info.plist` 한 곳에서만 정의하며, 여기 첫 항목의
/// 버전과 일치해야 한다.
enum ReleaseHistory {
    static let scheme: [(position: String, meaning: String, example: String)] = [
        ("첫째 자리", "메이저 — 큰 기능이 새로 들어가거나 산식·저장 형식이 근본적으로 바뀔 때", "1.x.x → 2.0.0"),
        ("둘째 자리", "기능 — 기존 기능에 추가·변화·수정이 있을 때", "1.4.0 → 1.5.0"),
        ("셋째 자리", "버그 수정 — 기능은 그대로 두고 잘못된 동작만 고칠 때", "1.5.0 → 1.5.1"),
    ]

    static let notes: [ReleaseNote] = [
        ReleaseNote(
            version: "1.5.0",
            date: "2026-08-10",
            kind: .minor,
            summary: "인간지표에서 날짜를 골라 그날의 감정·시간대·표현·출처를 봅니다",
            details: [
                "인간지표 그래프에서 날짜를 클릭하면 그날의 감정 비율과 시간대별 게시물 수가 표시됩니다.",
                "상세 탭 우측 상단에 날짜 입력칸을 두어, 특정 날짜의 주요 표현 변화와 출처별 점수·기여도를 조회합니다.",
                "하루가 지난 값은 더 바뀌지 않으므로 한 번만 해석해 두고 재사용합니다. 마우스를 움직여도 다시 계산하지 않습니다.",
                "데이터 관리에 이 업데이트 내역 화면을 추가했습니다.",
                "인간지표는 과거 소급이 불가능합니다. 뉴스 피드에 아카이브가 없어, 오늘부터 쌓이는 자료에만 적용됩니다.",
            ]
        ),
        ReleaseNote(
            version: "1.4.0",
            date: "2026-08-10",
            kind: .minor,
            summary: "수집한 전 기간을 그래프에 표시하고, 차트를 다시 만들었습니다",
            details: [
                "공포·탐욕 지수와 KOSPI를 수집한 전 기간에 대해 표시합니다.",
                "KOSPI 캔들을 2,685거래일치 복구했습니다. 이미 받아둔 응답에서 읽어 추가 요청은 없었습니다.",
                "그래프 오른쪽에 여백을 두어 최신 값이 가장자리에 붙지 않습니다.",
                "그래프에서 날짜를 클릭하면 그날의 S1~S7 구성요소가 표시됩니다.",
                "모든 그래프에서 트랙패드 두 손가락 좌우 스크롤이 됩니다.",
                "확정된 과거 값을 매번 다시 계산하지 않도록 바꿔 버벅임을 없앴습니다.",
            ]
        ),
        ReleaseNote(
            version: "1.3.0",
            date: "2026-08-10",
            kind: .minor,
            summary: "증권사 보조 자료원을 붙였습니다",
            details: [
                "토스증권 Open API로 당일 KOSPI·종목 집계를 보조 수집합니다.",
                "증권사 선택 드롭다운을 추가했습니다. 나머지 9개사는 API 공개 시 붙일 자리로 표시했습니다.",
                "증권사 값은 확정치가 아니라 잠정치로만 쓰이며, KRX 확정값이 나오면 교체됩니다.",
                "증권사로는 S1·S2·S3만 채울 수 있습니다. 옵션·VKOSPI·국고채 지수는 제공되지 않습니다.",
            ]
        ),
        ReleaseNote(
            version: "1.2.0",
            date: "2026-08-09",
            kind: .minor,
            summary: "잠정치를 장중·장 종료 후·확정 세 단계로 나눴습니다",
            details: [
                "장중 잠정치, 장 종료 후 잠정치, 확정치를 나란히 표시합니다.",
                "세 단계 모두 같은 v2.1 산식이며 당일 원자료의 확정 수준만 다릅니다.",
                "장중 계산은 현재가를 쓰되 확정치가 될 수 없습니다.",
            ]
        ),
        ReleaseNote(
            version: "1.1.0",
            date: "2026-08-09",
            kind: .minor,
            summary: "v2.1 사양서에서 빠져 있던 규칙을 구현했습니다",
            details: [
                "8항 옵션 만기 보정: 만기일 풋·콜 비율이 3표준편차를 넘으면 전후 거래일 평균으로 대체합니다.",
                "9항 VKOSPI 백업: 결측일에 KOSPI200 20일 실현변동성을 쓸 수 있습니다.",
                "12항 결측 정책: 1개 결측은 정상 산출, 2개는 잠정, 3개 이상은 전 거래일 지수를 유지합니다.",
                "국고채 총수익지수 결측은 전 거래일 값으로 1회만 잇습니다.",
                "이상치 하나가 이후 모든 거래일 계산을 막던 문제를 해소했습니다.",
            ]
        ),
        ReleaseNote(
            version: "1.0.0",
            date: "2026-08-06",
            kind: .major,
            summary: "최초 배포",
            details: [
                "인간지표와 KOSPI 공포·탐욕지수(v2.1)를 함께 보는 개인용 앱입니다.",
            ]
        ),
    ]
}
