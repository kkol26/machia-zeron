--!strict

local tasks = require("@account/tasks")

local M = {}
export type Track = {
	id: number,
	name: string,
	stages: { tasks.ResolvedSdlcStage },
	implementation: string?,
	candidates: { number },
}

local function implementation(stages: { tasks.ResolvedSdlcStage }): string?
	local first: string? = nil
	local parallel: string? = nil
	for _, stage in stages do
		if stage.kind == "work" then
			if stage.id == "implementation" then return stage.id end
			first = first or stage.id
			if not stage.council and #(stage.models or {}) > 1 then parallel = parallel or stage.id end
		end
	end
	return parallel or first
end

function M.resolve(task: tasks.ProjectTask, candidates: { tasks.CandidateEntry }): { Track }
	local shared = task.sdlcStages or {}
	local tracks: { Track } = {}
	local by_id: { [number]: Track } = {}
	for _, source in task.sdlcTracks or {} do
		local stages = if source.stages and #source.stages > 0 then source.stages else shared
		local track: Track = {
			id = source.id,
			name = if source.name and source.name ~= "" then source.name else `Track {source.id}`,
			stages = stages,
			implementation = implementation(stages),
			candidates = {},
		}
		table.insert(tracks, track)
		by_id[track.id] = track
	end
	if #tracks == 0 and #shared > 0 then
		local track: Track = { id = 1, name = "Workflow", stages = shared, implementation = implementation(shared), candidates = {} }
		table.insert(tracks, track)
	end
	for index, candidate in candidates do
		local attempt = candidate.attempt
		if not attempt or not attempt.superseded then
			local id = if attempt then attempt.workflowTrackId or attempt.pairIndex else candidate.track_id
			local track = by_id[id or 0]
			track = track or tracks[1]
			if track then table.insert(track.candidates, index) end
		end
	end
	return tracks
end

function M.can_choose(task: tasks.ProjectTask, candidate: tasks.CandidateEntry): boolean
	local attempt = candidate.attempt
	return task.status.kind == "needsHumanReview"
		and (task :: any).stopIntent == nil
		and attempt ~= nil and attempt.status == "passed" and not attempt.superseded
		and (attempt.generation or 0) == ((task :: any).attemptGeneration or 0)
		and type(attempt.candidateRevision) == "string" and attempt.candidateRevision ~= ""
end

return M
