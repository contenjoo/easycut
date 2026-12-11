# 영상 생성 프로세스 회귀 검사

macOS와 Python 3이 필요합니다. 프로젝트 루트에서 실행합니다. 실제 `GenerationProcess.swift`를 최소 의존성 stub과 함께 컴파일하며 renderer·Claude 계정·앱 실행은 필요하지 않습니다.

```sh
xcrun swiftc -module-cache-path /private/tmp/easycut-generation-test-modules Sources/EasyCut/AI/GenerationProcess.swift Tests/VideoGeneration/GenerationProcessRegression.swift -o /private/tmp/easycut-generation-process-tests
/private/tmp/easycut-generation-process-tests /private/tmp
```

첫 번째 인자는 임시 작업 폴더의 상위 경로이며 생략할 수 있습니다. 실행마다 고유 하위 폴더를 만들고 정리합니다. Python 경로를 지정하려면 `EASYCUT_TEST_PYTHON=/path/to/python3` 환경변수를 사용합니다.

1MB stdin·1.5MB stdout·8MB stderr 동시 처리, 재사용, stdout 2MB 제한, 오류 진단, 타임아웃, 실행 전 취소를 확인합니다. `cancel()`과 `Task.cancel()`은 SIGTERM을 무시하는 손자 프로세스와 부모가 먼저 종료된 경우에도 전체 그룹을 종료해야 합니다. 고유 heartbeat 파일로 생존 여부를 확인하며, 회귀 시 정리는 이 검사가 생성한 정확한 자식 PID에만 적용합니다. 성공 시 마지막 줄은 `FAILURES 0`입니다.

## macOS 앱에서 렌더러 검사

EasyCut의 영상 생성 도구가 설치된 Mac에서 다음 명령을 실행합니다. 앱과 같은 렌더러에 2초짜리 기술 검증 장면을 넣습니다. AI 계정이나 API 키는 필요하지 않습니다.

검사 폴더는 아래와 같이 시스템 임시 폴더에 만듭니다. 셀프테스트에서는 내장 브라우저까지 이 폴더에 풉니다. macOS에서 바탕화면 아래에 브라우저를 풀었을 때 Canvas 캡처가 시간 초과된 사례가 있습니다. 일반 앱은 브라우저를 사용자 라이브러리의 Application Support에 준비합니다.

```sh
qa_dir=$(mktemp -d)
EASYCUT_SELFTEST_ONLY=video-generation \
EASYCUT_GENERATION_RUNTIME="$HOME/Library/Application Support/EasyCut/video-runtime-v1" \
/Applications/EasyCut.app/Contents/MacOS/EasyCut --selftest "$qa_dir"
```

HyperFrames는 `video-runtime-v1`과 같은 위치의 `hyperframes-runtime-v1`을 사용합니다. 다른 위치에 설치했다면 `EASYCUT_HYPERFRAMES_RUNTIME`에 해당 폴더 경로를 지정하세요. Canvas·Remotion·HyperFrames 각각 미리보기 네 장과 최종 MP4를 만들고, 편집 타임라인에서 추가·실행 취소·다시 실행을 확인합니다. HyperFrames는 네 시점의 미리보기와 MP4에서 움직이는 도형의 위치도 대조합니다. 결과 파일은 `$qa_dir`에 남으며 모든 검사가 통과하면 종료 코드는 0입니다.
