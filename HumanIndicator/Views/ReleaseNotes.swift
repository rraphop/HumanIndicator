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

/// 지금까지의 변경 내역.
///
/// 앱 버전은 `Packaging/Info.plist` 한 곳에서만 정의하며, 여기 첫 항목의
/// 버전과 일치해야 한다.
///
/// 자리 올림 규칙은 이 주석에만 둔다. 화면에 내보내지 않는다.
/// - 첫째 자리: 큰 기능이 새로 들어가거나 산식·저장 형식이 근본적으로 바뀔 때.
/// - 둘째 자리: 기존 기능에 추가·변화·수정이 있을 때.
/// - 셋째 자리: 기능은 그대로 두고 잘못된 동작만 고칠 때.
enum ReleaseHistory {
    static let notes: [ReleaseNote] = [
        ReleaseNote(
            version: "1.5.2",
            date: "2026-08-10",
            kind: .patch,
            summary: "장중·장 종료 후 잠정치가 실제로 나오게 고쳤습니다",
            details: [
                "1.2.0에 만들어 둔 잠정치 두 단계가 한 번도 산출되지 않고 있었습니다. 막고 있던 원인을 모두 걷어냈습니다.",
                "장중에는 증권사 현재가로 S1·S2·S3를 갱신하고 나머지 넷은 전 거래일 점수를 잇습니다. 거래소가 장중에 공개하지 않는 항목이라 결측이 정상입니다.",
                "종목 모집단과 52주 고저 기준선은 이미 받아 둔 KRX 자료에서 만듭니다. 증권사에는 오늘 값만 물어, 800종목을 몇 초에 집계합니다.",
                "국채 3년 수익률을 증권사에서도 받습니다. ECOS가 당일치를 아직 올리지 않았을 때 쓰입니다.",
                "장 종료 후에는 KRX가 아직 공개하지 않은 값만 증권사 종가로 메웁니다. 아무도 메우지 못한 항목이 있으면 그날은 그대로 보류됩니다.",
                "잠정치는 확정치를 대체하지 않습니다. 대시보드에 단계 이름과 함께 따로 표시되고, 확정치가 나오면 교체됩니다.",
                "자료원이 거절 사유를 보내오면 그대로 보여 줍니다. 예전에는 미리 적어 둔 문구가 실제 사유를 덮었습니다.",
                "종합 대시보드의 30일 추이 그래프가 마우스를 움직일 때마다 전 기간을 다시 정렬하던 문제를 고쳤습니다.",
                "업데이트 내역을 데이터 관리에서 분리해 메뉴 항목으로 옮겼습니다.",
            ]
        ),
        ReleaseNote(
            version: "1.5.1",
            date: "2026-08-10",
            kind: .patch,
            summary: "인간지표 상세의 날짜 조회를 쓰기 쉽게 고쳤습니다",
            details: [
                "하이픈 없이 20260807처럼 입력해도 조회됩니다. 점·슬래시로 구분해도 같습니다.",
                "달력 아이콘을 눌러 날짜를 직접 고를 수 있습니다. 자료가 있는 기간만 선택됩니다.",
                "‘최신으로’ 버튼을 항상 표시합니다. 과거 날짜를 보고 있을 때만 눌립니다.",
                "자료가 없는 날짜를 넣으면 조용히 넘어가지 않고 이유를 알립니다.",
                "조회 가능한 자료 기간을 입력칸 옆에 표시합니다.",
            ]
        ),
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

/// 업데이트 내역 화면.
///
/// 데이터 관리 화면 맨 아래에 딸려 있던 것을 메뉴의 독립 항목으로 옮겼다.
/// 자료를 다루는 화면과 읽을거리는 성격이 달라, 설정을 만지러 들어간 사람이
/// 긴 변경 내역을 지나쳐 스크롤할 이유가 없다.
struct ReleaseNotesView: View {
    private var installedVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("업데이트 내역").font(.largeTitle.bold())
                    Text("현재 설치된 버전 \(installedVersion)").foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 12) {
                    ForEach(ReleaseHistory.notes) { note in
                        noteCard(note)
                    }
                }
            }
            .padding(24)
        }
        .navigationTitle("업데이트 내역")
    }

    private func noteCard(_ note: ReleaseNote) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(note.version)
                    .font(.subheadline.weight(.bold).monospacedDigit())
                Text(note.kind.rawValue)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(note.kind.color.opacity(0.15), in: Capsule())
                    .foregroundStyle(note.kind.color)
                if note.version == installedVersion {
                    Label("설치됨", systemImage: "checkmark.circle.fill")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.green)
                }
                Spacer()
                Text(note.date).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            Text(note.summary).font(.callout.weight(.medium))
            ForEach(Array(note.details.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 6) {
                    Text("·").foregroundStyle(.secondary)
                    Text(line).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
