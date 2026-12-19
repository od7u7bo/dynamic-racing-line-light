-- ═══════════════════════════════════════════════════════════════════════════
--  Dynamic Racing Line – racing line with brake / coast / throttle zones (CSP Lua app)
--
--  • Uses the track's own AI line (ai/fast_lane.ai) – works on every track that has AI.
--  • For every point it computes the highest possible speed (corner radius, grip,
--    downforce, braking distance, gradient).
--  • Colours are computed live for YOUR current speed: red = brake, yellow = coast /
--    at the limit, green = throttle.
--  • Self-calibrating: it measures how hard your car really brakes, corners and
--    accelerates and stores that per car.
-- ═══════════════════════════════════════════════════════════════════════════

local cfg = ac.storage({ showSettings = false, showGear = false, gripAdj = 1.0, brakeAdj = 1.0, ahead = 450, width = 1.2, blockSize = 0.7, alpha75 = 0.75, bright = 3.0, rise = true, enabled = true, bar = true, showTimer = true, preset = 1, contrast = 1.0 })

-- Neutral starting values (roughly a GT car) – replaced by measured values after calibration
local CAR = { mass = 1250, ClA = 2.4, CdA = 0.9, mu = 1.35, power = 400000 * 0.9, driveShare = 0.58 }
local G, RHO = 9.81, 1.2

local pts, n, ds, cum, len = {}, 0, {}, {}, 0
local nx, nz, curv, vlim = {}, {}, {}, {}
local status, dirty, lapEst = 'Loading track …', true, 0
local profileReady = false   -- a profile has been computed at least once
local idx, lastFull, fullT = 1, -1, 0
local info = { target = 0, you = 0, brakeIn = -1 }
local clock = 0
local camPos = vec3(0, 0, 0)
local carAbs = 0
local trackName = ''
local tcum = {}
local lap = { clock = 0, theo0 = -1, prevAbs = -1, pred = -1, last = -1, prevPred = -1, trend = 0 }

-- ── Track loading ──
local function parseFastLane(data)
  local ffi = require('ffi')
  local size = #data
  local buf = ffi.new('uint8_t[?]', size)
  ffi.copy(buf, data, size)
  local count = ffi.cast('const int32_t*', buf + 4)[0]
  if count < 50 or 16 + 20 * count > size then return nil end
  local out = {}
  for i = 0, count - 1, 2 do
    local f = ffi.cast('const float*', buf + 16 + 20 * i)
    out[#out + 1] = { f[0], f[1], f[2] }
  end
  return out
end

local function loadTrack()
  local trackId = ''
  pcall(function() trackId = string.lower(ac.getTrackID() or '') end)
  local ok, res = pcall(function()
    local dir = ac.getFolder(ac.FolderID.ContentTracks) .. '/' .. ac.getTrackID()
    local layout = ''
    pcall(function() layout = ac.getTrackLayout() or '' end)
    local paths = {}
    if layout ~= '' then paths[#paths + 1] = dir .. '/' .. layout .. '/ai/fast_lane.ai' end
    paths[#paths + 1] = dir .. '/ai/fast_lane.ai'
    for _, p in ipairs(paths) do
      local data = io.load(p)
      if data and #data > 16 then
        local r = parseFastLane(data)
        if r then return r end
      end
    end
    return nil
  end)
  trackName = trackId
  if ok and res then
    pts = res
    status = 'ok'
  else
    pts = {}
    status = 'This track has no AI line (ai/fast_lane.ai) – nothing to show.'
  end
  n = #pts
end

local function wrap(a)
  while a > math.pi do a = a - 2 * math.pi end
  while a < -math.pi do a = a + 2 * math.pi end
  return a
end
local function at(i) return ((i - 1) % n) + 1 end

local function prepareGeometry()
  len = 0
  for i = 1, n do
    local a, b = pts[i], pts[at(i + 1)]
    local d = math.sqrt((b[1] - a[1]) ^ 2 + (b[2] - a[2]) ^ 2 + (b[3] - a[3]) ^ 2)
    ds[i] = math.max(0.05, d)
    cum[i] = len
    len = len + ds[i]
    local dx, dz = b[1] - a[1], b[3] - a[3]
    local l = math.max(1e-4, math.sqrt(dx * dx + dz * dz))
    nx[i], nz[i] = -dz / l, dx / l
  end
  local head = {}
  for i = 1, n do
    local a, b = pts[at(i - 2)], pts[at(i + 2)]
    head[i] = math.atan2(b[3] - a[3], b[1] - a[1])
  end
  local raw = {}
  for i = 1, n do
    local L = 0
    for j = -4, 3 do L = L + ds[at(i + j)] end
    raw[i] = math.abs(wrap(head[at(i + 4)] - head[at(i - 4)])) / L
  end
  for i = 1, n do
    local s = 0
    for j = -2, 2 do s = s + raw[at(i + j)] end
    curv[i] = s / 5
  end
end

-- ═════════ Selbst-Kalibrierung ═════════
local NB = 16
local function binOf(v) local kmh = v * 3.6; if kmh < 40 then return nil end return math.min(NB, math.floor((kmh - 40) / 20) + 1) end
local function binV(b) return (40 + (b - 0.5) * 20) / 3.6 end
local cal = { id = 'auto', bb = {}, lb = {}, ab = {}, bev = {} }
local calStore = {}            -- all cars: id -> {bb, lb, ab, bev}
local fitB, fitL = nil, nil    -- {A, C}: a(v) = A + C·v²

local function calFile()
  local p = nil
  pcall(function() if __dirname then p = __dirname .. '/calibration.txt' end end)
  if not p then pcall(function() p = ac.getFolder(ac.FolderID.Root) .. '/apps/lua/DynamicRacingLine/calibration.txt' end) end
  return p
end
local function ser(t) local o = {} for b = 1, NB do if t[b] then o[#o + 1] = b .. '=' .. string.format('%.3f', t[b]) end end return table.concat(o, ',') end
local function deser(str) local t = {} for b, v in string.gmatch(str or '', '(%d+)=([%d%.%-]+)') do t[tonumber(b)] = tonumber(v) end return t end
local function serEv(t)
  local o = {}
  for b = 1, NB do
    local l = t[b]
    if l and #l > 0 then
      local vs = {}
      for k = 1, #l do vs[k] = string.format('%.2f', l[k]) end
      o[#o + 1] = b .. '=' .. table.concat(vs, ';')
    end
  end
  return table.concat(o, ',')
end
local function deserEv(str)
  local t = {}
  for b, vs in string.gmatch(str or '', '(%d+)=([%d%.;]+)') do
    local l = {}
    for v in string.gmatch(vs, '[%d%.]+') do l[#l + 1] = tonumber(v) end
    t[tonumber(b)] = l
  end
  return t
end
local function calSave()
  calStore[cal.id] = { bb = cal.bb, lb = cal.lb, ab = cal.ab, bev = cal.bev }
  local lines = {}
  for id, c in pairs(calStore) do lines[#lines + 1] = id .. '|' .. ser(c.bb) .. '|' .. ser(c.lb) .. '|' .. ser(c.ab) .. '|' .. serEv(c.bev or {}) end
  pcall(function() io.save(calFile(), table.concat(lines, '\n')) end)
end
local function calLoad()
  pcall(function()
    local data = io.load(calFile())
    if data then
      for line in string.gmatch(data, '[^\n]+') do
        local id, b, l, a, e = string.match(line, '^([^|]*)|([^|]*)|([^|]*)|([^|]*)|?([^|]*)$')
        if id then calStore[id] = { bb = deser(b), lb = deser(l), ab = deser(a), bev = deserEv(e) } end
      end
    end
  end)
  pcall(function() cal.id = ac.getCarID(0) or 'auto' end)
  local c = calStore[cal.id]
  if c then cal.bb, cal.lb, cal.ab, cal.bev = c.bb, c.lb, c.ab, c.bev or {} end
end

local function fit(t, minBins, shape)
  local nb, s0, s1, s2, y0, y1 = 0, 0, 0, 0, 0, 0
  local lo, hi = 99, 0
  for b = 1, NB do
    if t[b] then
      local x = binV(b) ^ 2
      nb = nb + 1; s0 = s0 + 1; s1 = s1 + x; s2 = s2 + x * x; y0 = y0 + t[b]; y1 = y1 + t[b] * x
      lo = math.min(lo, b); hi = math.max(hi, b)
    end
  end
  if nb < minBins then return nil end
  local det = s0 * s2 - s1 * s1
  local A, C
  if hi - lo >= 2 and math.abs(det) > 1e-9 then
    C = (s0 * y1 - s1 * y0) / det
    A = (y0 - C * s1) / s0
  end
  if not C or C < 0 then
    -- not enough speed range measured: keep the measured level, take the aero shape from the model
    local r = shape or 0
    local m = 0
    for b = 1, NB do if t[b] then m = m + t[b] / (1 + r * binV(b) ^ 2) end end
    A = m / nb; C = A * r
  end
  if A < 2 then A = 2 end
  return { A, C }
end

local function refit()
  local cA = 0.5 * RHO * CAR.ClA / CAR.mass
  local shape = cA / G
  fitB = fit(cal.bb, 1, shape)
  fitL = fit(cal.lb, 3, shape)
end

-- robust value of a bin from its braking events: the best one, unless it is a lone outlier
local function evValue(l, ref)
  -- l: peak of every stop in this speed band. A single stop may raise the value by 10 % at most;
  -- a higher value only counts once a second stop confirms it. Weak stops never lower it.
  table.sort(l, function(x, y) return x > y end)
  while #l > 8 do table.remove(l) end
  local confirmed = l[2] or 0
  local single = math.min(l[1], (ref or l[1]) * 1.10)
  return math.max(confirmed, single)
end

local function modelBrake(v)
  local cA = 0.5 * RHO * CAR.ClA / CAR.mass
  return CAR.mu * (G + cA * v * v) * 0.92 + 0.5 * RHO * CAR.CdA * v * v / CAR.mass
end
local function modelLat(v)
  local cA = 0.5 * RHO * CAR.ClA / CAR.mass
  return CAR.mu * (G + cA * v * v)
end

local function brakeMax(v)
  local a = fitB and (fitB[1] + fitB[2] * v * v) or modelBrake(v)
  if fitB then
    local hi = 0
    for b = 1, NB do if cal.bb[b] then hi = math.max(hi, cal.bb[b]) end end
    if hi > 0 then a = math.min(a, hi * 1.15) end
  end
  return a * cfg.brakeAdj
end
local function latMax(v)
  local a
  if fitL then
    a = fitL[1] + fitL[2] * v * v
    if fitB then a = math.max(a, 0.9 * (fitB[1] + fitB[2] * v * v)) end
  elseif fitB then
    a = 0.95 * (fitB[1] + fitB[2] * v * v)
  else
    a = modelLat(v)
  end
  return a * cfg.gripAdj
end
local function accel(v)
  local b = binOf(v)
  if b and cal.ab[b] then return cal.ab[b] - 0.015 * G end
  local cA = 0.5 * RHO * CAR.ClA / CAR.mass
  local a = math.min(CAR.mu * G * CAR.driveShare + cA * v * v * CAR.mu * 0.57, CAR.power / (CAR.mass * math.max(v, 5)))
  return a - 0.5 * RHO * CAR.CdA * v * v / CAR.mass - 0.015 * G
end

local function computeProfile()
  for i = 1, n do
    local R = 1 / math.max(curv[i], 1e-5)
    local v = 30
    for it = 1, 8 do v = math.min(105, math.sqrt(R * latMax(v))) end
    vlim[i] = v
  end
  for pass = 1, 2 do
    for i = n, 1, -1 do
      local j = at(i + 1)
      local v = vlim[j]
      local a = brakeMax(v) + G * (pts[j][2] - pts[i][2]) / ds[i]
      local vb = math.sqrt(v * v + 2 * math.max(1, a) * ds[i])
      if vb < vlim[i] then vlim[i] = vb end
    end
  end
  local v, t = vlim[1], 0
  for pass = 1, 2 do
    t = 0
    for i = 1, n do
      tcum[i] = t
      local j = at(i + 1)
      local acc = accel(v) - G * (pts[j][2] - pts[i][2]) / ds[i]
      local nv = math.min(vlim[j], math.sqrt(math.max(1, v * v + 2 * acc * ds[i])))
      t = t + 2 * ds[i] / (v + nv)
      v = nv
    end
  end
  lapEst = t
  dirty = false
  profileReady = true
end

local mAcc, prevVel, havePrev, holdB, holdL, holdA, calChanged, calT = nil, nil, false, 0, 0, 0, false, 0
local evPeak, evLive = {}, false
local function measure(car, dt)
  if dt <= 0 or dt > 0.1 then return end
  local vel = car.velocity
  if not vel then return end
  if havePrev then
    local ax, ay, az = (vel.x - prevVel.x) / dt, (vel.y - prevVel.y) / dt, (vel.z - prevVel.z) / dt
    if not mAcc then mAcc = { ax, ay, az } end
    local k = math.min(1, dt / 0.15)
    mAcc[1] = mAcc[1] + (ax - mAcc[1]) * k
    mAcc[2] = mAcc[2] + (ay - mAcc[2]) * k
    mAcc[3] = mAcc[3] + (az - mAcc[3]) * k
  end
  prevVel = prevVel or vec3()
  prevVel:set(vel.x, vel.y, vel.z)
  havePrev = true
  if not mAcc then return end
  local f = car.look
  local u = car.up or vec3(0, 1, 0)
  local sx, sy, sz = u.y * f.z - u.z * f.y, u.z * f.x - u.x * f.z, u.x * f.y - u.y * f.x
  local along = mAcc[1] * f.x + mAcc[2] * f.y + mAcc[3] * f.z
  local lat = math.abs(mAcc[1] * sx + mAcc[2] * sy + mAcc[3] * sz)
  local v = car.speedKmh / 3.6
  local b = binOf(v)
  if not b then return end
  local grade = G * (f.y or 0)
  -- braking: every stop with the pedal above 50 % counts. What you reach is a lower bound
  -- for what the car can do, so a weak stop never makes the line worse.
  local spd = math.sqrt(vel.x * vel.x + vel.y * vel.y + vel.z * vel.z)
  local straight = spd > 5 and (vel.x * f.x + vel.y * f.y + vel.z * f.z) / spd > 0.996   -- car points where it goes (< 5° slip)
  local sane = -along < 60 and lat < math.max(6, -along * 0.6)                           -- no impact, no big slide
  if (car.brake or 0) > 0.5 and along < -3 and straight and sane then holdB = holdB + dt else
    if evLive then
      -- braking event finished: store its peak per speed band and recalculate right away
      for bb, pk in pairs(evPeak) do
        local ref = cal.bb[bb] or (brakeMax(binV(bb)) / cfg.brakeAdj)
        cal.bev[bb] = cal.bev[bb] or {}
        local l = cal.bev[bb]
        l[#l + 1] = pk
        cal.bb[bb] = evValue(l, ref)
      end
      evPeak, evLive = {}, false
      calChanged, calT = true, 99
    end
    holdB = 0
  end
  if holdB > 0.2 then
    local dec = -along - grade
    if dec < 80 and dec > (evPeak[b] or 0) then
      evPeak[b] = dec; evLive = true
    end
  end
  -- cornering
  if lat > 4 then holdL = holdL + dt else holdL = 0 end
  if holdL > 0.25 and lat < 60 and lat > (cal.lb[b] or 0) then cal.lb[b] = lat; calChanged = true end
  -- full throttle
  if (car.gas or 0) > 0.95 and along > 0.5 then holdA = holdA + dt else holdA = 0 end
  if holdA > 0.25 then
    local acc = along + grade
    if acc > (cal.ab[b] or 0) and acc < 40 then cal.ab[b] = acc; calChanged = true end
  end
end

local function calCount(t) local c, hi = 0, 0 for b = 1, NB do if t[b] then c = c + 1; hi = math.max(hi, b) end end return c, hi end

local function nearest(pos, full)
  local best, bd = idx, 1e18
  local a, b = -15, 60
  if full then a, b = 0, n - 1 end
  for k = a, b do
    local i = full and (k + 1) or at(idx + k)
    local p = pts[i]
    local d = (p[1] - pos.x) ^ 2 + (p[3] - pos.z) ^ 2
    if d < bd then bd, best = d, i end
  end
  return best, bd
end

-- ── Setup ──
pcall(loadTrack)
if n > 20 then prepareGeometry() end
pcall(calLoad)
refit()

local zone = {}
local zoneK = 1
local zoneS = {}          -- zone values smoothed over time, so markers don't flicker between colours
local simState = ac.getSim()
-- Calibration is written to disk at most every 15 s instead of every 2 s
local SAVE_EVERY = 15
local saveT, savePending = SAVE_EVERY, false
pcall(function() ac.onRelease(function() if savePending then calSave() end end) end)

function script.update(dt)
  clock = clock + dt
  if n < 20 then return end
  if dirty then computeProfile() end
  local car = ac.getCar(0)
  if not car then return end
  camPos = simState and simState.cameraPosition
  if not camPos then camPos = car.position end
  pcall(measure, car, dt)
  calT = calT + dt
  if calChanged and calT > 2 then
    calT, calChanged = 0, false
    refit(); computeProfile(); savePending = true
  end
  saveT = saveT + dt
  if savePending and saveT > SAVE_EVERY then saveT, savePending = 0, false; calSave() end
  fullT = fullT + dt
  local full = fullT > 2 or lastFull < 0
  local i, d = nearest(car.position, full)
  if full then fullT, lastFull = 0, 1 end
  if d > 60 * 60 then i = nearest(car.position, true) end
  idx = i
  do
    local p, q = pts[idx], pts[at(idx + 1)]
    local ex, ez = q[1] - p[1], q[3] - p[3]
    local tt = ((car.position.x - p[1]) * ex + (car.position.z - p[3]) * ez) / math.max(1e-4, ex * ex + ez * ez)
    carAbs = cum[idx] + math.max(-1, math.min(1, tt)) * ds[idx]
  end
  -- predicted lap: time so far scaled by how you compare with the theoretical pace
  if not cfg.showTimer then
    lap.prevAbs, lap.pred, lap.prevPred, lap.trend = -1, -1, -1, 0
  else
    local th = (tcum[idx] or 0)
    local jump = lap.prevAbs >= 0 and math.abs(carAbs - lap.prevAbs) or 0
    if lap.prevAbs >= 0 and lap.prevAbs > len * 0.8 and carAbs < len * 0.2 then
      if lap.theo0 == 0 then lap.last = lap.clock end
      lap.clock, lap.theo0 = 0, 0
    elseif lap.prevAbs < 0 or (jump > 80 and jump < len * 0.5) then
      lap.clock, lap.theo0 = 0, th
    end
    lap.prevAbs = carAbs
    lap.clock = lap.clock + dt
    local done = th - lap.theo0
    if done < 0 then done = done + lapEst end
    if done > 8 and lapEst > 0 then lap.pred = lapEst * lap.clock / done else lap.pred = -1 end
    -- trend: is the prediction currently getting faster (<0) or slower (>0)?
    if lap.pred > 0 and lap.prevPred > 0 and dt > 0 then
      local r = (lap.pred - lap.prevPred) / dt
      local k = math.min(1, dt / 1.0)
      lap.trend = lap.trend + (math.max(-2, math.min(2, r)) - lap.trend) * k
    else
      lap.trend = 0
    end
    lap.prevPred = lap.pred
  end
  zoneK = math.min(1, dt / 0.12)
  local v = car.speedKmh / 3.6
  info.you, info.target, info.brakeIn = v, vlim[idx], -1
  local s, j = 0, idx
  local wasGas = true
  while s < cfg.ahead do
    local k = at(j + 1)
    local free = math.sqrt(math.max(0, v * v + 2 * accel(v) * ds[j]))
    -- pedal value -1 … +1: -1 = full brake, 0 = coast / at the limit, +1 = full throttle
    local p
    if v > vlim[j] + 0.3 then
      p = -1
      v = vlim[k]
    elseif free <= vlim[k] then
      p = 1; v = free
    else
      local nv = vlim[k]
      if nv < v - 0.02 then
        local dec = (v * v - nv * nv) / (2 * ds[j])
        p = -math.max(0.35, math.min(1, dec / brakeMax(v)))
      else
        p = 0
      end
      v = nv
    end
    if p < 0 and info.brakeIn < 0 then info.brakeIn = s end
    zone[j] = p
    local old = zoneS[j]
    zoneS[j] = old and (old + (p - old) * zoneK) or p
    s = s + ds[j]
    j = k
  end
end

-- ── Drawing ──
local function lerp(a, b, t) return a + (b - a) * t end
local function pedalColor(p, alpha)
  if p < 0 then
    local t = math.min(1, -p)
    return rgbm(1, lerp(0.80, 0.07, t), lerp(0.10, 0.04, t), alpha)
  end
  local t = math.min(1, p)
  return rgbm(lerp(1, 0.10, t), lerp(0.80, 0.90, t), lerp(0.10, 0.32, t), alpha)
end

local gy = {}
local function ground(i)
  local v = gy[i]
  if v == nil then
    v = false
    local p = pts[i]
    pcall(function()
      local d = physics.raycastTrack(vec3(p[1], p[2] + 3, p[3]), vec3(0, -1, 0), 8)
      if d and d >= 0 then v = p[2] + 3 - d end
    end)
    gy[i] = v
  end
  return v or pts[i][2]
end

local ringCache = {}
local function outline(len, halfW, sharp)
  local key = string.format('%.2f_%.2f_%s', len, halfW, sharp and 's' or 'r')
  if ringCache[key] then return ringCache[key] end
  local fw = halfW * 0.65
  local corners = { { 0, -halfW }, { 0, halfW }, { len, fw }, { len, -fw } }
  if sharp then
    -- same shape without rounded corners, for markers far away
    local ring = {}
    for c = 1, 4 do ring[c] = corners[c] end
    ring.cu, ring.cv = (len + len) / 4, 0
    ringCache[key] = ring
    return ring
  end
  local r = math.min(0.18, halfW * 0.4)
  local ring = {}
  for c = 1, 4 do
    local P, A, B = corners[c], corners[(c + 2) % 4 + 1], corners[c % 4 + 1]
    local function toward(Q)
      local du, dv = Q[1] - P[1], Q[2] - P[2]
      local l = math.sqrt(du * du + dv * dv)
      return P[1] + du / l * r, P[2] + dv / l * r
    end
    local u1, v1 = toward(A)
    local u2, v2 = toward(B)
    for k = 0, 3 do
      local t = k / 3
      local m1, m2 = (1 - t) * (1 - t), 2 * (1 - t) * t
      local m3 = t * t
      ring[#ring + 1] = { m1 * u1 + m2 * P[1] + m3 * u2, m1 * v1 + m2 * P[2] + m3 * v2 }
    end
  end
  local cu, cv = 0, 0
  for _, q in ipairs(ring) do cu, cv = cu + q[1], cv + q[2] end
  ring.cu, ring.cv = cu / #ring, cv / #ring
  ringCache[key] = ring
  return ring
end

-- Catmull-Rom position and slope, without creating closures
local function crPos(a, b, c, d, t, t2, t3)
  return 0.5 * ((2 * b) + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (-a + 3 * b - 3 * c + d) * t3)
end
local function crDer(a, b, c, d, t, t2)
  return 0.5 * ((-a + c) + 2 * (2 * a - 5 * b + 4 * c - d) * t + 3 * (-a + 3 * b - 3 * c + d) * t2)
end
local function curve(j, t)
  local a, b, c, d = pts[at(j - 1)], pts[j], pts[at(j + 1)], pts[at(j + 2)]
  local t2, t3 = t * t, t * t * t
  local tx, tz = crDer(a[1], b[1], c[1], d[1], t, t2), crDer(a[3], b[3], c[3], d[3], t, t2)
  local l = math.max(1e-4, math.sqrt(tx * tx + tz * tz))
  local y = ground(j) * (1 - t) + ground(at(j + 1)) * t
  return crPos(a[1], b[1], c[1], d[1], t, t2, t3), y, crPos(a[3], b[3], c[3], d[3], t, t2, t3), tx / l, tz / l
end

-- ── Colours ──
-- each preset: coast / at the limit, brake, throttle
local PRESETS = {
  { name = 'Classic',      coast = { 0.90, 0.82, 0.56 }, brake = { 0.76, 0.30, 0.27 }, gas = { 0.36, 0.60, 0.40 } },
  { name = 'Classic Blue', coast = { 0.90, 0.82, 0.56 }, brake = { 0.76, 0.30, 0.27 }, gas = { 0.30, 0.46, 0.78 } },
  { name = 'Vivid',        coast = { 1.00, 0.82, 0.10 }, brake = { 1.00, 0.10, 0.06 }, gas = { 0.10, 0.85, 0.30 } },
  { name = 'Colour-blind', coast = { 0.92, 0.92, 0.92 }, brake = { 1.00, 0.50, 0.00 }, gas = { 0.15, 0.50, 1.00 } },
  { name = 'Monochrome',   coast = { 0.60, 0.60, 0.60 }, brake = { 1.00, 1.00, 1.00 }, gas = { 0.22, 0.22, 0.22 } },
}

local cR, cG, cB = 0, 0, 0
local function contrast(x)
  return math.max(0, math.min(1, 0.5 + (x - 0.5) * (cfg.contrast or 1)))
end
-- sets cR, cG, cB for pedal value p
local function tileColor(p)
  local P = PRESETS[cfg.preset] or PRESETS[1]
  local A, B, t
  if p < 0 then A, B, t = P.coast, P.brake, math.min(1, -p * 1.8)
  else A, B, t = P.coast, P.gas, math.min(1, p) end
  cR = contrast(lerp(A[1], B[1], t))
  cG = contrast(lerp(A[2], B[2], t))
  cB = contrast(lerp(A[3], B[3], t))
end

-- ── Markers ──
-- Everything is reused from frame to frame, so drawing creates no garbage.
local O, Fd, Wd, U, CT = vec3(), vec3(), vec3(), vec3(), vec3()
local colTop, colFront, colBack = rgbm(), rgbm(), rgbm()
local VB, VT = {}, {}
local function vb(i) local v = VB[i]; if not v then v = vec3(); VB[i] = v end return v end
local function vt(i) local v = VT[i]; if not v then v = vec3(); VT[i] = v end return v end

local function setShade(c, k, a)
  local m = k * (cfg.bright or 1.8)
  c.r, c.g, c.b, c.mult = cR * m, cG * m, cB * m, a
end

-- lod 0: rounded corners, 1: sharp corners (the rounding is too small to see far away)
local function block(x, y, z, tx, tz, sl, len, halfW, h, ang, alpha, lod)
  ang = ang + sl
  local ca, sa = math.cos(ang), math.sin(ang)
  Fd:set(tx * ca, sa, tz * ca)
  Wd:set(-tz, 0, tx)
  U:set(-tx * sa * h, ca * h, -tz * sa * h)
  O:set(x - tx * len * 0.5, y - math.sin(sl) * len * 0.5, z - tz * len * 0.5)
  setShade(colTop, 1.0, alpha)

  local ring = outline(len, halfW, lod == 1)
  local nR = #ring
  for i = 1, nR do
    local q = ring[i]
    local bx = O.x + Fd.x * q[1] + Wd.x * q[2]
    local by = O.y + Fd.y * q[1]
    local bz = O.z + Fd.z * q[1] + Wd.z * q[2]
    vb(i):set(bx, by, bz)
    vt(i):set(bx + U.x, by + U.y, bz + U.z)
  end
  local cx = O.x + Fd.x * ring.cu + Wd.x * ring.cv
  local cz = O.z + Fd.z * ring.cu + Wd.z * ring.cv

  do
    setShade(colFront, 0.82, alpha)
    setShade(colBack, 0.68, alpha)
    for pass = 1, 2 do
      for i = 1, nR do
        local k = i % nR + 1
        local bi, bk = VB[i], VB[k]
        local mx, mz = (bi.x + bk.x) * 0.5, (bi.z + bk.z) * 0.5
        local facing = ((mx - cx) * (camPos.x - mx) + (mz - cz) * (camPos.z - mz)) > 0
        if (pass == 1) ~= facing then
          render.quad(bi, bk, VT[k], VT[i], facing and colFront or colBack)
        end
      end
    end
  end

  -- top face as a fan, two triangles per quad
  CT:set(cx + U.x, O.y + Fd.y * ring.cu + U.y, cz + U.z)
  for i = 1, nR, 2 do
    render.quad(CT, VT[i], VT[i % nR + 1], VT[(i + 1) % nR + 1], colTop)
  end
end

local SUB = 4
local TILE_LEN, TILE_GAP, TILE_H = 1.3, 2.4, 0.16
local LOD_ROUND = 50   -- metres: rounded corners up to here
-- per-frame tile list, stored in reused arrays
local TX, TY, TZ, TTX, TTZ, TSL, THG, TLF, TP, TA, TLOD = {}, {}, {}, {}, {}, {}, {}, {}, {}, {}, {}
function script.Draw3D(dt)
  if not cfg.enabled or n < 20 or not profileReady or not camPos then return end
  render.setBlendMode(render.BlendMode.AlphaBlend)
  render.setDepthMode(render.DepthMode.ReadOnlyLessEqual)
  render.setCullMode(render.CullMode.None)
  local hw = cfg.blockSize * 0.5
  local ahead = cfg.ahead
  local period = TILE_LEN + TILE_GAP
  local s, j = 0, idx
  local wrapAdd = 0
  local lastSlot = math.floor((carAbs + 1) / period)
  local count = 0
  local Z = zoneS
  while s < ahead do
    local k = at(j + 1)
    local p0, p1 = 0, 0
    for q = -2, 2 do p0 = p0 + (Z[at(j + q)] or 1); p1 = p1 + (Z[at(k + q)] or 1) end
    p0, p1 = p0 / 5, p1 / 5
    for sub = 1, SUB do
      local t = sub / SUB
      local absD = cum[j] + ds[j] * t + wrapAdd
      local ss = absD - carAbs
      local slot = math.floor(absD / period)
      if slot ~= lastSlot and ss > 0 then
        lastSlot = slot
        local x, y, z, tx, tz = curve(j, t)
        local p = lerp(p0, p1, t)
        -- fade out right in front of the car: invisible below 3 m, fully visible from 12 m
        local nf = math.max(0, math.min(1, (ss - 3) / 9))
        nf = nf * nf * (3 - 2 * nf)
        local fade = nf * (1 - math.max(0, (ss - ahead * 0.65) / (ahead * 0.35)))
        if fade > 0.005 then
          local up = math.max(0, math.min(1, (-p - 0.05) / 0.5))
          up = up * up * (3 - 2 * up)
          local hgt = 0.025 + 0.025 * math.max(0, math.min(1, (1 - p) / 1.5))
          local near = math.max(0, math.min(1, (70 - ss) / 45))
          near = near * near * (3 - 2 * near)
          hgt = 0.025 + (hgt - 0.025) * near
          local lift = cfg.rise and (up * near * math.rad(28)) or 0
          if not cfg.rise then hgt = 0.025 end
          count = count + 1
          -- a little higher with distance, so the road can't poke through (TAA shimmer)
          TX[count], TY[count], TZ[count] = x, y + 0.015 + ss * 0.0005, z
          TTX[count], TTZ[count] = tx, tz
          TSL[count] = math.atan((ground(k) - ground(j)) / math.max(0.5, ds[j]))
          THG[count], TLF[count], TP[count] = hgt, lift, p
          TA[count] = cfg.alpha75 * fade
          TLOD[count] = (ss < LOD_ROUND or lift > 0) and 0 or 1
        end
      end
    end
    s = s + ds[j]
    if k == 1 then wrapAdd = wrapAdd + len end
    j = k
  end
  for q = count, 1, -1 do
    tileColor(TP[q])
    block(TX[q], TY[q], TZ[q], TTX[q], TTZ[q], TSL[q], TILE_LEN, hw, THG[q], TLF[q], TA[q], TLOD[q])
  end
end

-- ═════════ App window ═════════
local C_CARD = rgbm(1, 1, 1, 0.045)
local C_LINE = rgbm(1, 1, 1, 0.08)
local C_DIM  = rgbm(0.60, 0.64, 0.70, 1)
local C_TXT  = rgbm(0.95, 0.96, 0.98, 1)
local C_YEL  = rgbm(0.93, 0.79, 0.36, 1)
local C_GRN  = rgbm(0.36, 0.74, 0.47, 1)

local function rect(x1, y1, x2, y2, col, r)
  pcall(function() ui.drawRectFilled(vec2(x1, y1), vec2(x2, y2), col, r or 6) end)
end
local function boldLabel(s, size, col)
  local pushed = pcall(function() ui.pushDWriteFont('Segoe UI;Weight=Bold') end)
  local ok = pcall(function() ui.dwriteText(s, size, col or C_TXT) end)
  if pushed then pcall(function() ui.popDWriteFont() end) end
  if not ok then ui.text(s) end
end
local function boldWidth(s, size)
  local w = size * 0.6 * #s
  local pushed = pcall(function() ui.pushDWriteFont('Segoe UI;Weight=Bold') end)
  pcall(function() w = ui.measureDWriteText(s, size).x end)
  if pushed then pcall(function() ui.popDWriteFont() end) end
  return w
end
-- calmer controls: dark frames, blue slider knob, rounded corners
local function pushStyle()
  local nc, nv = 0, 0
  local function col(name, c) if pcall(function() ui.pushStyleColor(ui.StyleColor[name], c) end) then nc = nc + 1 end end
  local function var(name, v) if pcall(function() ui.pushStyleVar(ui.StyleVar[name], v) end) then nv = nv + 1 end end
  col('FrameBg', rgbm(0.15, 0.16, 0.19, 1))
  col('FrameBgHovered', rgbm(0.19, 0.20, 0.24, 1))
  col('FrameBgActive', rgbm(0.21, 0.23, 0.27, 1))
  col('SliderGrab', rgbm(0.36, 0.55, 0.88, 1))
  col('SliderGrabActive', rgbm(0.45, 0.64, 0.96, 1))
  col('CheckMark', rgbm(0.36, 0.55, 0.88, 1))
  col('Button', rgbm(0.15, 0.16, 0.19, 1))
  col('ButtonHovered', rgbm(0.21, 0.23, 0.27, 1))
  col('ButtonActive', rgbm(0.25, 0.27, 0.32, 1))
  var('FrameRounding', 4)
  var('GrabRounding', 3)
  var('GrabMinSize', 8)
  return nc, nv
end
local function popStyle(nc, nv)
  if nc > 0 then pcall(function() ui.popStyleColor(nc) end) end
  if nv > 0 then pcall(function() ui.popStyleVar(nv) end) end
end
local function label(s, size, col)
  if not pcall(function() ui.dwriteText(s, size, col or C_TXT) end) then
    if not pcall(function() ui.textColored(s, col or C_TXT) end) then ui.text(s) end
  end
end
local function cursor() local c = vec2(0, 0) pcall(function() c = ui.getCursor() end) return c end
local function setCursor(p) pcall(function() ui.setCursor(p) end) end
local CONTENT_W = 236
local function width() return CONTENT_W end
local function gap(h) pcall(function() ui.offsetCursorY(h) end) end
local function fmtLap(t)
  if not t or t <= 0 or t ~= t then return '-:--.---' end
  return string.format('%d:%06.3f', math.floor(t / 60), t % 60)
end
local function rule()
  local c, w = cursor(), width()
  rect(c.x, c.y, c.x + w, c.y + 1, C_LINE, 0)
  setCursor(vec2(c.x, c.y + 10))
end
local function progress(name, frac, ok)
  local c, w = cursor(), width()
  label(name, 12, C_TXT)
  setCursor(vec2(c.x + w - 60, c.y))
  label(ok and 'done' or string.format('%d %%', math.floor(frac * 100)), 12, ok and C_GRN or C_DIM)
  setCursor(vec2(c.x, c.y + 19))
  local y = c.y + 19
  rect(c.x, y, c.x + w, y + 4, C_LINE, 2)
  rect(c.x, y, c.x + w * math.max(0.02, math.min(1, frac)), y + 4, ok and C_GRN or C_YEL, 2)
  setCursor(vec2(c.x, y + 12))
end
local function pctSlider(id, value, lo, hi, text)
  pcall(function() ui.setNextItemWidth(width()) end)
  local v, ch = ui.slider(id, value * 100, lo * 100, hi * 100, text .. '  %.0f%%')
  return v / 100, ch
end

local function gearButton(x, y)
  -- small settings button in the top right corner of the window
  local pressed = false
  setCursor(vec2(x, y))
  local ok = pcall(function() pressed = ui.iconButton(ui.Icons.Settings, vec2(24, 22)) end)
  if not ok then
    setCursor(vec2(x - 14, y))
    pressed = ui.button('Set##gear')
  end
  return pressed
end

local shownT, shownPred = 1, -1
function script.windowMain(dt)
  if n < 20 then
    label(status, 13, C_DIM)
    return
  end
  local top, w = cursor(), width()

  if not cfg.showTimer then
    -- compact header without the lap timer
    label('Racing line', 14, C_TXT)
    local nc0, nv0 = pushStyle()
    if gearButton(top.x + w - 24, top.y) then cfg.showGear = not cfg.showGear; if not cfg.showGear then cfg.showSettings = false end end
    popStyle(nc0, nv0)
    setCursor(vec2(top.x, top.y + 26))
  else
  -- the shown time refreshes 5 times a second instead of every frame
  shownT = shownT + dt
  if shownT > 0.2 or (shownPred > 0) ~= (lap.pred > 0) then shownT, shownPred = 0, lap.pred end
  -- predicted lap with trend marker
  local txt = fmtLap(shownPred)
  boldLabel(txt, 30, shownPred > 0 and C_TXT or C_DIM)
  local after = cursor()
  local tw = boldWidth(txt, 30)
  local mx, my = top.x + tw + 12, top.y + 22
  local tr = lap.trend
  local s1, s2 = 0.015, 0.25
  if lap.pred > 0 and tr < -s1 then
    local a = math.min(1, 0.45 + (-tr) / s2)
    pcall(function() ui.drawTriangleFilled(vec2(mx, my - 4), vec2(mx + 10, my - 4), vec2(mx + 5, my + 4), rgbm(C_GRN.r, C_GRN.g, C_GRN.b, a)) end)
  elseif lap.pred > 0 and tr > s1 then
    local a = math.min(1, 0.45 + tr / s2)
    pcall(function() ui.drawTriangleFilled(vec2(mx, my + 4), vec2(mx + 5, my - 4), vec2(mx + 10, my + 4), rgbm(0.88, 0.33, 0.30, a)) end)
  elseif lap.pred > 0 then
    rect(mx + 2, my - 1.5, mx + 8, my + 1.5, rgbm(1, 1, 1, 0.3), 1.5)
  end
  local nc0, nv0 = pushStyle()
  if gearButton(top.x + w - 24, top.y + 6) then cfg.showGear = not cfg.showGear; if not cfg.showGear then cfg.showSettings = false end end
  popStyle(nc0, nv0)
  setCursor(after)
  label('Best possible  ' .. fmtLap(lapEst), 12, C_DIM)
  end

  -- calibration: one thin bar, only while it is not finished
  local nB, hB = calCount(cal.bb)
  local nL = calCount(cal.lb)
  local okB, okL = nB >= 3 and hB >= 6, nL >= 4
  if not (okB and okL) then
    gap(8)
    local pB = okB and 1 or math.min(0.95, nB / 3 * 0.7 + math.min(hB, 6) / 6 * 0.3)
    local pL = okL and 1 or math.min(0.95, nL / 4)
    local pr = (pB + pL) / 2
    label(string.format('Calibrating …  %d %%', math.floor(pr * 100)), 11, C_DIM)
    local c = cursor()
    rect(c.x, c.y + 2, c.x + w, c.y + 5, C_LINE, 2)
    rect(c.x, c.y + 2, c.x + w * math.max(0.02, pr), c.y + 5, C_YEL, 2)
    setCursor(vec2(c.x, c.y + 10))
  end

  -- settings (behind the gear)
  if cfg.showGear then
    gap(8)
    rule()
    local nc, nv = pushStyle()
    local v, ch
    local function link(text)
      local lc = 0
      for _, nm in ipairs({ 'Button', 'ButtonHovered', 'ButtonActive' }) do
        if pcall(function() ui.pushStyleColor(ui.StyleColor[nm], rgbm(0, 0, 0, 0)) end) then lc = lc + 1 end
      end
      if pcall(function() ui.pushStyleColor(ui.StyleColor.Text, C_DIM) end) then lc = lc + 1 end
      local r = ui.button(text)
      if lc > 0 then pcall(function() ui.popStyleColor(lc) end) end
      return r
    end
    -- a trim slider shown as words: 0 % = what was measured
    local function trim(id, value, lo, hi, minusWord, plusWord, name)
      local d = math.floor((value - 1) * 100 + 0.5)
      local txt
      if d == 0 then txt = name .. ': normal'
      elseif d > 0 then txt = string.format('%s: %d%%%% %s', name, d, plusWord)
      else txt = string.format('%s: %d%%%% %s', name, -d, minusWord) end
      pcall(function() ui.setNextItemWidth(width()) end)
      local nv2, c2 = ui.slider(id, value * 100, lo * 100, hi * 100, txt)
      return nv2 / 100, c2
    end

    if not cfg.showSettings then
      -- display options: the things people actually change
      pcall(function() ui.setNextItemWidth(width()) end)
      v, ch = ui.slider('##width', cfg.blockSize, 0.3, 1.5, 'Marker size: %.1f m')
      if ch then cfg.blockSize = v end
      v, ch = pctSlider('##alpha', cfg.alpha75, 0.15, 1.0, 'Opacity')
      if ch then cfg.alpha75 = v end
      pcall(function() ui.setNextItemWidth(width()) end)
      v, ch = ui.slider('##bright', cfg.bright, 0.6, 10.0, 'Brightness: %.1f')
      if ch then cfg.bright = v end
      pcall(function() ui.setNextItemWidth(width()) end)
      v, ch = ui.slider('##contrast', cfg.contrast, 0.5, 2.0, 'Contrast: %.2f')
      if ch then cfg.contrast = v end
      local current = (PRESETS[cfg.preset] or PRESETS[1]).name
      pcall(function() ui.setNextItemWidth(width()) end)
      ui.combo('##preset', 'Colours: ' .. current, function()
        for pi, pr in ipairs(PRESETS) do
          if ui.selectable(pr.name, pi == cfg.preset) then cfg.preset = pi end
        end
      end)
      if ui.checkbox('Show lap timer', cfg.showTimer) then cfg.showTimer = not cfg.showTimer end
      if ui.checkbox('Show line', cfg.enabled) then cfg.enabled = not cfg.enabled end
      if ui.checkbox('Raise markers in braking zones', cfg.rise) then cfg.rise = not cfg.rise end
      gap(2)
      if link('Advanced  ›') then cfg.showSettings = true end
    else
      -- advanced: fine tuning, normally not needed
      if link('‹  Back') then cfg.showSettings = false end
      label('Only if braking points feel off.', 11, C_DIM)
      gap(4)
      v, ch = trim('##brake', cfg.brakeAdj, 0.7, 1.3, 'earlier', 'later', 'Braking')
      if ch then cfg.brakeAdj = v; dirty = true end
      v, ch = trim('##grip', cfg.gripAdj, 0.7, 1.3, 'slower', 'faster', 'Corners')
      if ch then cfg.gripAdj = v; dirty = true end
      gap(4)
      if ui.button('Reset to normal') then cfg.brakeAdj, cfg.gripAdj = 1.0, 1.0; dirty = true end
      ui.sameLine()
      if ui.button('Re-learn car') then cal.bb, cal.lb, cal.ab, cal.bev = {}, {}, {}, {}; refit(); calSave(); dirty = true end
    end
    popStyle(nc, nv)
  end
end
