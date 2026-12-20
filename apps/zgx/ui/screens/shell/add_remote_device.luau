-- Add a Linux machine through its own Zeron service and account sync.
-- SSH runs in an interactive terminal so OpenSSH handles host keys and auth.
local ds = require("@ds")
local api = require("@app/screens/panel/terminal_api")

local M = {}
local serial = 0
local STEPS = {
	"curl -fsSL https://zeron.sh/install.sh | sh",
	"zeron daemon stop",
	"zeron login",
	"zeron daemon start",
}

-- Only accept a hostname or SSH config alias, optional user, and optional
-- numeric port. Never put arbitrary input into the terminal's shell.
function M.ssh_command(input: string): string?
	local value = string.match(input, "^%s*(.-)%s*$") or ""
	local target, port = string.match(value, "^([^:]+):(%d+)$")
	if not target then target = value end
	if port and (tonumber(port) == nil or (tonumber(port) :: number) < 1 or (tonumber(port) :: number) > 65535) then return nil end
	local user, host = string.match(target, "^([%w._%-]+)@([%w._%-]+)$")
	if not host then host = string.match(target, "^([%w._%-]+)$") end
	if not host or string.sub(host, 1, 1) == "-" or (user and string.sub(user, 1, 1) == "-") then return nil end
	return "ssh " .. (if port then `-p {port} ` else "") .. (if user then `{user}@{host}` else host)
end

local Dialog = ui.component(function(props: { open: State<boolean> }): Node
	local host = ui.use_state("")
	local phase = ui.use_state("form")
	local failure = ui.use_state("")
	local bridge = ui.use_state("")
	local key = ui.use_state("")
	local copied = ui.use_state(0)
	local terminal: string? = nil
	local generation = 0
	local was_open = props.open:peek()
	local function close_terminal()
		generation += 1
		if key:peek() ~= "" then
			local ok, term = pcall(api.term, key:peek())
			if ok and term then pcall(function() term:close() end) end
		end
		if terminal then api.close(terminal, nil):after(function() end, function() end) end
		terminal = nil
		bridge:set("")
		phase:set("form")
	end
	ui.effect(function()
		local now = props.open:get()
		if was_open and not now then close_terminal() end
		was_open = now
	end)
	local function connect()
		local command = M.ssh_command(host:peek())
		if not command then
			failure:set("Enter a hostname or SSH alias, optionally with a user and port, such as user@example.com:22.")
			return
		end
		failure:set("")
		phase:set("opening")
		generation += 1
		local attempt = generation
		serial += 1
		key:set(`remote-ssh:{serial}`)
		api.start({ chat = `remote-ssh:{serial}` }):after(function(r: any)
			if attempt ~= generation then
				return
			end
			bridge:set(r.command)
			-- Mount the bridge before claiming: it creates the engine terminal.
			phase:set("terminal")
			api.claimed(r.claim):after(function(id: string)
				if attempt ~= generation then
					api.close(id, nil):after(function() end, function() end)
					return
				end
				terminal = id
				api.write(id, nil, command .. "\n"):after(function() end, function(err: any)
					failure:set(tostring(err))
				end)
			end, function(err: any)
				if attempt == generation then failure:set(tostring(err)); phase:set("form") end
			end)
		end, function(err: any)
			if attempt == generation then failure:set(tostring(err)); phase:set("form") end
		end)
	end
	return ds.Dialog {
		open = props.open,
		title = "Add a remote machine",
		body = "Connect to a Linux machine with SSH, or run the setup commands in a terminal on that machine. Sign in to the same account to add it to Devices.",
		size = "lg",
		confirm = { label = "Done" },
		ui.column {
			w_full = true,
			gap = "$space.3",
			ui.row {
				w_full = true,
				items = "end",
				gap = "$space.2",
				ds.TextField { id = "remote-ssh-host", value = host, label = "SSH host", placeholder = "user@host:port or SSH alias", grow = 1 },
				ds.Button { id = "remote-ssh-connect", disabled = function(): boolean return phase:get() ~= "form" end, on_click = connect, "Connect" },
			},
			ui.show(function(): boolean return failure:get() ~= "" end, ui.text { function(): string return failure:get() end, color = "$danger", text_size = "$font.size.sm" }),
			ui.presence(function(): string return phase:get() end, function(current: string): Node
				if current == "opening" then return ui.text { "Opening terminal…", color = "$text.secondary" } end
				if current ~= "terminal" then return ui.div {} end
				local term = api.term(key:peek(), { command = bridge:peek(), cwd = "~" })
				ui.after(0, function() if term and term.focus then term:focus() end end)
				return ui.column {
					w_full = true, h = 260, p = "$space.2", rounded = "$radius.md", bg = "$zeron.secondary.bg",
					api.view { term = term, label = "SSH terminal", relative = true, w_full = true, grow = 1, min_h = 0 },
				}
			end, { w_full = true }),
			ui.text { "On the remote machine, run each command in order. Complete sign-in before starting the service.", text_size = "$font.size.sm", color = "$text.secondary" },
			ui.column {
				w_full = true, gap = "$space.1",
				table.unpack((function(): { Node }
					local rows = {}
					for i, command in STEPS do
						table.insert(rows, ui.row {
							w_full = true, items = "center", gap = "$space.2",
							ui.text { `{i}. {command}`, grow = 1, text_size = "$font.size.sm", color = "$text.secondary" },
							ds.Button {
								id = `remote-copy-step-{i}`, tone = "secondary", size = "sm",
								on_click = function() ui.clipboard.write(command); copied:set(i) end,
								function(): string return if copied:get() == i then "Copied" else "Copy" end,
							},
						})
					end
					return rows
				end)()),
			},
			ui.text { "Devices on the same account can read and write each other's workspace files. Only connect machines you trust.", text_size = "$font.size.sm", color = "$text.secondary" },
		},
	}
end)

function M.Dialog(open: State<boolean>): Node
	return Dialog { open = open }
end

return M
