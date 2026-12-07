# AutoCapturePDF

macOS 네이티브 **Swift (AppKit + CoreGraphics + ScreenCaptureKit)**로 만든 자동 화면 캡처 및 PDF 병합 도구입니다.  
지정한 화면 영역을 캡처한 뒤 특정 위치(다음 페이지 버튼 등)를 자동 클릭하며 반복 캡처하고, 하나의 PDF 파일로 저장합니다.

---

## 주요 기능

- **투명 오버레이 영역/위치 지정**
  - 마우스 드래그로 캡처 영역(`X, Y, W, H`) 지정 (선택 영역 내부 투명 컷아웃 표시)
  - 클릭 또는 드래그로 자동 클릭 위치/영역 지정
  - **화면에 영역 테두리 표시** 토글로 설정된 영역 실시간 확인
  - **캡처 테스트 / 클릭 테스트** 버튼으로 실행 전 동작 사전 검증
- **고속 캡처 & 스마트 페이지 전환**
  - `ScreenCaptureKit` 메모리 직접 캡처 + `CGPDFContext` 스트리밍 PDF 생성
  - 클릭 시 대상 앱 자동 활성화(포커스) 및 마우스 이벤트 억제 방지
  - 페이지 전환이 아직 진행 중이면 최대 0.9초 자동 대기, 클릭 누락 시 1회 자동 재클릭
- **끝 페이지 자동 종료 & 중복 방지**
  - 정지 화면 연속 감지 및 끝 페이지 `A ↔ B` 메뉴/오버레이 토글 반복까지 자동 감지해 중복 없이 종료
- **안전 중지 및 강제 종료**
  - **정상 중지 (`ESC` 키 / 마우스 좌상단 `(0, 0)` 이동 / `⏹ 중지`)**: 실행 중 어느 앱을 보고 있든 즉시 멈추고 현재까지 캡처된 페이지로 PDF 저장
  - **강제 종료 (`⚡ 강제 종료` / 닫기 또는 `Cmd + Q` 2회 / 4초 응답 초과 시)**: 하위 프로세스를 즉시 정리하고 종료
  - 기본 설정에서는 PDF 저장 후 임시 PNG 파일을 남기지 않음 (필요 시 개별 PNG 보관 체크)

---

## 요구 사항

- **macOS 13.0 이상** (`ScreenCaptureKit` 고속 캡처는 macOS 14.0+ 지원, 하위 버전은 `screencapture` 폴백)
- **Xcode Command Line Tools** (`swiftc`)
- **macOS 권한** (`시스템 설정 > 개인정보 보호 및 보안`)
  - **화면 기록**: 실행 터미널 또는 `AutoCapturePDF.app` 허용
  - **손쉬운 사용(접근성)**: 자동 마우스 클릭 및 글로벌 `ESC` 감지를 위해 허용

---

## 디렉토리 구조

```text
AutoCapturePDF/
├── .gitignore
├── README.md
├── build.sh
├── run.sh
└── Sources/
    └── AutoCapturePDF/
        ├── App/
        │   ├── main.swift
        │   └── MainWindowController.swift
        ├── Core/
        │   ├── Models.swift
        │   ├── CaptureEngine.swift
        │   └── NativeServices.swift
        └── UI/
            └── OverlaySelector.swift
```

---

## 빌드 및 실행

### 1. GUI 실행
```bash
git clone <repository-url>
cd AutoCapturePDF
./run.sh
```
- 최초 실행 시 `./build.sh`가 자동으로 실행되어 `AutoCapturePDF.app`을 빌드합니다.
- 빌드된 `AutoCapturePDF.app`은 Finder에서 더블클릭으로 직접 실행할 수도 있습니다.
- 소스를 수정한 뒤 강제로 다시 빌드하려면:
  ```bash
  ./run.sh --rebuild
  ```
  또는
  ```bash
  ./build.sh
  ```

### 2. CLI 모드
```bash
# 도움말 확인
./run.sh --help

# 영역 (100,120,800,1000) 캡처 -> (950,550) 클릭 반복 (무제한, 끝 페이지 자동 종료)
./run.sh --cli --region 100,120,800,1000 --click 950,550 --pages 0 --delay 0.2 --output ./output/book.pdf

# 기존 이미지 폴더를 하나의 PDF로 병합
./run.sh --merge-dir ./captures_20261207_140000 --output ./output/merged.pdf
```

---

## 중지 및 강제 종료 단축키

| 상황 | 방법 | 동작 |
| :--- | :--- | :--- |
| 실행 중 멈추고 저장 | **`ESC` 키** 또는 마우스 **좌상단 `(0, 0)`** 이동 | 현재까지 캡처한 페이지를 PDF로 저장 후 중지 |
| 앱 창에서 중지 | **`⏹ 중지 (ESC)`** 버튼 | 정상 중지 및 PDF 저장 |
| 응답이 없을 때 | **`⚡ 강제 종료`** 버튼, 또는 **창 닫기 / `Cmd + Q` 2회** | 하위 프로세스 정리 후 즉시 강제 종료 |
| 터미널 강제 종료 | 실행 터미널 **`Ctrl + C`** 또는 `pkill -9 AutoCapturePDF` | 프로세스 즉시 종료 |
