# SmartThings Edge 드라이버

허브가 RS485↔TCP 게이트웨이에 TCP 로 직접 붙는다.

```
스마트싱스 앱 → 허브 (Edge 드라이버, Lua) → TCP → 게이트웨이 → RS485 → 월패드
```

## 먼저 읽을 것 — 검증 범위

| | 상태 |
|---|---|
| 프로토콜 로직 (`src/protocol.lua`) | **로컬 단위테스트 79개 통과.** 실제 캡처 프레임을 골든 데이터로 씀. 조명·밝기·난방·가스 전부 |
| 드라이버 런타임 (`src/init.lua`) | 실제 허브에서 동작중. **조명 제어만 실기기 확인.** 밝기·난방·가스는 미검증 |

프로토콜 로직은 테스트로 고정돼 있지만, 소켓 처리와 SmartThings 연동은
환경에 따라 손봐야 할 수 있다. `logcat` 으로 로그를 보면서 잡으면 된다.

```bash
lua test/test_protocol.lua      # 허브 없이 지금 바로 돌아간다
```

## 설치

### CLI

```bash
npm install -g @smartthings/cli
smartthings login
```

node 24 이상이 필요하다. OS 는 안 가린다.

brew(`smartthingscommunity/smartthings/smartthings`)로도 깔 수 있지만 네이티브
바이너리라 구형 macOS 에서 실행 즉시 죽는 경우가 있다. npm 판이 무난하다.

채널을 만들고 허브를 등록한다. (처음 한 번만)

```bash
smartthings edge:channels:create        # 이름 아무거나. 채널 ID 를 받아둔다
smartthings edge:channels:enroll        # 허브 선택 → 위 채널 선택
```

드라이버를 올린다.

```bash
cd edge
smartthings edge:drivers:package rs485-home        # 드라이버 ID 를 받아둔다
smartthings edge:channels:assign                   # 채널에 드라이버 배정
smartthings edge:drivers:install                   # 허브에 설치
```

스마트싱스 앱 → 기기 추가 → 스캔 하면 기기 16개가 잡힌다:
조명 10개 (거실1·2 는 밝기 슬라이더), 난방 5개 (방별 온도조절기), 가스밸브 1개(읽기 전용).

### 노출되는 capability

| 기기 | capability | 비고 |
|---|---|---|
| 조명 (일반 8개) | switch | 켜기/끄기 |
| 조광 조명 (거실1·2) | switch + switchLevel | 밝기 1~10단계 = 0~100% |
| 난방 (5개) | thermostatHeatingSetpoint + temperatureMeasurement | 설정온도 조절 + 현재온도. 조절기 꺼지면 offline |
| 가스밸브 | valve (읽기 전용) | 열림/잠김만. open/close 명령은 무시 |

난방 전원과 가스는 버스로 제어할 수 없다. 난방은 온도만 바뀌고 전원은 조절기 물리버튼 전용이다.
가스는 읽기만 된다. `init.lua` 가 이 명령들을 아예 막아둔다.

## 게이트웨이 주소

앱에서 바꾼다. 기기 아무거나 열어서 설정(톱니) → `게이트웨이(EW11/EW41) IP 주소` / `포트`.

16개 기기가 같은 주소를 공유하므로 하나만 바꾸면 전부 따라온다.
바꾸는 즉시 소켓을 끊고 2초 뒤 새 주소로 다시 붙는다.

`src/init.lua` 맨 위의 값은 기본값일 뿐이다.

```lua
local DEFAULT_EW11_HOST = '172.30.1.13'
local DEFAULT_EW11_PORT = 8899
```

공유기에서 DHCP 예약으로 IP 를 고정해두는 게 좋다. 안 그러면 주소가 바뀔 때마다 앱에서 다시 넣어야 한다.

### 왜 datastore 를 거치나

preference 는 기기마다 사본이 생긴다. 16개가 따로 논다는 뜻이다.
그대로 두면 드라이버가 재시작할 때 기기별 `init` 순서에 따라 옛 사본이 새 값을 덮어쓴다.

그래서 `driver.datastore` 를 단일 출처로 삼았다. preference 는 입력 수단일 뿐이고,
`init` 은 datastore 가 비어 있을 때만 거기서 값을 가져온다.

## 다른 집에 공유하기

같은 월패드를 쓰는 집이면 채널 초대로 끝난다. 소스를 줄 필요가 없다.

```bash
smartthings edge:channels:invites:create --channel <채널ID>
```

나온 링크를 보내면 된다. 받는 쪽은 링크 수락 → 앱에서 기기 추가 → 스캔.
그다음 **게이트웨이 IP 를 자기 집 값으로 바꿔야 한다.** 기본값은 원 작성자 집 주소라 그냥 두면 연결되지 않는다.

받는 쪽 체크리스트:

1. 게이트웨이를 상대 집 RS485 에 물리고 공유기에서 IP 고정 (시리얼 설정은 버스와 일치시킬 것)
2. 초대 링크 수락 → 앱에서 스캔 → 기기 16개 생성
3. 기기 아무거나 설정에서 게이트웨이 IP 입력
4. logcat 에 `EW11 연결됨` 로그가 뜨는지 확인

기기 이름은 `거실 1~5`, `복도`, `침실 1~4` 처럼 일반명으로 생성된다. 앱에서 각자 바꾸면 된다.
월패드 기종이 다르면 프로토콜이 안 맞는다. 같은 단지가 아니면 [PROTOCOL-SPEC.md](../PROTOCOL-SPEC.md) 부터 볼 것.

## 디버깅

```bash
smartthings edge:drivers:logcat <드라이버ID> --hub-address=<허브IP>
```

정상이면 이 정도만 나온다.

```
EW11 연결됨 172.30.1.13:8899
거실 3 ON 확인됨 (시도 2)
```

첫 실행에서 문제가 생긴다면 이쪽을 먼저 본다.

- `driver:get_device_info` 로 기기를 못 찾음 → `device_network_id` 규칙 확인
- 기기가 안 생김 → `profile_reference` 가 `profiles/rs485-light.yml` 의 `name` 과 맞는지
- 소켓이 안 붙음 → `config.yml` 의 `permissions: lan` 확인

## 게이트웨이 클라이언트는 하나만

게이트웨이는 동시 접속 슬롯이 몇 개 안 된다. 둘이 붙으면 같은 half-duplex 버스에
명령을 겹쳐 쏘게 되고, 서로를 깨뜨린다. 확인 재시도끼리도 엉킨다.

더 나쁜 건 죽거나 정지된 프로세스가 슬롯을 잡고 있는 경우다. 이러면 게이트웨이 전체가 먹통이 된다.
스니퍼든 뭐든 같은 게이트웨이에 붙어 있는 게 있으면 먼저 끄고 시작할 것.

## 동작 특성

실측으로 잡은 것들이다. 이 버스를 다루려면 전부 필요하다.

| | |
|---|---|
| 체크섬 검증 + 1바이트 재동기 | 깨진 프레임이 뒤 프레임을 먹지 않게 |
| 확인 후 재시도 (최대 5회) | 이 버스는 2~5회째에 붙는 일이 흔하다 |
| 명령 이후 도착한 응답만 인정 | 이미 그 상태였던 조명을 성공으로 오판하지 않게 |
| 전송 못 했으면 실패 처리 | 연결도 안 된 걸 "확인 불가" 로 삼키면 거짓 성공이다 |
| 버스 무음 10초 → 재연결 | 실측 최대 무음 778ms |
| 강제 재연결 후 2초 쿨다운 | 게이트웨이가 이전 슬롯을 놓을 시간 |
| 버스 접근 직렬화 | 폴링과 명령이 겹치면 서로 깨진다 |
| 상태 모르는 기기는 `offline` | 고장난 기기를 "꺼짐" 으로 단정하지 않는다 |
