--- protocol.lua 단위 테스트.
---
--- 골든 데이터는 전부 실제 버스에서 캡처한 프레임이다.
--- 허브 없이 돌린다:  lua test/test_protocol.lua

package.path = 'src/?.lua;' .. package.path

local p = require('protocol')

local passed, failed = 0, 0

local function check(name, ok, detail)
  if ok then
    passed = passed + 1
    print(string.format('  PASS  %s', name))
  else
    failed = failed + 1
    print(string.format('  FAIL  %s   %s', name, detail or ''))
  end
end

local function bytes(hex)
  local out = {}

  for token in hex:gmatch('%S+') do
    out[#out + 1] = tonumber(token, 16)
  end

  return out
end

print('\n== 체크섬: 실제 캡처 프레임 295개가 100% 따르던 규칙 ==')

-- 버스에서 그대로 받은 프레임들
local CAPTURED = {
  'F7 33 01 01 00 C4 F0',
  'F7 33 01 81 03 00 05 00 42 F6',
  'F7 12 01 01 00 E5 F0',
  'F7 12 01 81 02 02 02 67 F8',
  'F7 12 02 01 00 E6 F2',
  'F7 0E 21 81 07 00 02 02 00 00 00 00 5E 10',
  'F7 0E 12 81 02 00 00 68 02',
  'F7 0E 13 81 01 00 6A 04',
  'F7 0E 14 81 02 00 00 6E 0A',
  'F7 0E 15 81 02 00 00 6F 0C',
}

for _, hex in ipairs(CAPTURED) do
  check('checksum_ok  ' .. hex, p.checksum_ok(bytes(hex)))
end

check('checksum 깨진 프레임 거부',
  not p.checksum_ok(bytes('F7 0E 21 81 07 00 02 02 00 00 00 00 5E 11')))

print('\n== 명령 패킷 생성: 사용자가 준 실제 패킷과 바이트 단위 일치 ==')

-- 사용자가 월패드에서 캡처해 준 값
local COMMANDS = {
  { 0x12, 1, true,  'F7 0E 12 41 03 01 01 00 A9 06', '침실1 ON' },
  { 0x12, 1, false, 'F7 0E 12 41 03 01 00 00 A8 04', '침실1 OFF' },
  { 0x13, 1, true,  'F7 0E 13 41 03 01 01 00 A8 06', '침실2 ON' },
  { 0x13, 1, false, 'F7 0E 13 41 03 01 00 00 A9 06', '침실2 OFF' },
  { 0x14, 1, true,  'F7 0E 14 41 03 01 01 00 AF 0E', '침실3 ON' },
  { 0x14, 1, false, 'F7 0E 14 41 03 01 00 00 AE 0C', '침실3 OFF' },
  { 0x15, 1, true,  'F7 0E 15 41 03 01 01 00 AE 0E', '침실4 ON' },
  { 0x15, 1, false, 'F7 0E 15 41 03 01 00 00 AF 0E', '침실4 OFF' },
  -- 우리 Node 구현이 실제로 쏴서 조명이 반응한 패킷들
  { 0x21, 3, true,  'F7 0E 21 41 03 03 01 00 98 06', '거실3 ON' },
  { 0x21, 3, false, 'F7 0E 21 41 03 03 00 00 99 06', '거실3 OFF' },
  { 0x21, 2, true,  'F7 0E 21 41 03 02 01 00 99 06', '거실2 ON' },
  { 0x21, 6, false, 'F7 0E 21 41 03 06 00 00 9C 0C', '복도 OFF' },
}

for _, case in ipairs(COMMANDS) do
  local subid, channel, on, expected, label = table.unpack(case)
  local got = p.to_hex(p.light_packet(subid, channel, on))

  check(label, got == expected, string.format('기대 %s / 실제 %s', expected, got))
end

print('\n== 상태조회 패킷 ==')

check('0x21 조회', p.to_hex(p.status_query(0x21)) == 'F7 0E 21 01 00 D9 00')
check('0x12 조회', p.to_hex(p.status_query(0x12)) == 'F7 0E 12 01 00 EA 02')
check('0x13 조회', p.to_hex(p.status_query(0x13)) == 'F7 0E 13 01 00 EB 04')
check('0x14 조회', p.to_hex(p.status_query(0x14)) == 'F7 0E 14 01 00 EC 06')
check('0x15 조회', p.to_hex(p.status_query(0x15)) == 'F7 0E 15 01 00 ED 08')

print('\n== 상태 해석: 오늘 off-by-one 버그가 났던 지점 ==')

-- 전부 꺼짐 (실측)
local all_off = p.parse_light_status(bytes('F7 0E 21 81 07 00 02 02 00 00 00 00 5E 10'))
check('0x21 전부 꺼짐', all_off ~= nil
  and all_off.states[1] == false and all_off.states[2] == false
  and all_off.states[3] == false and all_off.states[4] == false
  and all_off.states[5] == false and all_off.states[6] == false)

-- 거실1·2 켜짐 (payload 00 A2 A2 00 00 00 00 실측)
local dimmers_on = p.parse_light_status(p.seal(
  bytes('F7 0E 21 81 07 00 A2 A2 00 00 00 00')))
check('0x21 거실1·2 켜짐 (0xA2 -> 0x80 비트)',
  dimmers_on.states[1] == true and dimmers_on.states[2] == true
  and dimmers_on.states[3] == false)

-- 거실3만 켜짐: payload[3] = 0x01  ← 밀리면 payload[2] 를 읽어 실패한다
local ch3_on = p.parse_light_status(p.seal(
  bytes('F7 0E 21 81 07 00 02 02 01 00 00 00')))
check('0x21 거실3만 켜짐 (인덱스 안 밀림)',
  ch3_on.states[3] == true
  and ch3_on.states[1] == false and ch3_on.states[2] == false
  and ch3_on.states[4] == false and ch3_on.states[5] == false
  and ch3_on.states[6] == false)

-- 복도(채널 6) = payload[6], payload 마지막 바이트
local ch6_on = p.parse_light_status(p.seal(
  bytes('F7 0E 21 81 07 00 02 02 00 00 00 01')))
check('0x21 복도(ch6) = payload[6]',
  ch6_on.states[6] == true and ch6_on.states[5] == false)

-- 침실1 (실측: 꺼짐 00 00 / 켜짐 00 01)
local bed1_off = p.parse_light_status(bytes('F7 0E 12 81 02 00 00 68 02'))
check('침실1 꺼짐', bed1_off.states[7] == false)

local bed1_on = p.parse_light_status(p.seal(bytes('F7 0E 12 81 02 00 01')))
check('침실1 켜짐', bed1_on.states[7] == true)

-- 침실2: 고장 상태에서 payload 가 1바이트로 짧게 온다 (실측)
local bed2_short = p.parse_light_status(bytes('F7 0E 13 81 01 00 6A 04'))
check('침실2 payload 짧으면 상태 모름(nil)',
  bed2_short ~= nil and bed2_short.states[8] == nil,
  '꺼짐(false)으로 단정하면 안 된다')

-- 조명이 아닌 프레임은 무시
check('0x33 디바이스 프레임 무시',
  p.parse_light_status(bytes('F7 33 01 81 03 00 05 00 42 F6')) == nil)
check('조회 프레임(0x01)은 상태응답 아님',
  p.parse_light_status(bytes('F7 0E 21 01 00 D9 00')) == nil)

print('\n== 프레임 추출 / 재동기 ==')

local stream = {}
for _, hex in ipairs({
  'F7 0E 21 81 07 00 02 02 00 00 00 00 5E 10',
  'F7 12 01 01 00 E5 F0',
  'F7 0E 12 81 02 00 00 68 02',
}) do
  for _, b in ipairs(bytes(hex)) do stream[#stream + 1] = b end
end

local frames, rest, bad = p.extract_frames(stream)
check('연속 3프레임 분리', #frames == 3 and #rest == 0 and bad == 0,
  string.format('frames=%d rest=%d bad=%d', #frames, #rest, bad))

-- 앞에 쓰레기, 뒤에 잘린 프레임
local noisy = { 0x00, 0xFF, 0x3C }
for _, b in ipairs(bytes('F7 12 01 01 00 E5 F0')) do noisy[#noisy + 1] = b end
for _, b in ipairs({ 0xF7, 0x0E, 0x21 }) do noisy[#noisy + 1] = b end

local frames2, rest2 = p.extract_frames(noisy)
check('앞 쓰레기 버리고 뒤 잘린 조각은 남김', #frames2 == 1 and #rest2 == 3,
  string.format('frames=%d rest=%d', #frames2, #rest2))

-- 체크섬 깨진 프레임이 뒤 프레임을 먹지 않아야 한다
local corrupt = bytes('F7 0E 21 81 07 00 02 02 00 00 00 00 5E 11')
for _, b in ipairs(bytes('F7 0E 12 81 02 00 00 68 02')) do corrupt[#corrupt + 1] = b end

local frames3, _, bad3 = p.extract_frames(corrupt)
check('깨진 프레임 뒤의 정상 프레임 살아남음',
  #frames3 == 1 and bad3 >= 1 and frames3[1][3] == 0x12,
  string.format('frames=%d bad=%d', #frames3, bad3))

print('\n== 조명 테이블 ==')

check('조명 10개', #p.LIGHTS == 10)
check('서브디바이스 5종', #p.subids() == 5)
check('find_light(6) = 복도', p.find_light(6).name == '복도')
check('find_light(99) = nil', p.find_light(99) == nil)

print('\n== 밝기: 오늘 실기기에서 난 버그 지점 ==')

-- 조광 전 구간 (실측 payload)
check('0x02 조광 꺼짐', p.light_is_on(0x02) == false)
check('0x12 최소밝기 = 켜짐 (예전 &0x81 은 꺼짐으로 오판)', p.light_is_on(0x12) == true)
check('0x12 밝기 1단계', p.light_brightness(0x12) == 1)
check('0x52 밝기 5단계', p.light_brightness(0x52) == 5)
check('0x62 밝기 6단계 (0x80 비트 없음)', p.light_is_on(0x62) == true and p.light_brightness(0x62) == 6)
check('0xA2 밝기 10단계(최대)', p.light_brightness(0xA2) == 10)
check('0x01 일반 켜짐은 밝기 아님', p.light_is_on(0x01) == true and p.light_brightness(0x01) == nil)

-- 조광 조명 상태응답 파싱 (거실1 최소밝기 payload)
local dim1 = p.parse_light_status(p.seal(bytes('F7 0E 21 81 07 00 12 02 00 00 00 00')))
check('거실1 최소밝기 파싱', dim1.states[1] == true and dim1.brightness[1] == 1)
check('거실2 꺼짐(0x02): 조광채널로 인식, 밝기 0', dim1.states[2] == false and dim1.brightness[2] == 0)

print('\n== 밝기 명령 패킷: 월패드 실측값과 일치 ==')
local BR = {
  { 0x21, 1, 0x6, 'F7 0E 21 41 03 01 61 00 FA C6', '거실1 밝기6' },
  { 0x21, 1, 0x7, 'F7 0E 21 41 03 01 71 00 EA C6', '거실1 밝기7' },
  { 0x21, 1, 0x8, 'F7 0E 21 41 03 01 81 00 1A 06', '거실1 밝기8' },
  { 0x21, 1, 0x9, 'F7 0E 21 41 03 01 91 00 0A 06', '거실1 밝기9' },
  { 0x21, 1, 0xA, 'F7 0E 21 41 03 01 A1 00 3A 46', '거실1 밝기10' },
}
for _, c in ipairs(BR) do
  local subid, ch, lv, expected, label = table.unpack(c)
  check(label, p.to_hex(p.brightness_packet(subid, ch, lv)) == expected)
end

print('\n== 난방: BCD 온도 왕복 ==')
check('from_bcd(0x20)=20', p.from_bcd(0x20) == 20)
check('from_bcd(0x05)=5', p.from_bcd(0x05) == 5)
check('to_bcd(20)=0x20', p.to_bcd(20) == 0x20)
check('to_bcd(27)=0x27', p.to_bcd(27) == 0x27)
check('BCD 왕복 5~40', (function()
  for t = 5, 40 do
    if p.from_bcd(p.to_bcd(t)) ~= t then return false end
  end
  return true
end)())

print('\n== 난방 패킷: 캡처한 월패드 제어 프레임과 일치 ==')
local HEAT = {
  { p.heat_setpoint_packet(0x11, 20), 'F7 35 11 44 02 20 00 B5 58', '거실 20도' },
  { p.heat_setpoint_packet(0x12, 20), 'F7 35 12 44 02 20 00 B6 5A', '침실1 20도' },
  { p.heat_setpoint_packet(0x14, 20), 'F7 35 14 44 02 20 00 B0 56', '침실3 20도' },
  { p.heat_mode_packet(0x11, 0x01),   'F7 35 11 43 01 01 90 12',     '거실 모드ON' },
  { p.heat_mode_packet(0x14, 0x01),   'F7 35 14 43 01 01 95 1A',     '침실3 모드ON' },
  { p.heat_query(0x11),               'F7 35 11 01 00 D2 10',        '거실 조회' },
}
for _, c in ipairs(HEAT) do
  check(c[3], p.to_hex(c[1]) == c[2])
end

print('\n== 난방 상태 파싱: 실측 프레임 ==')
local h1 = p.parse_heat_status(bytes('F7 35 11 81 07 00 01 27 00 25 00 00 56 68'))
check('거실 켜짐 설정27 현재25', h1 and h1.on == true and h1.setpoint == 27 and h1.current == 25)
local h2 = p.parse_heat_status(bytes('F7 35 15 81 07 00 01 05 00 25 00 00 70 64'))
check('침실4 켜짐 설정5', h2.on == true and h2.setpoint == 5 and h2.current == 25)
local h3 = p.parse_heat_status(bytes('F7 35 15 81 07 00 02 05 00 00 00 00 56 26'))
check('침실4 꺼짐 → 현재온도 nil(0 아님)', h3.on == false and h3.current == nil)
local hc = p.parse_heat_status(bytes('F7 35 11 C4 07 00 01 27 00 25 00 00 13 68'))
check('C4 온도응답도 파싱', hc and hc.setpoint == 27)
check('조명 프레임은 난방 아님', p.parse_heat_status(bytes('F7 0E 21 81 07 00 02 02 00 00 00 00 5E 10')) == nil)

print('\n== 가스: 읽기 전용 ==')
local g = p.parse_gas_status(bytes('F7 12 01 81 02 02 02 67 F8'))
check('가스 payload 0x02 = 열림', g and g.open == true and g.raw == 0x02)
check('가스 조회프레임은 상태 아님', p.parse_gas_status(bytes('F7 12 01 01 00 E5 F0')) == nil)

print('\n== 방/난방 테이블 ==')
check('방 5개', #p.ROOMS == 5)
check('난방 subid 5종', #p.heat_subids() == 5)
check('find_room(1)=거실', p.find_room(1).name == '거실')

print(string.format('\n결과: %d 통과 / %d 실패\n', passed, failed))

os.exit(failed == 0 and 0 or 1)
