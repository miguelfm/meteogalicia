--!strict
-- Background poller for MeteoGalicia.
-- Fetches official daily and hourly forecast data from meteo2api (Xunta de Galicia)
-- and publishes a unified, reactive state table for the bar capsule and panel.

local shared = require("./shared.luau")
local stations = require("./stations.luau")
local concellos = require("./concellos.luau")
local forecast = require("./forecast.luau")
local i18n = require("./i18n.luau")

local concellosMap: { [number]: concellos.Concello } = {}
for _, c in ipairs(concellos) do
    concellosMap[c.id] = c
end

local inFlight = false
local retryCount = 0
local RETRY_BASE_MS = 8000
local RETRY_MAX_MS = 60000

local function scheduleRetry()
    retryCount = retryCount + 1
    local delayMs = math.min(RETRY_MAX_MS, RETRY_BASE_MS * retryCount)
    noctalia.setUpdateInterval(delayMs)
end

local function getConfig()
    local concelloId = tonumber(noctalia.getConfig("concello_id")) or 15035
    local cInfo = concellosMap[concelloId]
    local concelloName = if cInfo then cInfo.name else tostring(noctalia.getConfig("concello_name") or concelloId)
    local refreshMinutes = tonumber(noctalia.getConfig("refresh_minutes")) or 30
    if refreshMinutes < 5 then refreshMinutes = 5 end
    return concelloId, concelloName, refreshMinutes
end

local function poll()
    i18n.refresh()
    if inFlight then return end
    inFlight = true
    noctalia.state.set("weather_loading", true)

    local concelloId, concelloName, refreshMinutes = getConfig()
    if retryCount == 0 then
        noctalia.setUpdateInterval(refreshMinutes * 60 * 1000)
    end

    -- If Settings changed during the request, start the latest selection as
    -- soon as the old request reaches a checkpoint.
    local function restartForNewConcello()
        local selectedId = getConfig()
        if selectedId == concelloId then return false end
        inFlight = false
        retryCount = 0
        poll()
        return true
    end

    local headers = {
        "apikey: " .. shared.API_KEY,
        "Accept: application/json",
        "Accept-Language: gl",
    }

    local dailyUrl = shared.BASE_API .. "concellos/predicion/diaria?idConcello=" .. tostring(concelloId) .. "&idioma=gl"

    -- 1. Obter predición diaria (resumo, mínimas, máximas, aviso e comentario oficial)
    noctalia.http({
        url = dailyUrl,
        method = "GET",
        headers = headers,
    }, function(dailyRes)
        if restartForNewConcello() then return end
        if not dailyRes or not dailyRes.ok or dailyRes.status ~= 200 then
            inFlight = false
            noctalia.state.set("weather_loading", false)
            noctalia.state.set("weather_error", { key = "error.daily_http", status = dailyRes and dailyRes.status, network = not (dailyRes and dailyRes.status) })
            scheduleRetry()
            return
        end

        local dailyData, dailyError = forecast.decode(dailyRes.body, "forecastDataShortTerm", noctalia.json.decode)
        if not dailyData then
            inFlight = false
            noctalia.state.set("weather_loading", false)
            noctalia.state.set("weather_error", { key = dailyError == "empty" and "error.daily_empty" or "error.daily_invalid" })
            scheduleRetry()
            return
        end

        -- 2. Obter predición por horas para hoxe, mañá, pasado mañá e seguinte (48+ horas continuas)
        local nowSec = os.time()
        local todayParam = forecast.hourlyDate(nowSec, 0)
        local tomorrowParam = forecast.hourlyDate(nowSec, 1)
        local dayAfterParam = forecast.hourlyDate(nowSec, 2)
        local day3Param = forecast.hourlyDate(nowSec, 3)

        local hourlyTodayUrl = shared.BASE_API .. "concellos/predicion-horaria?idConcello=" .. tostring(concelloId) .. "&data=" .. todayParam .. "&idioma=gl"
        local hourlyTomorrowUrl = shared.BASE_API .. "concellos/predicion-horaria?idConcello=" .. tostring(concelloId) .. "&data=" .. tomorrowParam .. "&idioma=gl"
        local hourlyDayAfterUrl = shared.BASE_API .. "concellos/predicion-horaria?idConcello=" .. tostring(concelloId) .. "&data=" .. dayAfterParam .. "&idioma=gl"
        local hourlyDay3Url = shared.BASE_API .. "concellos/predicion-horaria?idConcello=" .. tostring(concelloId) .. "&data=" .. day3Param .. "&idioma=gl"
        local mediumTermUrl = shared.BASE_API .. "concellos/predicion-medio-prazo?idConcello=" .. tostring(concelloId) .. "&idioma=gl"

        noctalia.http({
            url = hourlyTodayUrl,
            method = "GET",
            headers = headers,
        }, function(hourlyRes)
            if restartForNewConcello() then return end
            if not hourlyRes or not hourlyRes.ok or hourlyRes.status ~= 200 then
                inFlight = false
                noctalia.state.set("weather_loading", false)
                noctalia.state.set("weather_error", { key = "error.hourly_http", status = hourlyRes and hourlyRes.status, network = not (hourlyRes and hourlyRes.status) })
                scheduleRetry()
                return
            end

            local hourlyDataToday, hourlyError = forecast.decode(hourlyRes.body, "forecastDataTime", noctalia.json.decode)
            if not hourlyDataToday then
                inFlight = false
                noctalia.state.set("weather_loading", false)
                noctalia.state.set("weather_error", { key = hourlyError == "empty" and "error.hourly_empty" or "error.hourly_invalid", date = hourlyError == "empty" and forecast.localDate(nowSec, 0) or nil })
                scheduleRetry()
                return
            end

            -- Obter horas de mañá
            noctalia.http({
                url = hourlyTomorrowUrl,
                method = "GET",
                headers = headers,
            }, function(hourlyTomorrowRes)
                local hourlyDataTomorrow = nil
                if hourlyTomorrowRes and hourlyTomorrowRes.ok and hourlyTomorrowRes.status == 200 then
                    hourlyDataTomorrow = forecast.decode(hourlyTomorrowRes.body, "forecastDataTime", noctalia.json.decode)
                end

                -- Obter horas de pasado mañá
                noctalia.http({
                    url = hourlyDayAfterUrl,
                    method = "GET",
                    headers = headers,
                }, function(hourlyDayAfterRes)
                    local hourlyDataDayAfter = nil
                    if hourlyDayAfterRes and hourlyDayAfterRes.ok and hourlyDayAfterRes.status == 200 then
                        hourlyDataDayAfter = forecast.decode(hourlyDayAfterRes.body, "forecastDataTime", noctalia.json.decode)
                    end

                    -- Obter horas do cuarto día para garantir 48 horas completas a calquera hora do día
                    noctalia.http({
                        url = hourlyDay3Url,
                        method = "GET",
                        headers = headers,
                    }, function(hourlyDay3Res)
                        local hourlyDataDay3 = nil
                        if hourlyDay3Res and hourlyDay3Res.ok and hourlyDay3Res.status == 200 then
                            hourlyDataDay3 = forecast.decode(hourlyDay3Res.body, "forecastDataTime", noctalia.json.decode)
                        end

                        -- Obter predición a medio prazo (para o 4º día)
                        noctalia.http({
                            url = mediumTermUrl,
                            method = "GET",
                            headers = headers,
                        }, function(mediumTermRes)
                            local mediumTermData = nil
                            if mediumTermRes and mediumTermRes.ok and mediumTermRes.status == 200 then
                                mediumTermData = forecast.decode(mediumTermRes.body, "forecastDataMediumTerm", noctalia.json.decode)
                            end

                -- Procesar datos diarios
                local shortTermList = dailyData.forecastDataShortTerm or {}
                local todayShort = shortTermList[1] or {}
                local cleanComment = shared.cleanHtml(dailyData.comment or "")

                local coords = concellosMap[concelloId]
                local lat = (coords and coords.lat) or (dailyData.townHall and dailyData.townHall.latitude) or shared.DEFAULT_LAT
                local lon = (coords and coords.lon) or (dailyData.townHall and dailyData.townHall.longitude) or shared.DEFAULT_LON
                local sunrise, sunset = shared.calcSolar(lat, lon, nowSec)

                local todayInfo = {
                    tempMin = todayShort.temperatureMin or 0,
                    tempMax = todayShort.temperatureMax or 0,
                    skyId = todayShort.forecastSkyId or 101,
                    skyDesc = todayShort.forecastSkyDescription or "",
                    rainProb = forecast.rainProbability(todayShort.probabilityRain),
                    windDesc = todayShort.forecastWindDescription or "",
                    uv = todayShort.uvMax or 0,
                    ica = todayShort.ica or 0,
                    comment = cleanComment,
                    warningLevel = todayShort.warningLevel or 0,
                    sunrise = sunrise,
                    sunset = sunset,
                    latitude = lat,
                    longitude = lon,
                }

                local dailyDays = {}
                local seenDateKeys: { [string]: boolean } = {}

                for idx, dEntry in ipairs(shortTermList) do
                    local reach = dEntry.reach or (idx - 1)
                    local sky = shared.getSky(dEntry.forecastSkyId)

                    local dateStr = dEntry.dateForecast or ""
                    local yStr, mStr, dStr = dateStr:match("(%d+)-(%d+)-(%d+)")
                    local y = tonumber(yStr) or 0
                    local m = tonumber(mStr) or 0
                    local d = tonumber(dStr) or 0
                    local wday = 0
                    local dayTs = nowSec + (reach * 86400)
                    if y > 0 and m > 0 and d > 0 then
                        local t = forecast.localTimestamp({ year = y, month = m, day = d, hour = 12 })
                        wday = tonumber(os.date("%w", t)) or 0
                        dayTs = t
                        seenDateKeys[string.format("%04d-%02d-%02d", y, m, d)] = true
                    end
                    local dayRise, daySet = shared.calcSolar(lat, lon, dayTs)

                    dailyDays[#dailyDays + 1] = {
                        reach = reach,
                        day = d,
                        month = m,
                        year = y,
                        weekday = wday,
                        tempMin = dEntry.temperatureMin or 0,
                        tempMax = dEntry.temperatureMax or 0,
                        skyId = dEntry.forecastSkyId or 101,
                        skyDesc = dEntry.forecastSkyDescription or sky.desc,
                        glyph = sky.glyph,
                        color = sky.color,
                        rainProb = forecast.rainProbability(dEntry.probabilityRain),
                        windDesc = dEntry.forecastWindDescription or "",
                        warningLevel = dEntry.warningLevel or 0,
                        uv = dEntry.uvMax or 0,
                        ica = dEntry.ica or 0,
                        sunrise = dayRise,
                        sunset = daySet,
                    }
                end

                -- Integrar o 4º día (ata completar 4 días en total) dende a predición a medio prazo de MeteoGalicia
                local mediumList = (mediumTermData and mediumTermData.forecastDataMediumTerm) or {}
                for _, mEntry in ipairs(mediumList) do
                    if #dailyDays >= 4 then
                        break
                    end
                    local ms = tonumber(mEntry.date) or 0
                    if ms > 0 then
                        local sec = math.floor(ms / 1000)
                        -- Engadir 12 horas para situarnos no mediodía local e evitar calquera desfasamento horario
                        local middaySec = sec + 43200
                        local dateInfo = os.date("*t", middaySec)
                        local dateKey = string.format("%04d-%02d-%02d", dateInfo.year, dateInfo.month, dateInfo.day)

                        if not seenDateKeys[dateKey] then
                            seenDateKeys[dateKey] = true
                            local reach = #dailyDays
                            local sky, skyId, rainProb = shared.getSkyFromProbabilities(mEntry.forecastSkyProbability)
                            local windDesc = shared.getWindTrend(mEntry.idWindForceTrend)
                            local dayRise, daySet = shared.calcSolar(lat, lon, middaySec)

                            dailyDays[#dailyDays + 1] = {
                                reach = reach,
                                day = dateInfo.day,
                                month = dateInfo.month,
                                year = dateInfo.year,
                                weekday = tonumber(os.date("%w", middaySec)) or 0,
                                tempMin = mEntry.minTemperature or 0,
                                tempMax = mEntry.maxTemperature or 0,
                                skyId = skyId,
                                skyDesc = sky.desc,
                                glyph = sky.glyph,
                                color = sky.color,
                                rainProb = rainProb,
                                windDesc = windDesc,
                                warningLevel = 0,
                                uv = 0,
                                ica = 0,
                                sunrise = dayRise,
                                sunset = daySet,
                            }
                        end
                    end
                end

                -- Combinar horas de hoxe, mañá, pasado mañá e cuarto día
                local rawToday = (hourlyDataToday and hourlyDataToday.forecastDataTime) or {}
                local rawTomorrow = (hourlyDataTomorrow and hourlyDataTomorrow.forecastDataTime) or {}
                local rawDayAfter = (hourlyDataDayAfter and hourlyDataDayAfter.forecastDataTime) or {}
                local rawDay3 = (hourlyDataDay3 and hourlyDataDay3.forecastDataTime) or {}
                local combinedHours = {}
                for _, h in ipairs(rawToday) do
                    combinedHours[#combinedHours + 1] = h
                end
                for _, h in ipairs(rawTomorrow) do
                    combinedHours[#combinedHours + 1] = h
                end
                for _, h in ipairs(rawDayAfter) do
                    combinedHours[#combinedHours + 1] = h
                end
                for _, h in ipairs(rawDay3) do
                    combinedHours[#combinedHours + 1] = h
                end

                local currentHourSec = math.floor(nowSec / 3600) * 3600
                local todayDateStr = forecast.localDate(nowSec, 0)
                local tomorrowDateStr = forecast.localDate(nowSec, 1)
                local currentEntry = nil
                local processedHours = {}
                local hourlyCurve = {}
                local seenCurveTs: { [number]: boolean } = {}

                -- Inicio do día de hoxe (00:00:00) para aliñar a liña no gráfico
                local todayStartSec = 0
                if #dailyDays > 0 and dailyDays[1].year > 0 then
                    todayStartSec = forecast.localTimestamp({ year = dailyDays[1].year, month = dailyDays[1].month, day = dailyDays[1].day, hour = 0, min = 0, sec = 0 })
                else
                    local tParts = os.date("*t", nowSec)
                    todayStartSec = forecast.localTimestamp({ year = tParts.year, month = tParts.month, day = tParts.day, hour = 0, min = 0, sec = 0 })
                end

                for _, h in ipairs(combinedHours) do
                    local ms = tonumber(h.date) or 0
                    local sec = math.floor(ms / 1000)
                    local hNum = tonumber(os.date("%H", sec)) or 0
                    local hTime = string.format("%02d:00", hNum)
                    local wday = tonumber(os.date("%w", sec)) or 0
                    local dayNum = tonumber(os.date("%d", sec)) or 0
                    local monthNum = tonumber(os.date("%m", sec)) or 0
                    local sky = shared.getSky(h.idSkyTrend)
                    local itemDateStr = os.date("%Y-%m-%d", sec)
                    local isTomorrow = (itemDateStr == tomorrowDateStr)

                    local item = {
                        time = hTime,
                        hourNum = hNum,
                        timestamp = sec,
                        weekday = wday,
                        day = dayNum,
                        month = monthNum,
                        dateStr = itemDateStr,
                        isTomorrow = isTomorrow,
                        temp = h.averageTemperature or 0,
                        rainProb = forecast.rainProbability(h.probabilityRain),
                        windSpeed = h.windSpeed or 0,
                        windDesc = h.windTrendDescription or "",
                        skyCode = h.idSkyTrend or 101,
                        skyDesc = h.skyTrendDescription or sky.desc,
                        glyph = sky.glyph,
                        color = sky.color,
                        ica = h.ica,
                    }

                    if sec == currentHourSec then
                        currentEntry = item
                    end

                    -- Engadir horas dende a hora actual en adiante para a tira do panel (ata 48 horas)
                    if sec >= currentHourSec and #processedHours < 48 then
                        processedHours[#processedHours + 1] = item
                    end

                    -- Engadir á curva horaria continua dende o comezo de hoxe para o gráfico diario
                    if sec >= todayStartSec and not seenCurveTs[sec] then
                        seenCurveTs[sec] = true
                        hourlyCurve[#hourlyCurve + 1] = item
                    end
                end

                -- Se non atopamos a hora exacta actual, usamos a primeira dispoñible
                if not currentEntry and #processedHours > 0 then
                    currentEntry = processedHours[1]
                end

                local currentSky = shared.getSky(currentEntry and currentEntry.skyCode or todayInfo.skyId)

                -- Recuperar ou calcular temperaturas do día anterior (Onte) para ancorar o gráfico
                local history = noctalia.state.get("weather_daily_history")
                if type(history) ~= "table" then history = {} end
                local concelloHistory = history[tostring(concelloId)] or {}
                local yesterdayDateStr = forecast.localDate(nowSec, -1)
                local yesterdayInfo = concelloHistory[yesterdayDateStr]

                if not yesterdayInfo then
                    -- Se non temos onte no historial, calculamos a continuidade térmica
                    -- baseada na mínima da madrugada de hoxe (00h-06h) e na máxima prevista
                    local earlyMin = 999
                    for _, h in ipairs(rawToday) do
                        local ms = tonumber(h.date) or 0
                        local sec = math.floor(ms / 1000)
                        local hNum = tonumber(os.date("%H", sec)) or 0
                        local temp = tonumber(h.averageTemperature)
                        if hNum <= 6 and temp then
                            if temp < earlyMin then
                                earlyMin = temp
                            end
                        end
                    end
                    if earlyMin == 999 then earlyMin = todayInfo.tempMin end
                    yesterdayInfo = {
                        tempMin = earlyMin,
                        tempMax = todayInfo.tempMax,
                    }
                end

                -- Gardar o día de hoxe no historial para o día de mañá
                concelloHistory[todayDateStr] = {
                    tempMin = todayInfo.tempMin,
                    tempMax = todayInfo.tempMax,
                }
                history[tostring(concelloId)] = concelloHistory
                noctalia.state.set("weather_daily_history", history)

                -- Obter datos do seguinte día (Día 5) a partir do medio prazo para ancorar o extremo dereito
                local nextDayInfo = nil
                local lastDay = dailyDays[#dailyDays] or todayInfo
                for _, mEntry in ipairs(mediumList) do
                    local ms = tonumber(mEntry.date) or 0
                    if ms > 0 then
                        local sec = math.floor(ms / 1000) + 43200
                        local dInfo = os.date("*t", sec)
                        local dKey = string.format("%04d-%02d-%02d", dInfo.year, dInfo.month, dInfo.day)
                        if not seenDateKeys[dKey] and mEntry.maxTemperature and mEntry.minTemperature then
                            nextDayInfo = {
                                tempMin = mEntry.minTemperature,
                                tempMax = mEntry.maxTemperature,
                            }
                            break
                        end
                    end
                end
                if not nextDayInfo then
                    nextDayInfo = {
                        tempMin = lastDay.tempMin,
                        tempMax = lastDay.tempMax,
                    }
                end

                local finishPayload = function(humidityVal: number?, stationName: string?, airQualityData: any?, airStations: any?)
                    if restartForNewConcello() then return end
                    inFlight = false
                    retryCount = 0
                    local _, _, refreshMinutes = getConfig()
                    noctalia.setUpdateInterval(refreshMinutes * 60 * 1000)
                    noctalia.state.set("weather_loading", false)

                    local payload = {
                        concelloId = concelloId,
                        concelloName = concelloName,
                        officialName = (dailyData.townHall and dailyData.townHall.name) or concelloName,
                        current = {
                            temp = currentEntry and currentEntry.temp or todayInfo.tempMax,
                            rainProb = if currentEntry then currentEntry.rainProb else todayInfo.rainProb,
                            windSpeed = currentEntry and currentEntry.windSpeed or 0,
                            windDesc = currentEntry and currentEntry.windDesc or todayInfo.windDesc,
                            skyCode = currentEntry and currentEntry.skyCode or todayInfo.skyId,
                            skyDesc = currentEntry and currentEntry.skyDesc or todayInfo.skyDesc,
                            glyph = currentSky.glyph,
                            color = currentSky.color,
                            time = currentEntry and currentEntry.time or string.format("%02d:00", tonumber(os.date("%H", nowSec)) or 12),
                            humidity = humidityVal,
                            stationName = stationName,
                            ica = (currentEntry and currentEntry.ica) or todayInfo.ica or 0,
                            airQuality = airQualityData,
                            airQualityStations = airStations or {},
                        },
                        today = todayInfo,
                        yesterday = yesterdayInfo,
                        nextDay = nextDayInfo,
                        dailyDays = dailyDays,
                        hourly = processedHours,
                        hourlyCurve = hourlyCurve,
                        updatedAt = os.date("%H:%M"),
                    }

                    noctalia.state.set("weather_error", nil)
                    noctalia.state.set("weather", payload)
                end

                local fetchAirQuality = function(hVal: number?, sName: string?)
                    noctalia.http({
                        url = "https://servizos.meteogalicia.gal/mgrss/caire/jsonICAActual.action",
                        method = "GET",
                    }, function(airRes)
                        local airData = nil
                        local airStations = {}
                        if airRes and airRes.ok and airRes.status == 200 and airRes.body then
                            local aOk, aJson = pcall(function()
                                return noctalia.json.decode(airRes.body)
                            end)
                            if aOk and type(aJson) == "table" and type(aJson.icas) == "table" then
                                local validList = {}
                                for _, s in ipairs(aJson.icas) do
                                    local sLat = tonumber(s.latitud)
                                    local sLon = tonumber(s.longitud)
                                    local sIca = tonumber(s.ica)
                                    local sVal = tonumber(s.valor)
                                    if sLat and sLon and sIca and sIca >= 0 and sVal and sVal >= 0 then
                                        local dKm = shared.distanceKm(lat, lon, sLat, sLon)
                                        local polCode = tostring(s.maximo or "")
                                        local polLabel, polUnit = shared.formatPollutant(polCode)
                                        local tStr = tostring(s.fecha or "")
                                        local hhmm = tStr:match("(%d%d:%d%d)") or tStr
                                        local roundedKm = math.floor(dKm * 10 + 0.5) / 10
                                        table.insert(validList, {
                                            station = s.estacion or "",
                                            stationId = tonumber(s.idEstacion) or 0,
                                            rawDistance = dKm,
                                            distanceKm = roundedKm,
                                            approxKm = math.max(1, math.floor(dKm + 0.5)),
                                            ica = tonumber(s.ica) or 0,
                                            icaGl = s.icaGl or "",
                                            icaEs = s.icaEs or "",
                                            icaEn = s.icaEn or "",
                                            pollutant = polCode,
                                            pollutantLabel = polLabel,
                                            pollutantUnit = polUnit,
                                            value = tonumber(s.valor) or 0,
                                            color = s.color or "",
                                            time = hhmm,
                                        })
                                    end
                                end

                                table.sort(validList, function(a, b)
                                    return a.rawDistance < b.rawDistance
                                end)

                                if #validList > 0 then
                                    airData = validList[1]
                                    for i = 1, math.min(3, #validList) do
                                        table.insert(airStations, validList[i])
                                    end
                                end
                            end
                        end
                        finishPayload(hVal, sName, airData, airStations)
                    end)
                end

                -- Obter observación en tempo real da estación meteorolóxica máis próxima para humidade relativa
                noctalia.http({
                    url = "https://servizos.meteogalicia.gal/mgrss/observacion/ultimos10minEstacionsMeteo.action",
                    method = "GET",
                }, function(obsRes)
                    local humidityVal = nil
                    local stationName = nil
                    if obsRes and obsRes.ok and obsRes.status == 200 and obsRes.body then
                        local ok, obsData = pcall(function()
                            return noctalia.json.decode(obsRes.body)
                        end)
                        if ok and type(obsData) == "table" and type(obsData.listUltimos10min) == "table" then
                            local bestD = 1e9
                            for _, o in ipairs(obsData.listUltimos10min) do
                                local sid = tonumber(o.idEstacion) or 0
                                local sCoord = stations[sid]
                                if sCoord and sCoord.lat and sCoord.lon then
                                    local d = (lat - sCoord.lat) * (lat - sCoord.lat) + (lon - sCoord.lon) * (lon - sCoord.lon)
                                    if d < bestD then
                                        for _, m in ipairs(o.listaMedidas or {}) do
                                            if m.codigoParametro == "HR_AVG_1.5m" and m.valor then
                                                bestD = d
                                                humidityVal = math.floor(tonumber(m.valor) + 0.5)
                                                stationName = sCoord.name
                                                break
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    fetchAirQuality(humidityVal, stationName)
                end)
            end)
        end)
    end)
end)
end)
end)
end

-- Ciclo de refresco periódico polo runtime de Noctalia
function update()
    if inFlight then return end
    poll()
end

-- Escoitar mensaxes IPC (ex: widget click dereito ou `noctalia msg plugin miguelfm/meteogalicia:poller all refresh`)
function onIpc(action: string, _payload: any)
    if action == "refresh" then
        retryCount = 0
        poll()
    end
end

-- Compatibilidade con chamadas legadas onMessage
function onMessage(action: string, payload: any)
    onIpc(action, payload)
end

-- Rexistrar cambios na configuración do plugin
function onConfigChanged()
    retryCount = 0
    local _, _, refreshMinutes = getConfig()
    noctalia.setUpdateInterval(refreshMinutes * 60 * 1000)
    poll()
end

-- Rexistrar petición manual de refresco desde o panel ou widget
noctalia.state.watch("weather_request_refresh", function(value)
    if value == true then
        noctalia.state.set("weather_request_refresh", false)
        retryCount = 0
        poll()
    end
end)

-- Primeira chamada inmediata
poll()
