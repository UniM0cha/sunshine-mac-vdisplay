# sunshine-mac-vdisplay

공식 Sunshine(macOS) 옆에서 도는 가상 디스플레이 도구입니다.
Moonlight가 접속하면 클라이언트가 요청한 해상도와 주사율로 가상 디스플레이를 만들어 주 화면으로 삼고, 접속이 끝나면 지우고 원래 화면 구성으로 되돌립니다.
접속해 있는 동안 실제 화면(내장 화면, 외부 모니터)에는 내용이 보이지 않게 합니다.

Sunshine 자체는 고치지 않습니다. Sunshine의 앱 항목에 접속 전후 명령으로 이 도구를 연결합니다.

이 도구는 애플의 비공개 API(`CGVirtualDisplay`, SkyLight의 `SLS*DisplayConfiguration`)를 씁니다. 애플이 문서로 보장하지 않는 기능이므로 macOS가 올라가면 동작하지 않을 수 있습니다.

## 요구 사항

- macOS. 시험한 환경은 Apple Silicon 맥북, macOS 27.3.1 하나입니다. 다른 버전에서는 확인하지 못했습니다.
- Xcode Command Line Tools(`clang`, `make`).
- 공식 [Sunshine](https://github.com/LizardByte/Sunshine) macOS 판. 화면 기록 권한을 받아 평소 화면이 송출되는 상태여야 합니다. 시험한 판은 v2026.914.233613입니다.
- Moonlight 클라이언트.
- sudo와 보안 설정(SIP, Gatekeeper) 변경은 필요 없습니다.

## 지원 구성

| 구성 | 상태 |
| --- | --- |
| 덮개를 연 맥북, 내장 화면만 | 2026-12-25에 실제 Moonlight 접속으로 확인했습니다(아래 "실제 접속 기록"). 내장 화면은 `black` 방식으로 가립니다. |
| 덮개를 닫은 맥북(클램셸) + 외부 모니터 1대 | 2026-12-25에 이 구성에서 만들었고, 화면 전환과 캡처를 시험 프로그램으로 확인했습니다. 실제 Moonlight 접속은 이 구성에서 아직 확인하지 못했습니다. 외부 모니터는 `black` 방식으로 가립니다. `disable`을 요청해도 `black`으로 바뀝니다. |
| 덮개를 연 맥북 + 외부 모니터 | 코드는 모든 실제 화면을 똑같이 다루지만 아직 시험하지 못했습니다. |

클램셸 구성에서 주의할 점은 외부 모니터가 완전히 비활성화되면 macOS가 맥을 재운다는 것입니다(Clamshell Sleep). `black` 방식은 모니터를 켜 둔 채 검게만 하므로 여기에 해당하지 않습니다.

### 실제 접속 기록

2026-12-25에 Moonlight로 한 번 접속했을 때 Sunshine 로그와 이 도구의 로그에 남은 내용입니다. 맥북은 덮개가 열려 있었고 내장 화면만 있었습니다.

- Moonlight가 2316x1512, 60Hz를 요청했고, `vdisplay up`이 2.2초 만에 끝났습니다. 가상 디스플레이가 2316x1512 60Hz로 주 화면이 됐습니다.
- 내장 화면은 가상 디스플레이의 미러로 묶였고 `black` 방식으로 가려졌습니다.
- Sunshine이 가상 디스플레이를 골라 HEVC로 송출을 시작했고, 20초 뒤 클라이언트가 끊을 때까지 오류나 "Hang detected" 기록이 없었습니다.
- 클라이언트가 끊긴 뒤 10초가 지나 도구가 세션을 끝냈고, 2초 안에 내장 화면이 원래 해상도(1710x1112)의 주 화면으로 돌아왔습니다.
- 접속 전후로 전원 로그에 잠자기 기록이 없었습니다.

로그로 확인하지 못한 것은 내장 화면이 눈으로 보기에 검었는지, 120Hz 송출, 그리고 길게 접속했을 때의 동작입니다.

## 동작 방식

1. 상주 프로세스(`vdisplay daemon`)가 로그인할 때 떠서 가상 디스플레이를 하나 만들고, 평소에는 실제 화면의 미러로 묶어 숨겨 둡니다. 평소 화면 구성은 그대로입니다.
2. Moonlight가 Sunshine의 "Virtual Display" 앱을 실행하면, Sunshine이 접속 전 명령 `vdisplay up`을 실행하고 끝날 때까지 기다립니다. 이때 환경변수 `SUNSHINE_CLIENT_WIDTH`, `SUNSHINE_CLIENT_HEIGHT`, `SUNSHINE_CLIENT_FPS`로 클라이언트 해상도와 주사율을 넘겨줍니다.
3. `vdisplay up`은 상주 프로세스에 요청을 보냅니다. 상주 프로세스가 가상 디스플레이의 해상도를 바꾸고 주 화면으로 올린 뒤 실제 화면을 가립니다. 가려진 것이 확인되면 `vdisplay up`이 성공으로 끝나고, 아니면 실패로 끝나 Sunshine이 접속을 취소합니다.
4. Sunshine(macOS)은 `output_name` 설정이 비어 있으면 주 화면을 송출하므로 가상 디스플레이를 송출합니다.
5. 상주 프로세스는 실행 중인 Sunshine이 열어 둔 로그 파일(보통 `~/.config/sunshine/sunshine.log`)의 `CLIENT CONNECTED`, `CLIENT DISCONNECTED` 줄을 읽습니다. 마지막 클라이언트가 끊기고 10초가 지나면 실제 화면을 되돌리고 가상 디스플레이를 다시 숨깁니다. Sunshine은 Moonlight에서 "앱 종료"를 눌렀을 때만 종료 명령(`vdisplay down`)을 실행하기 때문에 이 감시가 필요합니다.

### 가상 디스플레이를 미리 만들어 두는 이유

화면 캡처(AVCaptureScreenInput)를 한 번 시작한 프로세스는 그 뒤에 새로 생긴 디스플레이에서 프레임을 받지 못합니다(2026-12-25 시험: 3초 동안 0장). Sunshine은 시작할 때 캡처를 시작하므로, 접속할 때 가상 디스플레이를 새로 만들면 Moonlight에 "no video received from host"가 뜹니다. 미리 만들어 둔 디스플레이는 나중에 해상도를 바꾸고 주 화면으로 올려도 프레임이 정상으로 나옵니다(같은 시험: 3초 동안 177장).

그래서 가상 디스플레이는 Sunshine보다 먼저 있어야 합니다. 상주 프로세스는 뜰 때 Sunshine이 자기보다 먼저 떠 있으면, 접속 중인 클라이언트가 없을 때 Sunshine을 한 번 다시 시작합니다. 다시 시작하는 대상은 같은 사용자 계정으로 떠 있는 `/Applications/Sunshine.app`뿐입니다. Sunshine을 다른 위치에 설치했다면 환경변수 `VDISPLAY_SUNSHINE_APP`에 그 경로를 주거나, 상주 프로세스를 띄운 뒤 Sunshine을 직접 다시 시작합니다.

### 접속할 때만 가상 디스플레이를 만드는 방식(선택)

Sunshine이 2026-11-11 이후 빌드(시험판 v2026.1224 이후)이면 화면 캡처에 ScreenCaptureKit을 쓰고, 송출을 시작할 때마다 디스플레이 목록을 새로 읽습니다. 이런 Sunshine에서는 가상 디스플레이를 미리 만들어 둘 필요가 없을 수 있습니다. 아래 명령으로 방식을 바꿉니다.

```bash
~/.local/bin/vdisplay mode on-demand
```

이 방식에서는 평소에 가상 디스플레이가 없고, `vdisplay up`이 가상 디스플레이를 만들며, 세션이 끝나면 지웁니다. 상주 프로세스가 Sunshine을 다시 시작하는 일도 없습니다. 기본 방식으로 돌아가려면 `vdisplay mode always`를 실행합니다. `vdisplay mode`만 실행하면 지금 방식을 보여 줍니다. 방식을 바꾸면 상주 프로세스가 다시 시작하므로 접속 중이 아닐 때 바꿉니다.

정식판 v2026.914.233613처럼 AVFoundation으로 캡처하는 Sunshine에서는 이 방식이 동작하지 않으므로 명령이 거절합니다.

2026-12-26에 시험판 v2026.1225.24740을 설치한 맥에서 이 방식의 화면 전환과 복귀를 Sunshine 로그를 흉내 낸 시험으로 확인했습니다. 실제 Moonlight 접속에서 시험판 Sunshine이 새로 만든 가상 디스플레이를 송출하는지는 아직 확인하지 못했습니다.

## 설치

저장소를 받은 폴더에서 빌드하고 설치합니다.

```bash
make install
```

`~/.local/bin/vdisplay`와 그림 파일(`~/.local/share/sunshine-vdisplay/`)이 설치됩니다. sudo는 필요 없습니다. 이어서 설치 명령을 실행합니다. Sunshine을 한 번 실행해 화면 기록 권한까지 받아 둔 상태에서, 접속 중인 기기가 없을 때 실행합니다.

```bash
~/.local/bin/vdisplay setup
```

설치 명령이 하는 일은 다음과 같습니다.

- 상주 프로세스를 로그인 때 뜨도록 등록하고 바로 띄웁니다(`~/Library/LaunchAgents/local.sunshine-vdisplay.plist`).
- 그림 세 장을 `~/.config/sunshine/`에 복사합니다.
- `~/.config/sunshine/apps.json`에 "Virtual Display", "Virtual Display 1.5x", "Virtual Display 2x" 항목을 넣습니다. 바꾸기 전 파일을 `apps.json.bak-날짜-시각`으로 남기고, 같은 이름의 항목이 이미 있으면 건드리지 않습니다.
- 접속 중인 기기가 없으면 Sunshine을 한 번 다시 시작해 새 항목을 읽게 합니다.
- 마지막에 점검을 돌려 결과를 보여 줍니다.

점검만 따로 하려면 아래 명령을 씁니다. 아무것도 바꾸지 않고, Sunshine 설치와 실행과 응답, 화면 기록 권한 오류, 상주 프로세스, 가상 디스플레이 상태, 앱 항목을 확인한 뒤 문제가 있으면 다음에 할 일을 알려 줍니다.

```bash
~/.local/bin/vdisplay doctor
```

Sunshine 관리자 계정을 만드는 일과 Moonlight 페어링은 Sunshine 웹 화면(`https://localhost:47990`)에서 직접 해야 합니다. 화면 기록 권한도 macOS가 사람 손으로만 켜게 합니다.

### 손으로 설치하기

설치 명령을 쓰지 않고 하나씩 하려면, 먼저 `~/.local/bin/vdisplay install-agent`로 상주 프로세스를 등록합니다. 다음으로 Sunshine에 앱 항목을 추가합니다. `~/.config/sunshine/apps.json`을 먼저 복사해 두고, `apps` 배열에 아래 항목을 넣습니다. Sunshine 웹 화면(Applications)에서 같은 값으로 추가해도 됩니다. 파일을 직접 고쳤다면 Sunshine을 다시 시작해야 읽힙니다.

명령 경로는 절대 경로여야 합니다. `/Users/<사용자 이름>` 자리에 자기 홈 폴더 경로를 넣습니다. 그림은 이 저장소의 `assets/virtual-display.png`를 `~/.config/sunshine/`에 복사해서 씁니다(없어도 동작합니다).

```json
{
  "name": "Virtual Display",
  "image-path": "/Users/<사용자 이름>/.config/sunshine/virtual-display.png",
  "prep-cmd": [
    {
      "do": "/Users/<사용자 이름>/.local/bin/vdisplay up",
      "undo": "/Users/<사용자 이름>/.local/bin/vdisplay down"
    }
  ],
  "cmd": "/Users/<사용자 이름>/.local/bin/vdisplay wait",
  "auto-detach": false,
  "wait-all": false,
  "exit-timeout": 0
}
```

Moonlight의 앱 목록에서 "Virtual Display"를 고르면 가상 디스플레이로 접속합니다. 기존 "Desktop" 항목은 그대로 평소 화면을 송출합니다.

### 글씨를 크게 보는 항목

태블릿처럼 해상도가 높은 클라이언트는 요청 해상도 그대로 띄우면 글씨가 작게 보입니다. 같은 항목을 이름과 `do` 명령만 바꿔 더 넣어 두면 접속할 때 Moonlight 앱 목록에서 배율을 고를 수 있습니다.

| 항목 이름(예) | `do` 명령 | `image-path`에 쓸 그림 | 2316x1512 요청일 때 작업 공간 |
| --- | --- | --- | --- |
| Virtual Display | `vdisplay up` | `virtual-display.png` | 2316x1512 |
| Virtual Display 1.5x | `vdisplay up --scale 1.5` | `virtual-display-1.5x.png` | 1544x1008 |
| Virtual Display 2x | `vdisplay up --scale 2` | `virtual-display-2x.png` | 1158x756 |

그림 세 장은 이 저장소의 `assets/`에 있습니다(600x800 PNG). 배율이 그림 안에 적혀 있어서 앱 목록에서 제목을 읽지 않아도 구분됩니다. `~/.config/sunshine/`에 복사하고 항목마다 `image-path`를 절대 경로로 적습니다.

2배는 픽셀이 요청 해상도와 1대1로 맞아 가장 선명합니다. 소수 배율은 더 큰 화면을 줄여 보내므로 조금 부드럽게 보이고, 맥이 그리는 픽셀 수가 늘어납니다.

## 명령

| 명령 | 하는 일 |
| --- | --- |
| `vdisplay up` | 접속을 시작합니다. 해상도는 Sunshine 환경변수에서 읽거나 `--width 1920 --height 1080 --fps 60`으로 줍니다. |
| `vdisplay wait` | 접속이 끝날 때까지 기다립니다. Sunshine 앱 항목의 `cmd`로 씁니다. |
| `vdisplay down` | 접속을 끝내고 화면 구성을 되돌립니다. |
| `vdisplay status` | 상주 프로세스와 접속 상태를 보여 줍니다. |
| `vdisplay list` | 연결된 디스플레이 목록을 보여 줍니다. |
| `vdisplay restore` | 비상 복구입니다. 접속을 끝내고, 꺼진 채 남은 실제 화면을 다시 켭니다. |
| `vdisplay stop` | 상주 프로세스를 끕니다(등록돼 있으면 launchd가 다시 띄웁니다). |
| `vdisplay setup` | 설치를 한 번에 합니다(위 "설치"). |
| `vdisplay mode [always\|on-demand]` | 가상 디스플레이를 늘 숨겨 둘지(`always`, 기본값) 접속할 때만 만들지(`on-demand`) 정합니다. 인자가 없으면 지금 방식을 보여 줍니다. |
| `vdisplay doctor` | 설치 상태를 점검하고 다음에 할 일을 알려 줍니다. 아무것도 바꾸지 않습니다. |
| `vdisplay install-agent`, `vdisplay uninstall-agent` | 로그인 때 상주 프로세스가 뜨도록 등록하거나 등록을 지웁니다. |

`vdisplay up`의 선택 항목은 다음과 같습니다.

| 항목 | 기본값 | 뜻 |
| --- | --- | --- |
| `--privacy black\|disable\|none` | `black` | 실제 화면을 가리는 방식입니다. 아래 표를 보세요. 환경변수 `VDISPLAY_PRIVACY`로도 정합니다. |
| `--scale auto\|1\|2\|소수` | `auto` | 화면 내용을 몇 배로 크게 보일지 정합니다. 1부터 3까지 받습니다. 2는 HiDPI입니다(3840x2160 요청이면 1920x1080 크기로 보이고 픽셀은 3840x2160). 1.5 같은 소수는 요청 해상도를 그 값으로 나눈 크기의 작업 공간을 2배 픽셀로 그리고, Sunshine이 요청 해상도로 줄여 송출합니다(2316x1512 요청에 1.5면 작업 공간 1544x1008, 픽셀 3088x2016). auto는 가로 3000픽셀 이상일 때 2, 아니면 1을 씁니다. 환경변수 `VDISPLAY_SCALE`로도 정합니다. |
| `--grace 초` | 10 | 마지막 클라이언트가 끊긴 뒤 가상 디스플레이를 지우기까지 기다리는 시간입니다. |
| `--connect-timeout 초` | 120 | 만든 뒤 이 시간 안에 아무도 접속하지 않으면 지웁니다. |
| `--no-watch` | 꺼짐 | Sunshine 로그를 보지 않습니다. 손으로 시험할 때 씁니다. |

로그는 `~/Library/Logs/sunshine-vdisplay.log`에 쌓입니다.

## 실제 화면을 가리는 방식

2026-12-25에 Apple Silicon 맥북, macOS 27.3.1, 덮개를 닫고 외부 모니터(4K, 120Hz) 1대를 연결한 상태에서 시험한 결과입니다.

| 방식 | 하는 일 | 결과 |
| --- | --- | --- |
| `black` (기본값) | 실제 화면을 가상 디스플레이의 미러로 묶고, 실제 화면의 감마 표를 전부 0으로 만들어 검게 합니다. | 됩니다. 송출 화면에는 내용이 그대로 나옵니다. 도구가 강제로 죽어도 macOS가 미러와 감마를 저절로 되돌립니다. 백라이트는 켜져 있어서 어두운 방에서는 화면이 희미하게 빛납니다. |
| `disable` | 비공개 함수 `SLSConfigureDisplayEnabled`로 실제 화면을 끕니다. | 됩니다. 도구가 강제로 죽으면 실제 화면이 꺼진 채 남는데, 함께 띄워 둔 감시 프로세스가 약 10초 안에 다시 켭니다(kill -9 시험으로 확인). 덮개가 닫혀 있으면 이 방식을 쓰지 않고 `black`으로 바꿉니다. |
| `none` | 가상 디스플레이만 주 화면으로 삼고 실제 화면은 확장 화면으로 둡니다. | 됩니다. 가리지는 않습니다. |
| macOS 화면 잠금 | 잠금 화면을 띄웁니다. | 쓸 수 없습니다. 송출 화면도 잠금 화면이 됩니다. |
| 실제 화면만 검게 하고 미러로 묶지 않기 | 감마만 0으로 합니다. | 쓰지 않습니다. 실제 화면에 있던 창이 원격에서도 안 보이게 됩니다. |

## 스스로 되살리는 장치

- 가려진 상태를 확인한 뒤에만 `vdisplay up`이 성공으로 끝납니다. 가리지 못하면 실패로 끝나고 Sunshine이 접속을 취소합니다. 접속 중에도 1초마다 확인해서 풀려 있으면 다시 가리고, 5번 연속 실패하면 세션을 끝냅니다.
- `black` 방식은 도구가 죽으면 macOS가 미러와 감마를 저절로 되돌립니다.
- `disable` 방식은 감시 프로세스(`vdisplay guard`)가 상주 프로세스가 죽은 것을 알아채고 실제 화면을 다시 켭니다. 꺼진 실제 화면은 다른 디스플레이가 하나라도 있어야 다시 켤 수 있어서(없으면 오류 1001), 상주 프로세스를 다시 띄워 가상 디스플레이가 생긴 뒤에 켭니다. `vdisplay restore`도 같은 방법으로 되살립니다.
- 덮개를 닫고 외부 모니터만 쓰는 상태에서 그 모니터를 끄면 macOS가 "덮개 닫힘, 화면 없음"으로 보고 맥을 재웁니다(전원 로그의 Clamshell Sleep). 그래서 덮개가 닫혀 있으면 `disable` 대신 `black`을 씁니다.
- 접속해 있는 동안 도구가 화면 절전과 시스템 잠자기를 막고, 끝나면 풉니다. 시작할 때와 되돌릴 때 화면을 깨웁니다.
- 접속이 없을 때는 상주 프로세스가 2초마다 가상 디스플레이가 숨겨져 있는지 확인합니다. 덮개를 열거나 케이블을 뽑아 화면 구성이 바뀌면서 가상 디스플레이가 별도 확장 화면으로 드러나면 다시 숨깁니다.
- 덮개를 닫아서 macOS가 끈 내장 화면은 다시 켜지 않습니다. 덮개를 열면 macOS가 켜고, 약 4초가 지나도 꺼져 있으면 상주 프로세스가 켭니다.
- 덮개가 닫혀 있고 다른 화면이 켜져 있는데 내장 화면도 켜져 있으면 상주 프로세스가 내장 화면을 끕니다. macOS 화면 공유 접속이 끝난 뒤처럼, 덮개가 닫힌 채로 macOS가 내장 화면을 다시 켜 두는 경우가 있습니다. 내장 화면이 하나뿐인 화면이면 끄지 않습니다. 껐는데 곧바로 다시 켜지는 일이 세 번 이어지면 덮개를 열 때까지 그대로 둡니다.
- Sunshine은 앱을 끝내는 처리를 여러 스레드가 잠금 없이 함께 씁니다(Sunshine `src/process.cpp`의 `proc_t`). Moonlight에서 앱을 종료하는 순간에 다른 스레드가 앱 상태를 확인하면 종료 처리가 두 번 겹쳐 실행되고, 그 뒤로는 Sunshine을 다시 시작할 때까지 새 접속이 모두 실패합니다(로그에 "Property tree is empty"). Sunshine 2026.1226.45032에서 겪었습니다. 그래서 두 가지를 해 둡니다.
  - 앱 항목의 `exit-timeout`을 0으로 둡니다. 값이 있으면 Sunshine이 `vdisplay wait`가 끝나기를 1-2초 기다리는데, 종료 처리가 겹치는 것이 바로 이 기다리는 동안입니다. 0이면 기다리지 않습니다. `vdisplay setup`은 이전 판이 넣은 5를 0으로 고칩니다.
  - 상주 프로세스가 2초마다 Sunshine 로그의 새 줄을 읽습니다. `vdisplay down`이 한 접속에 두 번 실행됐거나 "Property tree is empty" 오류 줄이 있으면, 접속 중인 기기가 없을 때 Sunshine을 다시 시작합니다. 한 시간에 세 번까지만 합니다. `vdisplay doctor`도 이 상태를 알려 줍니다.
- `make test`는 덮개와 내장 화면에 관한 규칙을 가짜 화면으로, Sunshine 로그를 읽는 규칙을 지어낸 로그 줄로 확인합니다. 실제 화면과 Sunshine은 건드리지 않습니다.
- 화면 구성이 바뀌었다는 macOS의 통지는 AppKit 이벤트 루프가 돌 때만 옵니다. 상주 프로세스는 그 루프로 통지를 받고, 통지를 놓친 경우에 대비해 30초마다 새 프로세스를 잠깐 띄워 지금 화면 구성을 다시 확인합니다.
- Sunshine 실행 파일은 실행될 때마다(`Sunshine --version`도 포함) `sunshine.log`를 `sunshine.log.1`로 밀어내고 새 파일을 씁니다. 이미 실행 중인 Sunshine은 밀려난 파일에 계속 쓰므로, 상주 프로세스는 파일 이름이 아니라 실행 중인 Sunshine이 열어 둔 파일을 찾아 읽습니다.
- 상주 프로세스가 Sunshine을 다시 시작하는 것은 두 가지가 모두 확인될 때뿐입니다. Sunshine 로그에 접속 중인 클라이언트가 없고, Sunshine의 `serverinfo` 응답이 실행 중인 앱이 없다고 할 때입니다. 하나라도 아니면 30초 뒤에 다시 봅니다.

## 알려진 한계

- `CGVirtualDisplay`와 SkyLight 함수는 애플의 비공개 API입니다. macOS가 올라가면 동작하지 않을 수 있습니다.
- 가상 디스플레이는 접속이 없을 때도 숨겨진 채로 계속 있습니다. 시스템 설정의 디스플레이 목록에는 "Sunshine Virtual Display"가 미러링 상태로 보입니다.
- 상주 프로세스를 다시 띄우면 가상 디스플레이가 새로 만들어지므로 Sunshine도 한 번 다시 시작됩니다.
- 화면이 절전으로 꺼져 있으면 화면 구성 변경이 10초씩 멈춥니다. 그래서 도구가 접속을 시작할 때 화면을 깨우고, 접속해 있는 동안 화면 절전을 막습니다.
- 클램셸 구성에서 오래 접속했을 때의 잠자기 여부, 실제 화면이 하나도 없을 때(케이블이 빠진 클램셸)의 동작, 120Hz 송출은 아직 확인하지 못했습니다.
- 끊은 뒤 10초 안에 다시 접속하면 Sunshine이 기존 세션을 이어 가므로 가상 디스플레이의 해상도가 바뀌지 않습니다.
- 접속이 끝나면 실제 화면이 잠기지 않은 채로 다시 켜집니다. 이 도구는 화면을 잠그지 않습니다. 맥 앞에 다른 사람이 있을 수 있는 곳에서는 끊기 전에 원격에서 직접 화면을 잠그거나(Control+Command+Q), macOS의 화면 보호기 뒤 암호 요구 설정을 씁니다.
- Sunshine의 로그 문구가 바뀌면 접속 종료를 알아채지 못합니다. 그 경우에도 Moonlight의 "앱 종료"나 `vdisplay down`으로 지울 수 있습니다.

## 되돌리기

화면이 이상하게 남았을 때는 비상 복구 명령을 씁니다.

```bash
~/.local/bin/vdisplay restore
```

도구를 지울 때는 상주 프로세스 등록을 지우고(가상 디스플레이도 함께 사라집니다) 실행 파일을 지웁니다.

```bash
~/.local/bin/vdisplay uninstall-agent
```

```bash
make uninstall
```

Sunshine 쪽은 `~/.config/sunshine/apps.json`에서 "Virtual Display" 항목을 지우고 Sunshine을 다시 시작합니다. 남는 파일은 `~/Library/Application Support/sunshine-vdisplay/`와 `~/Library/Logs/sunshine-vdisplay.log`이고, 지워도 됩니다.

## 라이선스

GPL-3.0입니다. 비공개 API 선언과 가상 디스플레이를 만드는 순서는 Lumen(GPL-3.0)에서 가져와 고쳤습니다. 자세한 내용은 [NOTICE.md](NOTICE.md)에 있습니다.
