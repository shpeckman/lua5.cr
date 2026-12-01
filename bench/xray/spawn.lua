-- Churn of small tables (temporary scheme-logic tables, spawn
-- descriptors): M tables per tick, each with hash fields + array part +
-- a nested table + a string key; some move into a ring
-- of "long-lived" ones, most die immediately.
-- Profile: table/string allocation, GC pressure from small objects
-- (unlike binary-trees: many small objects, not a deep tree).

local M     = tonumber(arg and arg[1]) or 24000
local TICKS = 60

local function rnd(s)
  return (s * 1103515245 + 12345) % 2147483648
end

local ring = {}
local sum = 0
for tick = 1, TICKS do
  for i = 1, M do
    local s = rnd(tick * 97 + i * 31)
    local go = { x = s % 64, y = (i % 8) * 8, z = (s / 64) % 64 }
    local t = {
      id = i,
      section = "logic@" .. i,            -- string → allocation
      level_vertex = s % 100000,
      go = go,
    }
    for k = 1, 4 do t[k] = (s + k * 7) % 100 end
    sum = (sum + t.go.x + t[2] + #t.section) % 1000000007
    if s % 64 == 0 then                   -- 1/64 survives the tick
      local slot = (i % 256) + 1
      ring[slot] = t
    end
  end
  for k = 1, 256 do
    local t = ring[k]
    if t then sum = (sum + t.id + t.go.y) % 1000000007 end
  end
end

print(string.format("spawn %d %d", M, sum))
