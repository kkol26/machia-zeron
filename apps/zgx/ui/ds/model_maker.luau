-- Model families and maker marks follow the Models.dev canonical catalog.
-- OpenCode's provider ID may be a gateway, so the model family takes precedence.
local MAKERS: { [string]: string } = {
	anthropic = "provider-anthropic",
	openai = "provider-openai",
	["openai-api"] = "provider-openai",
	google = "provider-gemini",
	xai = "grok",
	deepseek = "provider-deepseek",
	minimax = "maker-minimax",
	moonshotai = "maker-moonshotai",
	["moonshotai-cn"] = "maker-moonshotai",
	zai = "maker-zhipuai",
	["zai-coding-plan"] = "maker-zhipuai",
	zhipuai = "maker-zhipuai",
	["zhipuai-coding-plan"] = "maker-zhipuai",
	xiaomi = "maker-xiaomi",
	alibaba = "maker-alibaba",
	["alibaba-cn"] = "maker-alibaba",
	mistral = "maker-mistral",
	meta = "maker-meta",
	reflection = "maker-reflection",
	stepfun = "maker-stepfun",
	poolside = "maker-poolside",
	tencent = "maker-tencent",
	thinkingmachines = "maker-thinkingmachines",
	meituan = "maker-meituan",
	longcat = "maker-meituan",
	["arcee-ai"] = "maker-arcee",
	inclusionai = "maker-inclusionai",
	recursive = "maker-recursive",
	cohere = "cohere",
	nvidia = "nvidia",
}

local FAMILIES: { { string } } = {
	{ "claude-", "anthropic" },
	{ "gpt-", "openai" }, { "codex-", "openai" },
	{ "o1", "openai" }, { "o3", "openai" }, { "o4", "openai" },
	{ "gemini-", "google" }, { "gemma-", "google" },
	{ "grok-", "xai" },
	{ "deepseek-", "deepseek" },
	{ "minimax-", "minimax" },
	{ "kimi-", "moonshotai" }, { "moonshot-", "moonshotai" },
	{ "glm-", "zhipuai" },
	{ "mimo-", "xiaomi" },
	{ "qwen", "alibaba" }, { "qwq-", "alibaba" },
	{ "mistral-", "mistral" }, { "codestral-", "mistral" }, { "devstral-", "mistral" },
	{ "llama-", "meta" }, { "muse-", "meta" },
	{ "beam-", "reflection" },
	{ "step-", "stepfun" },
	{ "laguna-", "poolside" },
	{ "hy3", "tencent" }, { "hy4", "tencent" }, { "hunyuan-", "tencent" },
	{ "inkling-", "thinkingmachines" },
	{ "longcat-", "meituan" },
	{ "trinity-", "arcee-ai" },
	{ "ling-", "inclusionai" }, { "ring-", "inclusionai" }, { "llada", "inclusionai" },
	{ "flint-", "recursive" },
	{ "north-", "cohere" }, { "command-", "cohere" },
	{ "nemotron-", "nvidia" },
}

return function(harness: string?, model: string?, provider: string?, infer_family: boolean?): string?
	local value = string.lower(model or "")
	local open_code = harness == "opencode" or string.sub(value, 1, 9) == "opencode/"
	if not open_code and not infer_family then
		return nil
	end
	local id = string.match(value, "([^/]+)$") or ""
	for _, family in FAMILIES do
		if string.sub(id, 1, #family[1]) == family[1] then
			return MAKERS[family[2]]
		end
	end
	-- Custom OpenCode providers may supply a qualified model id.
	for part in string.gmatch(value, "([^/]+)/") do
		if MAKERS[part] then return MAKERS[part] end
	end
	return MAKERS[string.lower(provider or "")] or (if open_code then "opencode" else nil)
end
