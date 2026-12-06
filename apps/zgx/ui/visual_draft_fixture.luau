local ds = require("@ds")
ds.setup()
local Visual = require("@ds/visual_draft")
local Lightbox = require("@ds/lightbox")
local Shared = require("@app/screens/chat/shared")
local Carried = require("@app/screens/chat/carried")
local sent = ui.state("visual_draft_test_send", nil :: any)
Lightbox.visual_target = Shared.visual_target

ui.command {
	id = "test.stub_visual_capture",
	title = "Stub visual capture",
	run = function()
		Visual.capture = function(on_ready)
			on_ready({ id = 7, src = "assets/composer/shell.png" })
		end
		Visual.discard = function() end
		Visual.crop = function(_, _, on_ready)
			on_ready({ path = "assets/composer/shell.png", name = "Selection.png" })
		end
	end,
}

return ui.overlay {
	w_full = true, h_full = true,
	ui.column {
		w = 600,
		ds.Composer {
			value = ui.state("verify_text", ""),
			model = ui.state("verify_model", nil :: string?),
			effort = ui.state("verify_effort", nil :: string?),
			cargo = Shared.cargo,
			visual_target = Shared.visual_target,
			on_send = function(words)
				local pack = Carried.pack(Shared.cargo:peek(), words, words)
				sent:set({ text = Carried.text(words, pack), attachments = pack.attachments })
			end,
		},
		Lightbox.Thumb {
			group = "visual-draft-test",
			index = 1,
			items = { { src = "assets/composer/shell.png", name = "example.png" } },
			w = 120, h = 84,
			ui.image { src = "assets/composer/shell.png", w_full = true, h_full = true },
		},
	},
	Visual.Host(),
	Lightbox.Host(),
	ds.toast.Host {},
}
