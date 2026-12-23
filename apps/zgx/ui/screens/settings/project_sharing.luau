--!strict
local ds = require("@ds")
local host = require("@app/screens/settings/host")

local M = {}
local role_names = {
	owner = "Owner",
	member = "Member",
	communityContributor = "Community Contributor",
}
local permissions = {
	{ "boardRead", "Read the shared board" },
	{ "boardWrite", "Edit the shared board" },
	{ "pathsRead", "See shared paths" },
	{ "sourceRead", "Read shared source" },
	{ "inviteManage", "Create invitations" },
	{ "decisionWrite", "Record decisions" },
	{ "executionRequest", "Request execution" },
	{ "integrationRequest", "Request integration" },
	{ "spend", "Use project funding" },
}
local status_names = {
	loading = "Checking project access…",
	disabled = "Project sharing is unavailable on this engine.",
	signedOut = "Sign in to manage project sharing.",
	localProject = "This checkout is local.",
	connected = "Project access confirmed.",
	stale = "Project access could not be refreshed. Try again when connected.",
	revoked = "Your access to this shared project ended.",
}

function M.view(checkout_id: string): Node
	local state = ui.use_state({ status = "loading" } :: any)
	local error_text = ui.use_state("")
	local busy = ui.use_state(false)
	local invitation = ui.use_state("")
	local org_id = ui.use_state("")
	local project_id = ui.use_state("")
	local token = ui.use_state("")
	local selected_role = ui.use_state("member")
	local draft = ui.use_state(nil :: any)
	local disposed = false
	ui.on_cleanup(function()
		disposed = true
		invitation:set("")
		token:set("")
	end)

	local function call(action: string, options: any?)
		if disposed or busy:peek() then return end
		local args = options or {}
		args.action = action
		args.checkoutId = checkout_id
		busy:set(true)
		if action ~= "refresh" then error_text:set("") end
		host.call("sharing.project", args):after(function(value: any)
			if disposed then return end
			busy:set(false)
			error_text:set("")
			if value.status == "local" then value.status = "localProject" end
			local previous = state:peek()
			state:set(value)
			if value.status ~= "connected" then
				invitation:set("")
				draft:set(nil)
			elseif value.invite then
				invitation:set(value.invite.token)
			end
			if value.access and previous.access and value.access.revision ~= previous.access.revision then
				draft:set(nil)
			end
			if action == "accept" or value.status == "signedOut" or value.status == "revoked" then
				token:set("")
			end
		end, function(err: any)
			if disposed then return end
			busy:set(false)
			error_text:set(tostring(err.message or "Project sharing request failed."))
			if action == "refresh" then
				state:set({ status = "stale", room = state:peek().room })
				invitation:set("")
				draft:set(nil)
			end
		end)
	end

	local function refresh()
		if disposed then return end
		if state:peek().status ~= "disabled" then
			call("refresh")
			ui.after(10000, refresh)
		end
	end
	call("refresh")
	ui.after(10000, refresh)

	local function link(action: string)
		call(action, {
			room = { orgId = org_id:peek(), projectId = project_id:peek() },
			token = if action == "accept" then token:peek() else nil,
		})
	end
	local function no_room(): boolean
		return busy:get() or org_id:get() == "" or project_id:get() == ""
	end
	local function role_label(role: string): string
		return (role_names :: { [string]: string })[role] or role
	end
	local function choose_role(role: string)
		selected_role:set(role)
		draft:set(nil)
	end
	local function role_choice(role: string): Node
		return ui.presence(function() return selected_role:get() == role end, function(selected: boolean): Node
			return ds.Button {
				size = "sm", tone = if selected then "primary" else "secondary",
				on_click = function() choose_role(role) end,
				ui.text { role_label(role) },
			}
		end)
	end
	local function selected_permissions(): any
		local access = state:get().access
		for _, preset in (if access then access.roles else {}) do
			if preset.role == selected_role:get() then return preset.permissions end
		end
		return {}
	end
	local function copy_invitation()
		local room = state:peek().room
		local invite = invitation:peek()
		if room and invite ~= "" then
			ui.clipboard.write(room.orgId .. "/" .. room.projectId .. "\n" .. invite)
		end
	end

	return ds.Settings.Page {
		title = "Project sharing",
		ds.Settings.Section {
			title = "Checkout access",
			ds.Settings.Group {
				ds.Settings.Row {
					label = function(): string
						return (status_names :: { [string]: string })[state:get().status] or "Project access"
					end,
					description = function(): string
						local room = state:get().room
						return if room then room.orgId .. "/" .. room.projectId else ""
					end,
					control = ds.Button {
						id = "project-sharing-refresh", size = "sm", tone = "secondary",
						disabled = function() return busy:get() or state:get().status == "disabled" end,
						on_click = function() call("refresh") end,
						ui.text { "Refresh" },
					},
				},
				ui.show(function() return error_text:get() ~= "" end, ds.Settings.Row { label = error_text }),
				ui.show(function() return state:get().room ~= nil end, ds.Settings.Row {
					label = "Disconnect this checkout",
					control = ds.Button {
						size = "sm", tone = "secondary", disabled = busy,
						on_click = function() call("unlink") end,
						ui.text { "Disconnect" },
					},
				}),
			},
		},
		ui.show(function() return state:get().status == "localProject" end, ds.Settings.Section {
			title = "Link a shared project",
			ds.Settings.Group {
				ds.Settings.Row { label = "Home organization ID", control = ds.TextField { name = "Home organization ID", value = org_id } },
				ds.Settings.Row { label = "Shared project ID", control = ds.TextField { name = "Shared project ID", value = project_id } },
				ds.Settings.Row { label = "Invitation token", control = ds.TextField { name = "Invitation token", value = token } },
				ds.Settings.Row {
					label = "Share this checkout",
					control = ui.row {
						gap = "$space.2", flex_wrap = true,
						ds.Button { size = "sm", disabled = no_room, on_click = function() link("initialize") end, ui.text { "Create shared project" } },
						ds.Button { size = "sm", disabled = no_room, on_click = function() link("bind") end, ui.text { "Link existing membership" } },
						ds.Button {
							size = "sm", disabled = function() return no_room() or token:get() == "" end,
							on_click = function() link("accept") end, ui.text { "Accept invitation" },
						},
					},
				},
			},
		}),
		ui.show(function()
			local access = state:get().access
			return access ~= nil and access.member.permissions.inviteManage == true
		end, ds.Settings.Section {
			title = "Invitations",
			ds.Settings.Group {
				ds.Settings.Row {
					label = "Invite as",
					description = "Each invitation can be used once and expires after one day.",
					control = ui.row { gap = "$space.2", flex_wrap = true, role_choice("member"), role_choice("communityContributor") },
				},
				ds.Settings.Row {
					label = "Create invitation",
					control = ds.Button {
						id = "project-sharing-invite", size = "sm", disabled = busy,
						on_click = function() call("invite", { role = selected_role:peek(), expiresInSeconds = 86400 }) end,
						ui.text { "Create invitation" },
					},
				},
				ui.show(function() return invitation:get() ~= "" end, ds.Settings.Row {
					label = "Invitation ready",
					control = ds.Button { size = "sm", on_click = copy_invitation, ui.text { "Copy invitation" } },
				}),
			},
		}),
		ui.show(function()
			local access = state:get().access
			return access ~= nil and access.member.role == "owner"
		end, ds.Settings.Section {
			title = "Role presets",
			ds.Settings.Group {
				ds.Settings.Row {
					label = "Owner", description = "All project permissions are fixed for this role.",
				},
				ds.Settings.Row {
					label = "Edit preset",
					control = ui.row { gap = "$space.2", flex_wrap = true, role_choice("member"), role_choice("communityContributor") },
				},
				ui.each(ui.computed(function() return permissions end), function(permission: { string }): Node
					local key = permission[1]
					return ds.Settings.Row {
						label = permission[2],
						control = ds.Button {
							size = "sm", tone = "secondary", disabled = busy,
							on_click = function()
								local next_permissions = table.clone(draft:peek() or selected_permissions())
								next_permissions[key] = not next_permissions[key]
								draft:set(next_permissions)
							end,
							ui.text { function(): string
								return if (draft:get() or selected_permissions())[key] then "Allowed" else "Restricted"
							end },
						},
					}
				end),
				ds.Settings.Row {
					label = "Save permission changes",
					control = ds.Button {
						size = "sm", disabled = function() return busy:get() or draft:get() == nil end,
						on_click = function() call("setRole", { role = selected_role:peek(), permissions = draft:peek() }) end,
						ui.text { "Save preset" },
					},
				},
			},
		}),
		ui.show(function() return state:get().members ~= nil end, ds.Settings.Section {
			title = "Members",
			ds.Settings.Group {
				ui.each(ui.computed(function(): { any } return state:get().members or {} end), function(_member: any, _index: number, current: any): Node
					return ds.Settings.Row {
						label = function(): string return current:get().userId end,
						description = function(): string return role_label(current:get().role) end,
						control = ui.show(function() return current:get().role ~= "owner" end, ds.Button {
							size = "sm", tone = "secondary", disabled = busy,
							on_click = function() call("revoke", { userId = current:peek().userId }) end,
							ui.text { "Revoke access" },
						}),
					}
				end, { key = function(member: any) return member.userId end }),
			},
		}),
		ui.show(function() return state:get().status == "connected" end, ds.Settings.Section {
			title = "Coordination",
			ds.Settings.Group {
				ds.Settings.Row {
					label = "Live editing awareness",
					description = function(): string
						local coord = state:get().coordination
						if coord and coord.disconnected then
							return "Waiting for a complete sync. Project activity may be out of date."
						end
						if coord and coord.scopeWarnings and coord.scopeWarnings > 0 then
							return tostring(coord.scopeWarnings) .. " overlapping scope warning(s) active"
						end
						return "No active path overlaps. Prototype and incognito modes stay private."
					end,
					control = ds.Button {
						size = "sm", tone = "secondary", disabled = busy,
						on_click = function() call("refresh") end,
						ui.text { "Refresh status" },
					},
				},
				ds.Settings.Row {
					label = "Decisions & anchors",
					description = function(): string
						local coord = state:get().coordination
						if coord and coord.staleDecisions and coord.staleDecisions > 0 then
							return tostring(coord.staleDecisions) .. " decision anchor(s) need review"
						end
						return "Versioned rationale persisted; stale and superseded decisions excluded from active guidance."
					end,
				},
				ds.Settings.Row {
					label = "Checkpoints, contracts & delivery",
					description = function(): string
						local coord = state:get().coordination
						if coord then
							local unconfirmed = coord.unconfirmedReceipts or 0
							local warnings = coord.contractWarnings or 0
							return tostring(warnings) .. " contract warning(s) · " .. tostring(unconfirmed) .. " unconfirmed receipt(s)"
						end
						return "Portable SHA-256 checkpoints, local symbol checks, and idempotent delivery receipts active."
					end,
				},
			},
		}),
		ui.show(function()
			local access = state:get().access
			local coord = state:get().coordination
			return state:get().status == "connected" and access ~= nil and access.member.role == "owner" and coord ~= nil and coord.rollout ~= nil
		end, ds.Settings.Section {
			title = "Rollout controls",
			ds.Settings.Group {
				ui.each(ui.computed(function()
					return {
						{ "boardSync", "Validated board sync", "Allow typed board_v1 card updates." },
						{ "liveAwareness", "Live awareness", "Publish active editing scopes and overlap warnings." },
						{ "preTurnBriefing", "Pre-turn briefing", "Inject budgeted coordination context before turns." },
						{ "symbolChecks", "Symbol checks", "Refresh local signatures and contract warnings." },
						{ "sharedDispatch", "Shared dispatch", "Requires an active fenced grant. Turn off to stop new dispatch immediately." },
					}
				end), function(item: { string }): Node
					local flag_key = item[1]
					return ds.Settings.Row {
						label = item[2],
						description = item[3],
						control = ds.Button {
							size = "sm", tone = "secondary", disabled = busy,
							on_click = function()
								local room = state:peek().room
								local coord = state:peek().coordination
								if not room or not coord or not coord.rollout then return end
								local next_flags = table.clone(coord.rollout)
								next_flags[flag_key] = not next_flags[flag_key]
								host.call("sharing.coordination", {
									projectId = room.projectId,
									action = "setRollout",
									isOwner = true,
									flags = next_flags,
								}):after(function()
									if not disposed then call("refresh") end
								end, function(err: any)
									if not disposed then
										error_text:set(tostring(err.message or "Failed to update rollout flag."))
									end
								end)
							end,
							ui.text { function(): string
								local coord = state:get().coordination
								if coord and coord.rollout and coord.rollout[flag_key] then
									return "Enabled"
								end
								return "Off"
							end },
						},
					}
				end),
			},
		}),
		ui.show(function()
			local coord = state:get().coordination
			return state:get().status == "connected" and coord ~= nil and coord.decisions ~= nil and #coord.decisions > 0
		end, ds.Settings.Section {
			title = "Decisions",
			ds.Settings.Group {
				ui.each(ui.computed(function(): { any }
					local coord = state:get().coordination
					return if coord and coord.decisions then coord.decisions else {}
				end), function(_dec: any, _index: number, current: any): Node
					local function cast_vote(approve: boolean)
						local room = state:peek().room
						local d = current:peek()
						if not room or not d then return end
						host.call("sharing.coordination", {
							projectId = room.projectId,
							action = "voteDecision",
							decisionId = d.decisionId,
							version = d.version,
							approve = approve,
						}):after(function()
							if not disposed then call("refresh") end
						end, function(err: any)
							if not disposed then
								error_text:set(tostring(err.message or "Decision vote failed."))
							end
						end)
					end
					return ds.Settings.Row {
						label = function(): string
							local d = current:get()
							return tostring(d.title or d.decisionId) .. " (v" .. tostring(d.version or 1) .. ")"
						end,
						description = function(): string
							local d = current:get()
							return "Status: " .. tostring(d.status or "proposed") .. " · Anchor: " .. tostring(d.anchorState or "valid")
						end,
						control = ui.row {
							gap = "$space.2",
							ds.Button { size = "sm", tone = "secondary", disabled = busy, on_click = function() cast_vote(true) end, ui.text { "Approve" } },
							ds.Button { size = "sm", tone = "secondary", disabled = busy, on_click = function() cast_vote(false) end, ui.text { "Reject" } },
						},
					}
				end, { key = function(d: any) return tostring(d.decisionId) .. "@" .. tostring(d.version) end }),
			},
		}),
	}
end

return M
