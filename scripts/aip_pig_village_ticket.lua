local questConfig = require("configurations/aip_pig_village_quest")

local Ticket = {}

-- 开发测试只消耗本轮指定的碎片堆，保留背包中原有的正式碎片。
local function ConsumeTestFragments(owner, batch)
	local fragment = batch.fragment
	if fragment == nil or not fragment:IsValid()
		or fragment.components.inventoryitem:GetGrandOwner() ~= owner then return 0 end
	local stackable = fragment.components.stackable
	local size = stackable:StackSize()
	local count = math.floor(size / questConfig.TICKET_FRAGMENT_COUNT)
	if count > 0 then
		local remaining = size - count * questConfig.TICKET_FRAGMENT_COUNT
		if remaining == 0 then fragment:Remove() else stackable:SetStackSize(remaining) end
	end
	return count
end

-- 合并玩家物品栏内所有满足三张一组的体验券碎片。
function Ticket.MergeFragments(owner)
	if owner == nil or not owner:IsValid() or owner.components.inventory == nil then
		return 0
	end

	local batch = questConfig.IS_DEV_MODE and owner._aipTrainTestMerge or nil
	local ticketCount
	if batch ~= nil then
		ticketCount = ConsumeTestFragments(owner, batch)
	else
		local _, fragmentCount = owner.components.inventory:Has("aip_train_ticket_fragment", 1)
		ticketCount = math.floor(fragmentCount / questConfig.TICKET_FRAGMENT_COUNT)
		if ticketCount > 0 then
			owner.components.inventory:ConsumeByName("aip_train_ticket_fragment",
				ticketCount * questConfig.TICKET_FRAGMENT_COUNT)
		end
	end
	if ticketCount <= 0 then
		return 0
	end

	for _ = 1, ticketCount do
		local ticket = aipSpawnPrefab(owner, "aip_train_ticket")
		if ticket ~= nil then
			local slot = batch ~= nil and batch.onTicket(ticket) or nil
			if batch == nil or slot ~= nil then
				owner.components.inventory:GiveItem(ticket, slot, owner:GetPosition())
			end
		end
	end

	if owner.components.talker ~= nil then
		owner.components.talker:Say(questConfig.LANG.TICKET_MERGED)
	end
	return ticketCount
end

-- 安排玩家级合并检查，避免多个碎片回调在同一帧重复消费。
function Ticket.ScheduleMerge(owner)
	if owner == nil or not owner:HasTag("player") or owner._aipTrainTicketMergeTask ~= nil then
		return false
	end

	owner._aipTrainTicketMergeTask = owner:DoTaskInTime(0, function(player)
		player._aipTrainTicketMergeTask = nil
		Ticket.MergeFragments(player)
	end)
	return true
end

return Ticket
