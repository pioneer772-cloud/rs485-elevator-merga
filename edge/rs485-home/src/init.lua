--- SmartThings Edge 드라이버: RS485 조명 (EW11 경유)
---
--- 허브가 EW11 에 TCP 로 직접 붙는다. 별도 서버가 필요 없다.
---
--- 프로토콜 로직은 protocol.lua 에 분리돼 있고 로컬에서 단위 테스트된다.
--- 여기에는 소켓 관리와 SmartThings 연동만 둔다.

local Driver = require('st.driver')
local capabilities = require('st.capabilities')
local cosock = require('cosock')
local socket = require('cosock.socket')
local log = require('log')

local protocol = require('protocol')

log.info('=== RS485 드라이버 로드됨 ===')

-- EW11 주소. 공유기에서 IP 고정(DHCP 예약)을 걸어둘 것.
-- 아래는 기본값일 뿐이고, 실제 값은 앱의 기기 설정에서 바꾼다.
-- 다른 집에 이 드라이버를 공유할 때 소스를 고칠 필요가 없게 하려는 것이다.
local DEFAULT_EW11_HOST = '172.30.1.13'
local DEFAULT_EW11_PORT = 8899

local ew11_host = DEFAULT_EW11_HOST
local ew11_port = DEFAULT_EW11_PORT

local CONNECT_TIMEOUT = 8
local READ_TIMEOUT = 0.2

-- 실측: 프레임 간격 p99 339ms, 최대 무음 778ms.
-- 수 초 이상 조용하면 링크가 죽은 것이다.
local RX_SILENCE_LIMIT = 10
local RECONNECT_MIN = 1
local RECONNECT_MAX = 8
local FORCED_RECONNECT_DELAY = 2

local POLL_INTERVAL = 5

-- 호출 버튼을 누르면, 다음 조회부터 이만큼(초) PRESS 응답을 유지한다.
local ELEVATOR_PRESS_SECONDS = 10

-- 이 버스는 한 번에 먹는 일이 오히려 드물다. 2~5회째에 붙는 경우가 흔하다.
local MAX_ATTEMPTS = 5
local SETTLE = 0.35
local CONFIRM_TIMEOUT = 0.8
local BUS_IDLE = 0.025
local BUS_IDLE_TIMEOUT = 0.5

local function now()
  return socket.gettime()
end

--------------------------------------------------------------------------
-- 링크 상태
--------------------------------------------------------------------------

local link = {
  sock = nil,
  connected = false,
  buffer = {},
  last_rx = 0,
  last_tx = 0,
  reconnect_delay = RECONNECT_MIN,
  -- subid -> 마지막 상태응답 시각. 없으면 그 서브디바이스는 확인이 불가능하다.
  status_rx_at = {},
  states = {},
  brightness = {},          -- light_id -> 밝기 단계(조광만) 또는 nil
  heat = {},                -- room_id -> { on, setpoint, current }
  heat_rx_at = {},          -- 난방 subid -> 마지막 응답 시각
  gas = nil,                -- { open = bool|nil }
  elevator_press_until = 0, -- 이 시각까지는 조회에 PRESS 로 응답한다
  stats = { frames = 0, bad_checksum = 0, reconnects = 0, verified = 0, failed = 0 },
}

-- 호출 버튼이 눌렸고 아직 다음 조회에 반영 못 한 상태.
local elevator_call_pending = false

-- 버스 점유를 직렬화한다. 폴링과 명령이 겹치면 half-duplex 버스에서 서로를 깨뜨린다.
local bus_busy = false

-- 캡처 모드: 새(미파싱) 프레임을 logcat 으로 뱉는다. 문열림 등 새 기기 조사용.
-- 기본 켜둔다. 조사 끝나면 false 로 재패키지. 흔한 시그니처는 한 번만 찍는다.
local CAPTURE_MODE = false
local seen_frames = {}

local driver_ref = nil

--------------------------------------------------------------------------
-- SmartThings 반영
--------------------------------------------------------------------------

-- get_device_info 는 UUID 를 받는다. 우리는 device_network_id 로 찾아야 하므로
-- 전체 기기 목록에서 network_id 로 매칭한다.
local function device_by_nid(network_id)
  if not driver_ref then
    return nil
  end
  for _, device in ipairs(driver_ref:get_devices()) do
    if device.device_network_id == network_id then
      return device
    end
  end
  return nil
end

local function device_for(light_id)
  return device_by_nid('rs485-light-' .. light_id)
end

local function emit_state(light_id, value)
  local device = device_for(light_id)

  if not device then
    return
  end

  if value == nil then
    -- 상태를 모르는 기기를 "꺼짐" 으로 단정하지 않는다.
    device:offline()

    return
  end

  device:online()

  if value then
    device:emit_event(capabilities.switch.switch.on())
  else
    device:emit_event(capabilities.switch.switch.off())
  end

  -- 조광 조명이면 밝기도 반영 (1~10단계 → 0~100%)
  local level = link.brightness[light_id]
  if level ~= nil and value == true then
    device:emit_event(capabilities.switchLevel.level(math.floor(level / 10 * 100 + 0.5)))
  end
end

local function apply_lights(status)
  for light_id, value in pairs(status.states) do
    local level = status.brightness and status.brightness[light_id] or nil
    if link.states[light_id] ~= value or link.brightness[light_id] ~= level then
      link.states[light_id] = value
      link.brightness[light_id] = level
      emit_state(light_id, value)
    end
  end
end

-- 난방
local function room_device(room_id)
  return device_by_nid('rs485-heat-' .. room_id)
end

local function emit_heat(room_id)
  local device = room_device(room_id)
  if not device then return end

  local h = link.heat[room_id]
  if not h then
    device:offline()
    return
  end

  if not h.on then
    -- 조절기가 꺼져 있으면 버스로 못 켠다. offline 로 표시.
    device:offline()
    return
  end

  device:online()
  device:emit_event(capabilities.thermostatHeatingSetpoint.heatingSetpoint({ value = h.setpoint, unit = 'C' }))
  if h.current ~= nil then
    device:emit_event(capabilities.temperatureMeasurement.temperature({ value = h.current, unit = 'C' }))
  end
end

local function apply_heat(status)
  local prev = link.heat[status.room_id]
  local changed = not prev
    or prev.on ~= status.on
    or prev.setpoint ~= status.setpoint
    or prev.current ~= status.current
  link.heat[status.room_id] = { on = status.on, setpoint = status.setpoint, current = status.current }
  if changed then
    emit_heat(status.room_id)
  end
end

-- 가스 (읽기 전용, valve capability)
local function emit_gas()
  if not driver_ref then return end
  local device = device_by_nid('rs485-gas')
  if not device then return end

  local g = link.gas
  if not g or g.open == nil then
    device:offline()
    return
  end
  device:online()
  device:emit_event(g.open and capabilities.valve.valve.open() or capabilities.valve.valve.closed())
end

local function apply_gas(status)
  local prev = link.gas and link.gas.open
  link.gas = { open = status.open }
  if prev ~= status.open then
    emit_gas()
  end
end

--------------------------------------------------------------------------
-- 소켓
--------------------------------------------------------------------------

local function close_link(reason)
  if link.sock then
    log.info('EW11 연결 종료: ' .. tostring(reason))
    pcall(function() link.sock:close() end)
  end

  link.sock = nil
  link.connected = false
  link.buffer = {}
end

-- 앱 설정에서 EW11 주소를 바꾸면 여기로 온다.
--
-- preference 는 기기마다 사본이 생긴다(16개). 그대로 두면 드라이버가 재시작할 때
-- 기기별 init 순서에 따라 옛 사본이 새 값을 덮어쓴다. 그래서 datastore 를
-- 단일 출처로 삼고, preference 는 입력 수단으로만 쓴다.
local function apply_ew11_address(host, port, source)
  if type(host) == 'string' then
    host = host:gsub('%s', '')
    if host == '' then host = nil end
  else
    host = nil
  end

  port = tonumber(port)
  if port and (port < 1 or port > 65535) then
    log.warn('EW11 포트 범위를 벗어남, 무시: ' .. tostring(port))
    port = nil
  end

  local new_host = host or ew11_host
  local new_port = port or ew11_port

  if new_host == ew11_host and new_port == ew11_port then
    return false
  end

  log.info(string.format('EW11 주소 변경 %s:%d -> %s:%d (%s)',
    ew11_host, ew11_port, new_host, new_port, tostring(source)))

  ew11_host = new_host
  ew11_port = new_port

  if driver_ref and driver_ref.datastore then
    driver_ref.datastore.ew11_host = ew11_host
    driver_ref.datastore.ew11_port = ew11_port
  end

  -- 끊어만 두면 watchdog 이 새 주소로 다시 붙는다.
  -- EW11 이 이전 슬롯을 놓을 시간을 주지 않으면 새 연결도 거부당한다.
  close_link('EW11 주소 변경')
  link.reconnect_delay = FORCED_RECONNECT_DELAY

  return true
end

-- 저장된 주소를 복원한다. 링크를 시작하기 전에 한 번만 부른다.
local function load_saved_address(driver)
  local ds = driver and driver.datastore

  if not ds then
    return
  end

  if type(ds.ew11_host) == 'string' and ds.ew11_host ~= '' then
    ew11_host = ds.ew11_host
  end

  if type(ds.ew11_port) == 'number' then
    ew11_port = ds.ew11_port
  end
end

-- 아직 저장된 값이 없을 때만 기기 preference 에서 가져온다.
-- datastore 에 값이 있으면 그쪽이 이긴다(위 주석 참고).
local function seed_address_from_device(driver, device)
  local prefs = device and device.preferences

  if not prefs then
    return
  end

  local ds = driver and driver.datastore

  if ds and type(ds.ew11_host) == 'string' and ds.ew11_host ~= '' then
    return
  end

  apply_ew11_address(prefs.ew11Host, prefs.ew11Port,
    'init:' .. tostring(device.device_network_id))
end

local function connect()
  local sock, err = socket.tcp()

  if not sock then
    log.error('소켓 생성 실패: ' .. tostring(err))

    return false
  end

  sock:settimeout(CONNECT_TIMEOUT)

  log.info(string.format('EW11 접속 시도 중 %s:%d ...', ew11_host, ew11_port))

  local ok, connect_err = sock:connect(ew11_host, ew11_port)

  if not ok then
    log.warn(string.format('EW11 접속 실패 %s:%d - %s', ew11_host, ew11_port, tostring(connect_err)))

    pcall(function() sock:close() end)

    return false
  end

  sock:setoption('tcp-nodelay', true)
  sock:settimeout(READ_TIMEOUT)

  link.sock = sock
  link.connected = true
  link.buffer = {}
  link.last_rx = now()
  link.reconnect_delay = RECONNECT_MIN

  log.info(string.format('EW11 연결됨 %s:%d', ew11_host, ew11_port))

  return true
end

local function write_packet(bytes)
  if not link.connected or not link.sock then
    return false, 'not connected'
  end

  local ok, err = link.sock:send(protocol.to_string(bytes))

  if not ok then
    close_link('send 실패: ' .. tostring(err))

    return false, err
  end

  link.last_tx = now()

  return true
end

--- RS485 는 half-duplex 라 남이 말하는 중에 끼어들면 양쪽 다 깨진다.
--- 우리가 방금 보낸 것도 버스 점유이므로 같이 센다.
local function wait_bus_idle()
  local started = now()

  while true do
    local last = math.max(link.last_rx, link.last_tx)

    if now() - last >= BUS_IDLE then
      return
    end

    if now() - started >= BUS_IDLE_TIMEOUT then
      return
    end

    socket.sleep(0.005)
  end
end

--------------------------------------------------------------------------
-- 수신
--------------------------------------------------------------------------

local function feed(chunk)
  for index = 1, #chunk do
    link.buffer[#link.buffer + 1] = chunk:byte(index)
  end

  local frames, rest, bad = protocol.extract_frames(link.buffer)

  link.buffer = rest
  link.stats.bad_checksum = link.stats.bad_checksum + bad

  for _, frame in ipairs(frames) do
    link.stats.frames = link.stats.frames + 1

    local matched = false

    local light_status = protocol.parse_light_status(frame)
    if light_status then
      link.status_rx_at[light_status.subid] = now()
      apply_lights(light_status)
      matched = true
    end

    local heat_status = protocol.parse_heat_status(frame)
    if heat_status then
      link.heat_rx_at[heat_status.subid] = now()
      apply_heat(heat_status)
      matched = true
    end

    local gas_status = protocol.parse_gas_status(frame)
    if gas_status then
      apply_gas(gas_status)
      matched = true
    end

    -- 엘리베이터 (0x33): 월패드의 조회에 맞춰 그 자리에서 슬레이브처럼 응답한다.
    -- 능동적으로 명령을 꽂지 않는다 (PROTOCOL-SPEC.md 7절 참고 — 그 방식은 실패했었다).
    if protocol.is_elevator_query(frame) then
      matched = true

      if elevator_call_pending then
        link.elevator_press_until = now() + ELEVATOR_PRESS_SECONDS
        elevator_call_pending = false
        log.info('엘리베이터: 조회 확인 -> PRESS 응답 시작')
      end

      local pressing = now() < link.elevator_press_until
      local resp = pressing and protocol.ELEVATOR_PRESS or protocol.ELEVATOR_IDLE

      if write_packet(resp) then
        log.info('엘리베이터: 응답 전송 ' .. (pressing and 'PRESS' or 'IDLE'))
      else
        log.warn('엘리베이터: 응답 전송 실패')
      end
    end

    -- 캡처 모드: 미파싱 프레임을 매번 찍는다 (문열림 등 조사용).
    -- 단 이미 아는 device(조명0E·난방35·가스12)의 잡프레임은 제외해 폭주 방지.
    -- 처음 보는 device 는 무조건 다 찍는다.
    if CAPTURE_MODE and not matched then
      local dev = frame[2] or 0
      local known = (dev == 0x0E or dev == 0x35 or dev == 0x12 or dev == 0x33)
      if not known then
        log.info('CAPTURE ★새device★: ' .. protocol.to_hex(frame))
      else
        -- 아는 device 라도 처음 보는 형태면 한 번은 찍는다
        local sig = string.format('%02X.%02X.%02X', frame[2] or 0, frame[3] or 0, frame[4] or 0)
        if not seen_frames[sig] then
          seen_frames[sig] = true
          log.info('CAPTURE (기존device 새형태): ' .. protocol.to_hex(frame))
        end
      end
    end
  end
end

local function receive_loop()
  while true do
    if not link.connected then
      socket.sleep(0.2)
    else
      local data, err, partial = link.sock:receive(512)

      local chunk = data or partial

      if chunk and #chunk > 0 then
        link.last_rx = now()
        feed(chunk)
      elseif err and err ~= 'timeout' then
        close_link('receive: ' .. tostring(err))
      end
    end
  end
end

--------------------------------------------------------------------------
-- 연결 감시
--------------------------------------------------------------------------

local function watchdog_loop()
  while true do
    if not link.connected then
      link.stats.reconnects = link.stats.reconnects + 1

      if not connect() then
        socket.sleep(link.reconnect_delay)

        link.reconnect_delay = math.min(link.reconnect_delay * 2, RECONNECT_MAX)
      end
    elseif now() - link.last_rx > RX_SILENCE_LIMIT then
      -- 버스는 평소 초당 9프레임이 흐른다. 10초 무음이면 링크가 죽은 것이다.
      close_link(string.format('버스 무음 %d초', RX_SILENCE_LIMIT))

      -- EW11 이 이전 클라이언트 슬롯을 놓을 시간을 준다.
      link.reconnect_delay = math.max(link.reconnect_delay, FORCED_RECONNECT_DELAY)
    end

    socket.sleep(1)
  end
end

--------------------------------------------------------------------------
-- 조회 / 명령
--------------------------------------------------------------------------

local function query_status(subid)
  if not link.connected then
    return false
  end

  wait_bus_idle()

  return write_packet(protocol.status_query(subid))
end

local function query_all()
  for _, subid in ipairs(protocol.subids()) do
    query_status(subid)
    socket.sleep(0.06)
  end
end

local function query_heat(subid)
  if not link.connected then return false end
  wait_bus_idle()
  return write_packet(protocol.heat_query(subid))
end

local function query_all_heat()
  for _, subid in ipairs(protocol.heat_subids()) do
    query_heat(subid)
    socket.sleep(0.06)
  end
end

--- since 이후에 그 서브디바이스에서 새로 온 응답이 원하는 값이어야 확인으로 친다.
--- 이 조건이 없으면 이미 그 상태였던 조명은 응답이 없어도 성공으로 오판한다.
local function wait_confirmed(light, want, since)
  local started = now()

  while now() - started < CONFIRM_TIMEOUT do
    local rx = link.status_rx_at[light.subid]

    if rx and rx > since and link.states[light.id] == want then
      return true
    end

    socket.sleep(0.03)
  end

  return false
end

local function send_command(light, want)
  -- 버스는 한 번에 하나씩만 쓴다.
  while bus_busy do
    socket.sleep(0.05)
  end

  bus_busy = true

  local packet = protocol.light_packet(light.subid, light.channel, want)
  local wrote = false

  for attempt = 1, MAX_ATTEMPTS do
    if link.connected then
      wait_bus_idle()

      local sent_at = now()

      if write_packet(packet) then
        wrote = true

        -- 조명 명령은 토글이 아니라 절대값이라 재전송이 안전하다.
        socket.sleep(SETTLE)

        query_status(light.subid)

        if wait_confirmed(light, want, sent_at) then
          link.stats.verified = link.stats.verified + 1

          log.info(string.format('%s %s 확인됨 (시도 %d)',
            light.name, want and 'ON' or 'OFF', attempt))

          bus_busy = false

          return true
        end
      end
    else
      socket.sleep(0.5)
    end

    socket.sleep(0.15)
  end

  bus_busy = false

  -- 그 서브디바이스의 상태응답을 한 번도 못 받아본 경우엔 확인이 불가능하다.
  -- 단, 패킷을 실제로 내보낸 적이 있어야 한다.
  -- 연결조차 안 된 상태를 "확인 불가" 로 삼키면 그냥 거짓 성공이다.
  if wrote and not link.status_rx_at[light.subid] then
    log.warn(string.format('%s 확인 불가 (상태응답 없는 기기)', light.name))

    link.states[light.id] = want
    emit_state(light.id, want)

    return true
  end

  link.stats.failed = link.stats.failed + 1

  log.error(string.format('%s %s 실패', light.name, want and 'ON' or 'OFF'))

  -- 실패했으면 실제 상태를 다시 읽어 화면을 되돌린다.
  query_status(light.subid)

  return false
end

-- 밝기 지정 (조광 조명). 명령 후 그 채널 상태를 되물어 확인한다.
local function send_brightness(light, level)
  while bus_busy do socket.sleep(0.05) end
  bus_busy = true

  local packet = protocol.brightness_packet(light.subid, light.channel, level)
  local wrote = false

  for attempt = 1, MAX_ATTEMPTS do
    if link.connected then
      wait_bus_idle()
      local sent_at = now()
      if write_packet(packet) then
        wrote = true
        socket.sleep(SETTLE)
        query_status(light.subid)

        local started = now()
        while now() - started < CONFIRM_TIMEOUT do
          local rx = link.status_rx_at[light.subid]
          if rx and rx > sent_at and link.brightness[light.id] == level then
            link.stats.verified = link.stats.verified + 1
            log.info(string.format('%s 밝기 %d 확인됨 (시도 %d)', light.name, level, attempt))
            bus_busy = false
            return true
          end
          socket.sleep(0.03)
        end
      end
    else
      socket.sleep(0.5)
    end
    socket.sleep(0.15)
  end

  bus_busy = false
  link.stats.failed = link.stats.failed + 1
  log.error(string.format('%s 밝기 %d 실패', light.name, level))
  query_status(light.subid)
  return false
end

-- 난방 설정온도. 월패드처럼 모드ON 을 먼저 보내고 온도를 보낸다.
local function send_setpoint(room, celsius)
  -- 꺼진 조절기는 버스로 아무것도 못 한다. 즉시 포기.
  local h = link.heat[room.id]
  if h and not h.on then
    log.warn(string.format('%s 조절기가 꺼져 있음. 버스로 못 켬', room.name))
    emit_heat(room.id)
    return false
  end

  while bus_busy do socket.sleep(0.05) end
  bus_busy = true

  local mode_pkt = protocol.heat_mode_packet(room.subid, protocol.HEAT_MODE_ON)
  local temp_pkt = protocol.heat_setpoint_packet(room.subid, celsius)
  local wrote = false

  for attempt = 1, MAX_ATTEMPTS do
    if link.connected then
      wait_bus_idle()
      write_packet(mode_pkt)
      socket.sleep(0.2)
      wait_bus_idle()
      local sent_at = now()
      if write_packet(temp_pkt) then
        wrote = true
        socket.sleep(SETTLE)
        query_heat(room.subid)

        local started = now()
        while now() - started < 1.2 do
          local rx = link.heat_rx_at[room.subid]
          local cur = link.heat[room.id]
          if rx and rx > sent_at and cur and cur.setpoint == celsius then
            link.stats.verified = link.stats.verified + 1
            log.info(string.format('%s %d도 확인됨 (시도 %d)', room.name, celsius, attempt))
            bus_busy = false
            return true
          end
          socket.sleep(0.04)
        end
      end
    else
      socket.sleep(0.5)
    end
    socket.sleep(0.2)
  end

  bus_busy = false
  link.stats.failed = link.stats.failed + 1
  log.error(string.format('%s %d도 실패', room.name, celsius))
  query_heat(room.subid)
  return false
end

local function poll_loop()
  while true do
    socket.sleep(POLL_INTERVAL)

    if link.connected and not bus_busy then
      bus_busy = true
      query_all()
      query_all_heat()
      bus_busy = false
    end
  end
end

--------------------------------------------------------------------------
-- SmartThings 드라이버
--------------------------------------------------------------------------

local function light_of(device)
  local id = tonumber(device.device_network_id:match('rs485%-light%-(%d+)'))

  return id and protocol.find_light(id) or nil
end

local function handle_switch(_, device, want)
  local light = light_of(device)

  if not light then
    log.error('알 수 없는 기기: ' .. tostring(device.device_network_id))

    return
  end

  -- 화면은 먼저 움직이고, 실패하면 폴링이 되돌린다.
  if want then
    device:emit_event(capabilities.switch.switch.on())
  else
    device:emit_event(capabilities.switch.switch.off())
  end

  cosock.spawn(function()
    send_command(light, want)
  end, 'cmd-' .. light.id)
end

-- 조광 조명 밝기 (0~100% → 1~10단계)
local function handle_level(_, device, command)
  local light = light_of(device)
  if not light then return end

  local pct = command.args.level
  local level = math.floor(pct / 100 * (protocol.LIGHT_DIM_MAX - protocol.LIGHT_DIM_MIN) + 0.5)
    + protocol.LIGHT_DIM_MIN
  level = math.max(protocol.LIGHT_DIM_MIN, math.min(protocol.LIGHT_DIM_MAX, level))

  device:emit_event(capabilities.switch.switch.on())
  device:emit_event(capabilities.switchLevel.level(pct))

  cosock.spawn(function()
    send_brightness(light, level)
  end, 'level-' .. light.id)
end

local function room_of(device)
  local id = tonumber(device.device_network_id:match('rs485%-heat%-(%d+)'))
  return id and protocol.find_room(id) or nil
end

-- 난방 설정온도
local function handle_setpoint(_, device, command)
  local room = room_of(device)
  if not room then return end

  local target = math.floor(command.args.setpoint + 0.5)
  target = math.max(protocol.HEAT_MIN_C, math.min(protocol.HEAT_MAX_C, target))

  device:emit_event(capabilities.thermostatHeatingSetpoint.heatingSetpoint({ value = target, unit = 'C' }))

  cosock.spawn(function()
    send_setpoint(room, target)
  end, 'setpoint-' .. room.id)
end

local function handle_refresh(_, device)
  local light = light_of(device)
  if light then
    cosock.spawn(function() query_status(light.subid) end, 'refresh')
    return
  end
  local room = room_of(device)
  if room then
    cosock.spawn(function() query_heat(room.subid) end, 'refresh-heat')
  end
end

-- 가스 밸브는 읽기 전용. 열기/닫기 명령이 와도 무시하고 실제 상태로 되돌린다.
local function handle_valve_readonly(_, device)
  log.warn('가스 밸브는 읽기 전용이다. 명령 무시.')
  emit_gas()
end

local function create_devices(driver)
  for _, light in ipairs(protocol.LIGHTS) do
    local network_id = 'rs485-light-' .. light.id
    if not device_by_nid(network_id) then
      log.info('조명 기기 생성: ' .. light.name .. ' (' .. network_id .. ')')
      -- 거실1·2 는 조광. 나머지는 단순 스위치.
      local dimmer = (light.subid == 0x21 and (light.channel == 1 or light.channel == 2))
      driver:try_create_device({
        type = 'LAN',
        device_network_id = network_id,
        label = light.name,
        profile = dimmer and 'rs485-dimmer' or 'rs485-light',
        manufacturer = 'DIY',
        model = 'RS485 Light',
        vendor_provided_label = light.name,
      })
    end
  end

  for _, room in ipairs(protocol.ROOMS) do
    local network_id = 'rs485-heat-' .. room.id
    if not device_by_nid(network_id) then
      driver:try_create_device({
        type = 'LAN',
        device_network_id = network_id,
        label = room.name .. ' 난방',
        profile = 'rs485-heat',
        manufacturer = 'DIY',
        model = 'RS485 Thermostat',
        vendor_provided_label = room.name,
      })
    end
  end

  if not device_by_nid('rs485-gas') then
    driver:try_create_device({
      type = 'LAN',
      device_network_id = 'rs485-gas',
      label = '가스밸브',
      profile = 'rs485-gas',
      manufacturer = 'DIY',
      model = 'RS485 Gas',
      vendor_provided_label = '가스밸브',
    })
  end

  if not device_by_nid('rs485-elevator') then
    driver:try_create_device({
      type = 'LAN',
      device_network_id = 'rs485-elevator',
      label = '전실 엘리베이터 호출',
      profile = 'rs485-elevator',
      manufacturer = 'DIY',
      model = 'RS485 Elevator',
      vendor_provided_label = '전실 엘리베이터 호출',
    })
  end
end

local link_started = false

-- EW11 소켓 스레드는 딱 한 번만, 그리고 드라이버 이벤트루프가 돈 뒤에 시작한다.
-- 모듈 로드 시점에 소켓을 열면 :run() 전이라 VM 이 꼬일 수 있다.
local function start_link(driver)
  if link_started then
    return
  end
  link_started = true
  driver_ref = driver

  load_saved_address(driver)

  log.info(string.format('링크 시작. EW11 %s:%d 로 접속 시도', ew11_host, ew11_port))

  cosock.spawn(receive_loop, 'ew11-rx')
  cosock.spawn(watchdog_loop, 'ew11-watchdog')
  cosock.spawn(poll_loop, 'ew11-poll')

  cosock.spawn(function()
    socket.sleep(2)
    query_all()
    query_all_heat()
  end, 'ew11-initial')
end

local rs485_driver = Driver('rs485-home', {
  discovery = function(driver)
    log.info('discovery(주변검색) 호출됨. 기기 생성 시작')
    driver_ref = driver
    local ok, err = pcall(create_devices, driver)
    if ok then
      log.info('기기 생성 완료')
    else
      log.error('기기 생성 실패: ' .. tostring(err))
    end
    -- 기기가 생겼으니 이제 소켓 링크도 시작 (한 번만)
    pcall(start_link, driver)
  end,

  lifecycle_handlers = {
    init = function(driver, device)
      driver_ref = driver
      pcall(seed_address_from_device, driver, device)
      pcall(start_link, driver)  -- 기기가 이미 있으면 여기서 링크 시작
      local light = light_of(device)
      if light then log.info('조명 초기화: ' .. light.name); return end
      local room = room_of(device)
      if room then log.info('난방 초기화: ' .. room.name); return end
      log.info('기기 초기화: ' .. tostring(device.device_network_id))
    end,

    added = function(driver, device)
      device:online()
    end,

    -- 앱에서 설정을 바꾸면 그 기기 하나에만 온다. 주소는 드라이버 전체가 공유하므로
    -- 어느 기기에서 바꾸든 전체에 적용된다.
    infoChanged = function(driver, device, _, args)
      driver_ref = driver

      local prefs = device.preferences

      if not prefs then
        return
      end

      local old_prefs = (args and args.old_st_store and args.old_st_store.preferences) or {}

      if prefs.ew11Host ~= old_prefs.ew11Host or prefs.ew11Port ~= old_prefs.ew11Port then
        apply_ew11_address(prefs.ew11Host, prefs.ew11Port,
          '설정:' .. tostring(device.label))
      end
    end,
  },

  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = function(driver, device)
        handle_switch(driver, device, true)
      end,
      [capabilities.switch.commands.off.NAME] = function(driver, device)
        handle_switch(driver, device, false)
      end,
    },

    [capabilities.switchLevel.ID] = {
      [capabilities.switchLevel.commands.setLevel.NAME] = handle_level,
    },

    [capabilities.thermostatHeatingSetpoint.ID] = {
      [capabilities.thermostatHeatingSetpoint.commands.setHeatingSetpoint.NAME] = handle_setpoint,
    },

    [capabilities.valve.ID] = {
      [capabilities.valve.commands.open.NAME] = handle_valve_readonly,
      [capabilities.valve.commands.close.NAME] = handle_valve_readonly,
    },

    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = handle_refresh,
    },

    [capabilities.momentary.ID] = {
      [capabilities.momentary.commands.push.NAME] = function(_, device)
        elevator_call_pending = true
        log.info('엘리베이터: 호출 버튼 눌림 -> 다음 조회 대기')
      end,
    },
  },
})

-- 링크는 discovery/init 에서 lazy 하게 시작한다. 여기선 이벤트루프만 돈다.
rs485_driver:run()
