-- Song comments, listen-together rooms and play-activity reports.
--
-- Comments page by offset, which is the surface the desktop client itself
-- uses; each page reports its own `more` flag so the client never has to guess
-- whether another page exists.
--
-- Rooms follow the same shape the mobile client keeps on the wire: the room is
-- created once, kept alive by a heartbeat that carries the playing track, the
-- play state and a version of the room queue, and changed by play commands the
-- other members report. Every response is therefore reduced to one room view
-- (`{roomId,members,songId,playStatus,progress,playlistVersion,playlist,
-- command}`) so the client never has to know which envelope a field arrived in.
local account = require("ncm.account")
local models = require("ncm.models")
local transport = require("ncm.transport")

local M = {}

-- The first value that is not nil and not an empty string. Room responses move
-- the same field between `data`, `room` and `roomInfo` depending on the route,
-- so every read goes through a candidate list instead of one fixed path.
local function pick(...)
  for index = 1, select("#", ...) do
    local value = select(index, ...)
    if value ~= nil then
      if type(value) == "table" then return value end
      local text = models.text(value)
      if text ~= "" then return value end
    end
  end
  return nil
end

local function text_of(...)
  local value = pick(...)
  if value == nil then return "" end
  return models.text(value)
end

local function number_of(fallback, ...)
  local value = pick(...)
  if value == nil then return fallback end
  return models.number(value, fallback)
end

local function map_of(value)
  if type(value) == "table" and value[1] == nil then return value end
  return nil
end

-- Flattens `{data=...}`, `{result=...}` and a bare object into the object that
-- actually carries the room.
local function envelope(body)
  if type(body) ~= "table" then return {} end
  local data = map_of(body.data)
  if data ~= nil then return data end
  local result = map_of(body.result)
  if result ~= nil then return result end
  return body
end

function M.comments(id, limit, offset)
  local numeric = models.number(id, 0)
  local thread = numeric > 0 and tostring(numeric) or models.text(id)
  local take = models.number(limit, 20)
  if take < 1 then take = 1 end
  if take > 100 then take = 100 end
  local skip = models.number(offset, 0)
  if skip < 0 then skip = 0 end

  local body = transport.request("/api/v1/resource/comments/R_SO_4_" .. thread, {
    rid = numeric > 0 and numeric or thread,
    limit = take,
    offset = skip,
    beforeTime = 0,
  }, "weapi")
  local data = type(body.data) == "table" and body.data or body
  local hot = models.map_rows(models.list(models.field(data, "hotComments", "hot")), models.comment)
  local latest = models.map_rows(models.list(models.field(data, "comments", "latest")), models.comment)
  local more = data.more
  if more == nil then more = data.hasMore end
  if more == nil then more = #latest >= take end
  return {
    hot = hot,
    latest = latest,
    total = models.number(data.total, 0),
    hasMore = more == true,
  }
end

function M.set_comment_liked(id, comment_id, liked)
  account.require_user()
  local numeric = models.number(id, 0)
  if numeric <= 0 then error("Gateway code 70", 0) end
  local comment = models.number(comment_id, 0)
  if comment <= 0 then error("Gateway code 70", 0) end
  local action = liked == true and "like" or "unlike"
  transport.request("/api/v1/comment/" .. action, {
    threadId = "R_SO_4_" .. tostring(numeric),
    commentId = comment,
  }, "weapi")
  return true
end

-- ---------------------------------------------------------------------------
-- Listen together
-- ---------------------------------------------------------------------------

local function member_rows(value)
  local user = map_of(value.user) or map_of(value.profile) or value
  return {
    userId = text_of(user.userId, user.uid, user.id),
    name = text_of(user.nickname, user.name, user.userName),
    avatarUrl = models.image(pick(user.avatarUrl, user.avatar)),
  }
end

-- Room members live under a different key per route; the list is only used to
-- render avatars, so the first non-empty candidate wins. The native client
-- stores the roster as `roomInfo.roomUsers`; `members`/`users` remain for the
-- older room envelopes.
local function members_of(data)
  local room = map_of(data.room)
  local info = map_of(data.roomInfo)
  local rows = models.list(pick(
    data.members,
    data.users,
    data.participants,
    data.roomUsers,
    room and room.members,
    room and room.roomUsers,
    info and info.members,
    info and info.roomUsers
  ))
  if #rows == 0 then return {} end
  return models.map_rows(rows, member_rows)
end

-- Queue entries on the wire are either complete song objects (older room
-- snapshots) or `<songId>_<version>` tokens (the native client's displayList /
-- randomList). Both forms collapse to the same row.
local function queue_token(value)
  local text = models.text(value)
  local at = string.find(text, "_", 1, true)
  if at == nil then return text, 0 end
  return string.sub(text, 1, at - 1), number_of(0, string.sub(text, at + 1))
end

local function queue_row(value)
  if type(value) ~= "table" then
    local id, version = queue_token(value)
    if id == "" then return nil end
    return {
      id = id,
      name = "",
      artist = "",
      album = "",
      durationMs = 0,
      version = version,
    }
  end
  local song = map_of(value.song) or map_of(value.track) or value
  local artists = models.list(pick(song.artists, song.ar))
  local names = {}
  for index = 1, #artists do
    local name = text_of(artists[index].name, artists[index].nickname)
    if name ~= "" then names[#names + 1] = name end
  end
  local album = map_of(song.album) or map_of(song.al)
  return {
    id = text_of(song.id, song.songId),
    name = text_of(song.name, song.songName, song.title),
    artist = table.concat(names, ", "),
    album = album and text_of(album.name) or "",
    coverUrl = models.image(pick(album and album.picUrl, album and album.picUrl, song.coverUrl)),
    durationMs = number_of(0, song.duration, song.dt),
    version = number_of(0, value.version, song.version),
  }
end

-- `sync/playlist/get` nests the queue under `data.playlist.displayList.result`
-- (or `randomList.result` in shuffle mode), while the older envelopes put an
-- array directly at `playlist`/`songs`/`queue`.
local function playlist_rows(data)
  local room = map_of(data.room)
  local raw = pick(
    data.playlist,
    data.playList,
    data.songs,
    data.queue,
    data.roomPlaylist,
    room and room.playlist,
    room and room.playList
  )
  local nested = map_of(raw)
  if nested ~= nil then
    local display = pick(
      nested.displayList,
      nested.display_list,
      nested.randomList,
      nested.random_list
    )
    if type(display) == "table" then
      local result = pick(display.result, display.list)
      if result ~= nil then raw = result else raw = display end
    else
      raw = pick(nested.songs, nested.items)
    end
  end
  return models.list(raw)
end

local function playlist_of(data)
  local rows = playlist_rows(data)
  if #rows == 0 then return {} end
  return models.map_rows(rows, queue_row)
end

-- The version of the room queue. The service echoes the last array a member
-- reported; the native client receives it under `playlist.version`, while the
-- older envelopes put it at the top level.
local function playlist_version_of(data)
  local room = map_of(data.room)
  local queue = pick(data.playlist, data.playList)
  local nested = map_of(queue)
  local value = pick(
    nested and nested.version,
    data.playlistVersion,
    data.playlistVersionList,
    data.version,
    room and room.playlistVersion
  )
  if type(value) == "table" then return host.json_encode(value) end
  return models.text(value)
end

-- The newest play command the room recorded. This is what makes another
-- member's track change visible: the command names the target song, the
-- position it should start at and who asked for it.
local function command_of(data)
  local raw = pick(
    data.playCommand,
    data.commandInfo,
    data.command,
    data.playCommandInfo,
    map_of(data.room) and data.room.playCommand
  )
  local command = raw
  if type(raw) == "string" then
    local ok, decoded = pcall(host.json_decode, raw)
    if ok then command = map_of(decoded) end
  end
  command = map_of(command)
  if command == nil then return nil end
  local type_name = string.upper(models.text(command.commandType))
  if type_name == "" then type_name = string.upper(models.text(command.type)) end
  if type_name == "" then return nil end
  -- The room's queue tokens carry a `_<version>` suffix; the host compares
  -- target ids with its own bare song ids, so expose the bare id here.
  local former_id = queue_token(text_of(command.formerSongId))
  local target_id = queue_token(text_of(command.targetSongId, command.songId))
  return {
    clientSeq = number_of(0, command.clientSeq, command.seq),
    serverSeq = number_of(0, command.serverSeq),
    commandType = type_name,
    formerSongId = former_id,
    targetSongId = target_id,
    playStatus = string.upper(models.text(command.playStatus)),
    progress = math.max(0, number_of(0, command.progress, command.playedTime)),
    triggerType = string.upper(models.text(command.triggerType)),
    userId = text_of(command.userId, command.uid),
  }
end

-- The room's own view of what is playing, used when the response carries no
-- play command (heartbeats and status checks answer with room state).
local function playback_of(data)
  local room = map_of(data.room) or map_of(data.roomInfo) or {}
  local current = pick(data.currentSongId, data.songId, room.currentSongId, room.songId)
  local status = string.upper(models.text(pick(data.playStatus, room.playStatus)))
  local progress = number_of(0, data.progress, room.progress, data.playedTime)
  if progress < 0 then progress = 0 end
  return {
    songId = models.text(current),
    playStatus = status,
    progress = progress,
  }
end

local function room_view(body)
  local data = envelope(body)
  local room = map_of(data.room) or map_of(data.roomInfo) or {}
  local playback = playback_of(data)
  local room_id = text_of(data.roomId, data.roomid, room.roomId, room.id)
  local inviter = text_of(data.inviterId, data.userId, room.inviterId, room.creatorId)
  local result = {
    code = number_of(200, body and body.code),
    members = members_of(data),
    playlist = playlist_of(data),
    playlistVersion = playlist_version_of(data),
    songId = playback.songId,
    playStatus = playback.playStatus,
    progress = playback.progress,
    syncTime = number_of(0, data.syncTime, room.syncTime),
  }
  local command = command_of(data)
  if command ~= nil then result.command = command end
  if room_id ~= "" then result.roomId = room_id end
  if inviter ~= "" then result.inviterId = inviter end
  return result
end

-- `status/get` carries the roster while `sync/playlist/get` carries the queue
-- and the newest play command; neither route carries both. The room view the
-- host consumes is their union, so keep the non-empty half from each response.
local function merge_view(target, extra)
  if extra.roomId ~= nil then target.roomId = extra.roomId end
  if extra.inviterId ~= nil then target.inviterId = extra.inviterId end
  if #extra.members > 0 then target.members = extra.members end
  if #extra.playlist > 0 then target.playlist = extra.playlist end
  if extra.playlistVersion ~= "" then target.playlistVersion = extra.playlistVersion end
  if extra.songId ~= "" then target.songId = extra.songId end
  if extra.playStatus ~= "" then target.playStatus = extra.playStatus end
  if extra.progress > 0 then target.progress = extra.progress end
  if extra.command ~= nil then target.command = extra.command end
  return target
end

local function room_required(args)
  local room = models.text(models.field(args, "roomId", "roomid"))
  if room == "" or room == "0" then error("Gateway code 400", 0) end
  return room
end

-- Room traffic is eapi with the mobile identity: the service validates the
-- envelope and the `os`/`appver` cookie attributes together, and answers a
-- desktop pair with a rejection on every room route.
local function room_send(path, payload, mode)
  mode = mode or "eapi"
  return room_view(transport.request(path, payload, mode, { mobile = mode == "eapi" }))
end

-- Reads the `playlistVersion` the client reports. A heartbeat must carry the
-- same array the queue was last reported with; re-encoding keeps a malformed
-- value from reaching the service as-is.
local function version_param(args)
  local value = pick(args.playlistVersion, args.version)
  if type(value) == "table" then return host.json_encode(value) end
  local text = models.text(value)
  if text == "" then return "[]" end
  local ok, decoded = pcall(host.json_decode, text)
  if ok and type(decoded) == "table" then return host.json_encode(decoded) end
  return "[]"
end

-- The queue report is a playlist command, not a bare array. The native client
-- serialises `{commandType, version, playMode, anchorSongId, anchorPosition,
-- randomList, displayList}` and the service only acknowledges that shape; a
-- bare array is answered with `result = false`, leaving the room queue empty.
local function queue_id_of(row)
  if type(row) ~= "table" then
    local id, version = queue_token(row)
    return id, version
  end
  local song = map_of(row.song) or map_of(row.track) or row
  local id = text_of(song.id, song.songId)
  local version = number_of(0, row.version, song.version)
  if id == "" then
    id, version = queue_token(pick(row.resourceId, row.trackId))
  end
  return id, version
end

local function playlist_token(row)
  local id, version = queue_id_of(row)
  if id == "" then return nil end
  if string.find(id, "_", 1, true) ~= nil then return id end
  return id .. "_" .. tostring(version)
end

-- The queue the client wants the room to hold. A nil queue reports an empty
-- REPLACE command rather than a bare array, which the service rejects.
local function json_array(values)
  if #values == 0 then return "[]" end
  return host.json_encode(values)
end

local function playlist_param(args)
  local rows = models.list(pick(args.playlist, args.songs))
  local out = {}
  for index = 1, #rows do
    local token = playlist_token(rows[index])
    if token ~= nil then out[#out + 1] = token end
  end
  local versions = models.list(pick(args.msgVersion, args.versionList))
  -- Build this envelope by hand: an empty Lua table would otherwise encode as
  -- `{}` and the service expects the three list fields to stay JSON arrays.
  return "{" ..
    '"commandType":"REPLACE","version":' .. json_array(versions) ..
    ',"playMode":0,"anchorSongId":"","anchorPosition":-1' ..
    ',"randomList":' .. json_array(out) ..
    ',"displayList":' .. json_array(out) .. "}"
end

function M.listen_together(operation, args)
  args = args or {}
  local name = models.text(operation)
  if name == "create" or name == "createMulti" then
    -- The native client creates every room through the plain create route.
    -- `multi/room/create` is rejected by the service with code 400
    -- (`此类型暂不支持`), so a createMulti call must not be sent there. The
    -- host publishes the current track and queue immediately after this call.
    local refer = models.text(args.refer)
    if refer == "" then refer = "songplay_more" end
    return room_send("/api/listen/together/room/create", { refer = refer })
  end
  if name == "status" and models.text(args.roomId) == "" then
    -- No room id: ask the service which room the account is still in, so a
    -- restarted client recovers a session it never left.
    return room_send("/api/listen/together/status/get", {}, "eapi")
  end
  local room = room_required(args)
  if name == "join" then
    return room_send("/api/listen/together/play/invitation/accept", {
      refer = "inbox_invite",
      roomId = room,
      inviterId = args.inviterId,
    })
  elseif name == "status" then
    -- `room/check` only answers whether the room is joinable. The roster comes
    -- from `status/get` and the queue from `sync/playlist/get`; the host needs
    -- both to render a room after joining or opening the sheet again.
    local view = room_send("/api/listen/together/status/get", {}, "eapi")
    local ok, queue = pcall(transport.request, "/api/listen/together/sync/playlist/get", {
      roomId = room,
    }, "eapi", { mobile = true })
    if ok then merge_view(view, room_view(queue)) end
    return view
  elseif name == "leave" then
    return room_send("/api/listen/together/end/v2", { roomId = room })
  elseif name == "heartbeat" then
    local song = models.text(args.songId)
    if song == "" then song = "0" end
    local progress = number_of(0, args.progress)
    if progress < 0 then progress = 0 end
    -- The heartbeat is the room's clock: it refreshes the member's presence,
    -- republishes the queue version and returns the room's own state (members,
    -- playing track, newest command). The client uses that answer instead of
    -- polling `room/check` on every tick.
    return room_send("/api/listen/together/heartbeat", {
      roomId = room,
      songId = song,
      playStatus = string.upper(models.text(args.playStatus)) == "PAUSE" and "PAUSE" or "PLAY",
      progress = progress,
      playlistVersion = version_param(args),
      roomIdList = { room },
    })
  elseif name == "command" then
    local user = account.require_user()
    local command = map_of(args.command) or {}
    command.userId = number_of(0, user.id)
    command.ignoreUserId = { command.userId }
    command.serverSeq = number_of(0, command.serverSeq)
    if command.clientSeq == nil then command.clientSeq = 0 end
    if command.targetSongId ~= nil then command.targetSongId = models.text(command.targetSongId) end
    if command.formerSongId ~= nil then command.formerSongId = models.text(command.formerSongId) end
    local body = transport.request("/api/listen/together/play/command/report", {
      roomId = room,
      commandInfo = host.json_encode(command),
    }, "eapi", { mobile = true })
    local view = room_view(body)
    view.accepted = true
    return view
  elseif name == "syncPlaylist" then
    -- Pulls the room queue and the newest play command. The reply puts them
    -- under `data.playlist` and `data.playCommand`.
    return room_send("/api/listen/together/sync/playlist/get", { roomId = room })
  elseif name == "syncList" then
    local body = transport.request("/api/listen/together/sync/list/command/report", {
      roomId = room,
      playlistParam = playlist_param(args),
    }, "eapi", { mobile = true })
    local data = type(body.data) == "table" and body.data or {}
    local accepted = data.result
    if accepted == nil then accepted = body.result end
    if accepted == false then error("Gateway code 70", 0) end
    local view = room_view(body)
    view.accepted = true
    return view
  elseif name == "commands" then
    -- The command lane, for a client that wants the newest remote control
    -- without waiting for a heartbeat: the reply is reduced to one command and
    -- the room state around it.
    return room_send("/api/listen/together/play/command/list", {
      roomId = room,
      since = number_of(0, args.since),
      limit = 1,
    })
  end
  error("unsupported room operation", 0)
end

-- ---------------------------------------------------------------------------
-- Play activity
-- ---------------------------------------------------------------------------

-- Reports one play to the client-log weblog the desktop player itself posts.
--
-- This is what makes a play show up as *activity* on the account rather than
-- only in this client's own statistics. The service treats an unattended stream
-- of these as automation, so the caller keeps them rare and only while the user
-- has explicitly opted in.
function M.play_activity(args)
  args = args or {}
  local song = models.number(args.songId, 0)
  if song <= 0 then error("Gateway code 70", 0) end
  account.require_user()
  local played = math.max(0, number_of(0, args.playedMs))
  local duration = math.max(0, number_of(0, args.durationMs))
  local action = models.text(args.action)
  if action == "" then action = "play" end
  local logged = host.json_encode({
    id = song,
    type = "song",
    mainsite = 1,
    mainsiteWeb = 0,
    source = models.text(args.source) ~= "" and models.text(args.source) or "list",
    time = math.floor(played / 1000),
    duration = math.floor(duration / 1000),
    progress = math.floor(played / 1000),
    action = action,
    download = 0,
    toast = false,
    version = models.text(args.version),
  })
  local body = transport.request("/api/feedback/weblog", {
    logs = host.json_encode({
      { action = "play", json = logged, time = host.now() },
    }),
  }, "weapi")
  return {
    code = number_of(200, body and body.code),
    songId = tostring(song),
    action = action,
  }
end

return M
