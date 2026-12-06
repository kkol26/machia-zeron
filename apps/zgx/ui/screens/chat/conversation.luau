local Transcript = require("@ds/transcript")
local prefs = require("@app/screens/settings/prefs")
local shared = require("@app/screens/chat/shared")
local store = require("@app/screens/chat/store")
local boundary = require("@app/screens/shell/boundary")
local toast = require("@ds/toast")

type Context = {
	id: () -> string?,
	session: () -> { id: string, running: boolean? }?,
	docked: boolean,
	require_current: boolean?,
	read_only: boolean?,
}

local M = {}

function M.transcript(props: Transcript.Props, context: Context): Node
	props.measure = function()
		return prefs.conversation_width:get() + (if context.docked then 24 else 0)
	end
	props.side = if context.docked then 20 else nil
	props.fade_lead = if context.docked then 12 else nil
	props.compact = function() return prefs.compact_transcript:get() end
	props.chat_of = shared.chat_of
	props.on_open_project_sdlc = function(project_id: string)
		local project_tools, err = boundary.load("@app/screens/shell/project_tools")
		if project_tools then
			project_tools.open_model_settings(project_id)
		else
			toast.show { title = "Could not open Project SDLC & Models", body = err, tone = "danger" }
		end
	end
	props.on_retry = function(message: string)
		local id = context.id()
		if id then store.retry(id, message) end
	end
	if not context.read_only then
		props.can_edit_prompt = function()
			local current = context.session()
			return current ~= nil and not current.running and (not context.require_current or current.id == context.id())
		end
		props.on_edit_prompt = function(message: Transcript.Message, edited: string)
			local id = context.id()
			if id then return store.edit_prompt(id, message.id, message.text, message.original_prompt or message.text, edited) end
			return nil
		end
		props.on_dismiss_failed = function(message: string)
			local id = context.id()
			if id then
				store.dismiss_failed(id, message):after(function() end, function()
					toast.show { title = ui.t("ds.transcript.remove_failed_error"):get(), tone = "danger" }
				end)
			end
		end
	end
	return Transcript.Transcript(props)
end

return M
