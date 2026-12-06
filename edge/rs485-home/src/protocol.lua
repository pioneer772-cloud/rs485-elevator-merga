--- RS485 조명 프로토콜.
---
--- 소켓이나 SmartThings 에 의존하지 않는 순수 로직만 둔다.
--- 허브 없이 로컬 Lua 로 테스트할 수 있어야 하기 때문이다.
---
--- 프레임 구조 (실제 버스 캡처로 확인)
---
---   F7 <device> <subid> <cmd> <len> <payload...> <xor> <sum>
---
---   xor = XOR(frame[1 .. n-2]) == frame[n-1]
---   sum = SUM(frame[1 .. n-1]) == frame[n]      (Lua 는 1-based)

local protocol = {}

protocol.LIGHT_DEVICE = 0x0E

--- payload[channel] 이 그대로 그 채널의 상태다. (payload 는 0-based)
---
---   조광 채널(0x21 의 1, 2) : 꺼짐 0x02 / 켜짐 0x12~0xA2 (하위 니블 2, 상위 니블=밝기)
---   그 외 채널              : 꺼짐 0x00 / 켜짐 0x01
---
--- 주의: 켜짐 판정에 0x80 비트를 쓰면 안 된다.
---       밝기를 낮추면 0x12~0x72 가 되어 0x80 비트가 없어서 꺼짐으로 오판한다.
---       (실기기에서 실제로 났던 버그. Node 쪽은 이미 수정됨.)
protocol.LIGHT_DIM_MIN = 0x1
protocol.LIGHT_DIM_MAX = 0xA

function protocol.light_is_on(value)
  if value == nil then
    return nil
  end

  return (value & 0xF0) ~= 0 or (value & 0x0F) == 0x01
end

--- 조광 채널의 밝기 단계(1~10). 조광이 아니면 nil.
function protocol.light_brightness(value)
  if value == nil or (value & 0x0F) ~= 0x02 then
    return nil
  end

  return (value >> 4) & 0x0F
end

protocol.LIGHTS = {
  { id = 1,  group = '거실', name = '거실 1', subid = 0x21, channel = 1 },
  { id = 2,  group = '거실', name = '거실 2', subid = 0x21, channel = 2 },
  { id = 3,  group = '거실', name = '거실 3', subid = 0x21, channel = 3 },
  { id = 4,  group = '거실', name = '거실 4', subid = 0x21, channel = 4 },
  { id = 5,  group = '거실', name = '거실 5', subid = 0x21, channel = 5 },
  { id = 6,  group = '복도', name = '복도',   subid = 0x21, channel = 6 },
  { id = 7,  group = '침실', name = '침실 1', subid = 0x12, channel = 1 },
  { id = 8,  group = '침실', name = '침실 2', subid = 0x13, channel = 1 },
  { id = 9,  group = '침실', name = '침실 3', subid = 0x14, channel = 1 },
  { id = 10, group = '침실', name = '침실 4', subid = 0x15, channel = 1 },
}

--- 각방 난방. 조명과 같은 프레임 규칙, device 만 다르다 (0x35).
--- 온도는 BCD. 모드 0x01=켜짐 / 0x02=꺼짐 (읽기 전용, 버스로 못 바꿈).
protocol.HEAT_DEVICE = 0x35
protocol.HEAT_MODE_ON = 0x01
protocol.HEAT_MODE_OFF = 0x02
protocol.HEAT_MIN_C = 5
protocol.HEAT_MAX_C = 40

protocol.ROOMS = {
  { id = 1, name = '거실',   subid = 0x11 },
  { id = 2, name = '침실 1', subid = 0x12 },
  { id = 3, name = '침실 2', subid = 0x13 },
  { id = 4, name = '침실 3', subid = 0x14 },
  { id = 5, name = '침실 4', subid = 0x15 },
}

--- 가스밸브 (읽기 전용). 0x02=열림(실기기 확인). 잠김 값은 미확인.
protocol.GAS_DEVICE = 0x12
protocol.GAS_SUBID = 0x01
protocol.GAS_OPEN = 0x02

function protocol.from_bcd(value)
  return ((value >> 4) & 0x0F) * 10 + (value & 0x0F)
end

function protocol.to_bcd(value)
  return (((value // 10) << 4) | (value % 10)) & 0xFF
end

function protocol.heat_subids()
  local list = {}
  for _, room in ipairs(protocol.ROOMS) do
    list[#list + 1] = room.subid
  end
  return list
end

function protocol.find_room(id)
  for _, room in ipairs(protocol.ROOMS) do
    if room.id == id then
      return room
    end
  end
  return nil
end

function protocol.subids()
  local seen, list = {}, {}

  for _, light in ipairs(protocol.LIGHTS) do
    if not seen[light.subid] then
      seen[light.subid] = true
      list[#list + 1] = light.subid
    end
  end

  return list
end

function protocol.find_light(id)
  for _, light in ipairs(protocol.LIGHTS) do
    if light.id == id then
      return light
    end
  end

  return nil
end

--- 바이트 배열 -> 소켓에 쓸 문자열
function protocol.to_string(bytes)
  local chars = {}

  for index, value in ipairs(bytes) do
    chars[index] = string.char(value)
  end

  return table.concat(chars)
end

function protocol.to_hex(bytes)
  local parts = {}

  for index, value in ipairs(bytes) do
    parts[index] = string.format('%02X', value)
  end

  return table.concat(parts, ' ')
end

--- 헤드 바이트열에 xor / sum 을 붙여 완성한다.
function protocol.seal(head)
  local bytes = {}

  for index, value in ipairs(head) do
    bytes[index] = value
  end

  local xor = 0

  for _, value in ipairs(bytes) do
    xor = xor ~ value
  end

  bytes[#bytes + 1] = xor

  local sum = 0

  for _, value in ipairs(bytes) do
    sum = (sum + value) & 0xFF
  end

  bytes[#bytes + 1] = sum

  return bytes
end

function protocol.checksum_ok(frame)
  local n = #frame

  if n < 7 then
    return false
  end

  local xor = 0

  for index = 1, n - 2 do
    xor = xor ~ frame[index]
  end

  if xor ~= frame[n - 1] then
    return false
  end

  local sum = 0

  for index = 1, n - 1 do
    sum = (sum + frame[index]) & 0xFF
  end

  return sum == frame[n]
end

function protocol.light_packet(subid, channel, on)
  return protocol.seal({
    0xF7,
    protocol.LIGHT_DEVICE,
    subid,
    0x41,
    0x03,
    channel,
    on and 0x01 or 0x00,
    0x00,
  })
end

function protocol.status_query(subid)
  return protocol.seal({ 0xF7, protocol.LIGHT_DEVICE, subid, 0x01, 0x00 })
end

--- 밝기 지정. 명령은 하위 니블 1, 결과 상태는 하위 니블 2.
--- level 1~10. 0 이면 끄기.
function protocol.brightness_packet(subid, channel, level)
  return protocol.seal({
    0xF7,
    protocol.LIGHT_DEVICE,
    subid,
    0x41,
    0x03,
    channel,
    ((level & 0x0F) << 4) | 0x01,
    0x00,
  })
end

--- 난방 조회
function protocol.heat_query(subid)
  return protocol.seal({ 0xF7, protocol.HEAT_DEVICE, subid, 0x01, 0x00 })
end

--- 난방 모드 설정 (월패드는 온도 바꾸기 전 항상 이걸 먼저 보낸다)
function protocol.heat_mode_packet(subid, mode)
  return protocol.seal({ 0xF7, protocol.HEAT_DEVICE, subid, 0x43, 0x01, mode })
end

--- 난방 설정온도 (BCD)
function protocol.heat_setpoint_packet(subid, celsius)
  return protocol.seal({
    0xF7, protocol.HEAT_DEVICE, subid, 0x44, 0x02, protocol.to_bcd(celsius), 0x00,
  })
end

--- 버퍼(바이트 배열)에서 온전한 프레임들을 잘라낸다.
---
--- 체크섬이 깨진 프레임을 그대로 소비하면 길이필드를 오독한 만큼
--- 뒤따라오는 정상 프레임까지 같이 먹어버린다. 1바이트만 버리고 재동기한다.
---
--- @return frames, rest, bad_checksums
function protocol.extract_frames(buffer)
  local frames = {}
  local bad = 0
  local pos = 1

  while true do
    -- 0xF7 로 동기
    while pos <= #buffer and buffer[pos] ~= 0xF7 do
      pos = pos + 1
    end

    if #buffer - pos + 1 < 5 then
      break
    end

    local length = 5 + buffer[pos + 4] + 2

    if length < 7 or length > 64 then
      pos = pos + 1
    elseif #buffer - pos + 1 < length then
      break
    else
      local frame = {}

      for index = 0, length - 1 do
        frame[index + 1] = buffer[pos + index]
      end

      if protocol.checksum_ok(frame) then
        frames[#frames + 1] = frame
        pos = pos + length
      else
        bad = bad + 1
        pos = pos + 1
      end
    end
  end

  local rest = {}

  for index = pos, #buffer do
    rest[#rest + 1] = buffer[index]
  end

  return frames, rest, bad
end

--- 조명 상태응답이면 { subid = .., states = { [light.id] = bool|nil } } 를 준다.
--- 아니면 nil.
function protocol.parse_light_status(frame)
  if #frame < 7
    or frame[1] ~= 0xF7
    or frame[2] ~= protocol.LIGHT_DEVICE
    or frame[4] ~= 0x81
  then
    return nil
  end

  local subid = frame[3]
  local length = frame[5]

  -- payload 는 0-based 로 다룬다. payload[0] 은 frame[6].
  local function payload_at(index)
    if index < 0 or index >= length then
      return nil
    end

    return frame[6 + index]
  end

  local states = {}
  local brightness = {}
  local matched = false

  for _, light in ipairs(protocol.LIGHTS) do
    if light.subid == subid then
      matched = true

      local value = payload_at(light.channel)

      -- payload 가 채널 수보다 짧으면(고장난 서브디바이스 등) 모른다고 둔다.
      -- false 로 적어버리면 "꺼짐" 이라고 단정하는 셈이다.
      states[light.id] = protocol.light_is_on(value)
      brightness[light.id] = protocol.light_brightness(value)
    end
  end

  if not matched then
    return nil
  end

  return { subid = subid, states = states, brightness = brightness, length = length }
end

--- 난방 상태응답이면 { subid, room_id, mode, on, setpoint, current } 를 준다.
--- 81(조회응답) / C3(모드응답) / C4(온도응답) 셋 다 같은 7바이트를 싣는다.
function protocol.parse_heat_status(frame)
  if #frame < 12
    or frame[1] ~= 0xF7
    or frame[2] ~= protocol.HEAT_DEVICE
    or frame[5] ~= 0x07
  then
    return nil
  end

  local cmd = frame[4]
  if cmd ~= 0x81 and cmd ~= 0xC3 and cmd ~= 0xC4 then
    return nil
  end

  local subid = frame[3]
  local room
  for _, r in ipairs(protocol.ROOMS) do
    if r.subid == subid then room = r end
  end
  if not room then
    return nil
  end

  -- payload: 00 <mode> <setpoint BCD> 00 <current BCD> 00 00
  local mode = frame[7]
  local on = (mode == protocol.HEAT_MODE_ON)

  return {
    subid = subid,
    room_id = room.id,
    mode = mode,
    on = on,
    setpoint = protocol.from_bcd(frame[8]),
    -- 꺼지면 센서도 꺼져 0 이 온다. 0도가 아니라 모르는 것이다.
    current = on and protocol.from_bcd(frame[10]) or nil,
  }
end

--- 가스 상태응답이면 { open = bool|nil, raw } 를 준다. (읽기 전용)
function protocol.parse_gas_status(frame)
  if #frame < 8
    or frame[1] ~= 0xF7
    or frame[2] ~= protocol.GAS_DEVICE
    or frame[3] ~= protocol.GAS_SUBID
    or frame[4] ~= 0x81
    or frame[5] < 2
  then
    return nil
  end

  local raw = frame[7]
  local open
  if raw == protocol.GAS_OPEN then
    open = true
  else
    -- 잠김 값을 아직 모른다. 열림 외에는 단정하지 않는다.
    open = nil
  end

  return { open = open, raw = raw }
end

-- 엘리베이터 (0x33) -----------------------------------------------------
--
-- 능동 호출(0x41)과 조회 무관 응답 스팸은 이 단지 다른 동에서 실패했다
-- (PROTOCOL-SPEC.md 7절). 성공한 방식은 월패드의 조회(QUERY)에 맞춰
-- 그 자리에서 슬레이브처럼 응답하는 것 — 능동적으로 명령을 꽂지 않는다.

protocol.ELEVATOR_DEVICE = 0x33

protocol.ELEVATOR_QUERY = { 0xF7, 0x33, 0x01, 0x01, 0x00, 0xC4, 0xF0 }
protocol.ELEVATOR_IDLE  = { 0xF7, 0x33, 0x01, 0x81, 0x03, 0x00, 0x05, 0x00, 0x42, 0xF6 }
protocol.ELEVATOR_PRESS = { 0xF7, 0x33, 0x01, 0x81, 0x03, 0x00, 0x05, 0x04, 0x46, 0xFE }

local function frames_equal(a, b)
  if #a ~= #b then
    return false
  end

  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end

  return true
end

--- 월패드가 보낸 프레임이 엘리베이터 조회인지.
function protocol.is_elevator_query(frame)
  return frames_equal(frame, protocol.ELEVATOR_QUERY)
end

return protocol
