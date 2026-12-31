--!nonstrict
-- Noctalia panel entry.
local handlers = require("./lib/shell.luau")

function onOpen() handlers.onOpen() end
function onClose() handlers.onClose() end
function onFrameTick() handlers.onFrameTick() end
function onConfigChanged() handlers.onConfigChanged() end
function onKey(chord, pressed) handlers.onKey(chord, pressed) end
function onExit(signal, reason) handlers.onExit(signal, reason) end
