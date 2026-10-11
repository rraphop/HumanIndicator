# 시장체온 빌드 규칙

- 배포용 앱과 DMG는 반드시 `scripts/build_dmg.sh`로만 만든다.
- 사용자가 새 빌드를 설치하거나 기존 앱을 대치해 달라고 하면 반드시 `scripts/build_dmg.sh --install`을 사용한다. Finder에서 기존 앱 위로 직접 덮어쓰지 않는다.
- 직접 `xcodebuild`로 만든 Debug/Release 산출물을 `/Applications`에 설치하거나 배포하지 않는다.
- 직접 `xcodebuild`로 만든 앱은 `HumanIndicatorBuild.app`, `HumanIndicatorBuild`, `com.personal.HumanIndicator.build` 신원을 유지한다. 운영용 이름과 번들 ID(`시장체온`, `com.personal.HumanIndicator`)는 포장 스크립트가 만드는 최종 사본에만 사용한다.
- 빌드 전후에 시장체온 설치 DMG를 추출하고, 임시 `.app`을 삭제하기 전에 Launch Services 등록을 해제한다.
- 설치할 때는 기존 `/Applications/시장체온.app`과 과거 `/Applications/HumanIndicator.app`을 먼저 Launch Services에서 등록 해제하고 교체한 뒤, 새 `/Applications/시장체온.app`을 정확히 한 번만 등록한다. 등록 뒤 `lsd`를 재시작하거나 다시 강제 등록하지 않는다.
- 기존 앱을 백업 경로로 이동한 뒤 이동된 파일 노드도 등록 해제한다. `/Applications/시장체온.app`과 `/Applications/HumanIndicator.app`이 모두 존재하지 않는 것을 확인한 상태에서만 `lsregister -gc`를 실행하고, 원래 경로 레코드가 0건이 된 뒤 새 앱을 넣는다.
- 중복 진단은 `mdfind` 결과만 보지 말고 `lsregister -dump`의 `bundle id: 시장체온` 블록을 확인한다. 같은 경로의 `launch-disabled`, `no-info.plist`, `unsupported-format` 레코드도 중복이다.
- 모든 Xcode 앱 구성은 `REGISTER_WITH_LAUNCH_SERVICES = NO`를 유지한다. 패키지 또는 DMG에서 Python을 실행할 때는 `-B`와 `PYTHONDONTWRITEBYTECODE=1`을 모두 적용한다.
- 작업 완료 전 다음을 검증한다: `/Applications/시장체온.app` 1개, 설치 DMG 마운트 0개, 운영 번들 ID 등록 1개, Spotlight `시장`의 응용 프로그램 결과 1개.
- 앱 이름이나 번들 ID를 임의로 변경하지 않으며, 재시동은 사용자가 명시적으로 지시한 경우에만 실행한다.
