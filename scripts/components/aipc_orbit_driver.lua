-- 新版矿车
local language = aipGetModConfig("language")
local devMode = aipGetModConfig("dev_mode") == "enabled"

-- 文字描述
local LANG_MAP = {
	english = {
		EXIT = "Arrow keys move. Move the mouse to adjust the third-person view. X exits; V changes view.",
	},
	chinese = {
		EXIT = "方向键控制，第三视角可移动鼠标调整方向和俯仰，X 键退出，V 键切换视角",
	},
}

local LANG = LANG_MAP[language] or LANG_MAP.english

STRINGS.CHARACTERS.GENERIC.DESCRIBE.AIP_MINECAR_EXIT = LANG.EXIT

----------------------------------- 服务端 -----------------------------------
local function onFlyDirty(inst)
	if
		inst.components.aipc_flyer_sc ~= nil and
		not inst.components.aipc_flyer_sc:IsFlying() and
		inst.components.aipc_orbit_driver ~= nil
	then	-- 我们准备继续驾驶了
		inst.components.aipc_orbit_driver:TryContinue()
	end
end


------------------------------------ 无状态方法 ------------------------------------
local function findClosestPoint(inst)
	local linkList = aipFindNearEnts(inst, { "aip_glass_orbit_point" }, 3)
	return linkList[1]
end

local function findPoints(current, excluded, routeProvider)
	-- 临时线路可直接提供下一端点，其余矿车继续通过附近连接自动寻路。
	if routeProvider ~= nil then
		return routeProvider(current, excluded) or {}
	end
	local linkList = aipFindNearEnts(current, { "aip_glass_orbit_link" }, 25)

	local includedLinks = aipFilterTable(linkList, function(link)
		return	link.components.aipc_orbit_link ~= nil and
				link.components.aipc_orbit_link:Includes(current) and
				not link.components.aipc_orbit_link:Includes(excluded)
	end)

	local orbitPointList = {}

	for i, link in ipairs(includedLinks) do
		local anotherPoint = link.components.aipc_orbit_link:GetAnother(current)
		table.insert(orbitPointList, anotherPoint)
	end

	return orbitPointList
end

-- 计算轨道端点对应的乘坐高度；端点间再做线性插值，避免坡道起点净空突跳。
local function RideHeight(trackY, groundHeight, clearance)
	return trackY <= groundHeight and trackY or trackY + clearance
end

----------------------------------- 服务端 -----------------------------------
local Driver = Class(function(self, player)
	self.inst = player
	self.minecar = nil
	self.orbitPoint = nil
	self.nextOrbitPoint = nil
	self.speed = 15
	self.speedMulti = 0.25	-- 速度修正，如上下坡会加减速度
	self.ySpeed = 20
	self.groundHeight = 0.05
	self.rideClearance = 0.1
	self.verticalGravityCompensation = 0
	self.useVerticalFeedForward = false
	self.lastVerticalControl = nil
	self.routeProvider = nil

	self.lastRotate = nil	-- 上一次的角度，如果大反转，说明已经超出去了

	self.inst:ListenForEvent("aipc_flyer_flying_dirty", onFlyDirty)

	-- 死亡、被攻击、落水 都退出开车状态
	local function stopDrving()
		self:AbortDrive()
	end

	self.inst:ListenForEvent("death", stopDrving)
	self.inst:ListenForEvent("attacked", stopDrving)
	self.inst:ListenForEvent("onsink", stopDrving)
end)

-- 设置可选的线路端点提供器，供临时单线复用原矿车运动逻辑。
function Driver:SetRouteProvider(provider)
	self.routeProvider = provider
end

-- 是否可以开车状态
function Driver:IsInvalidDriver()
	if
		(self.inst.components.health ~= nil and self.inst.components.health:IsDead())
		or not self.inst:IsValid()
		or self.inst:IsInLimbo()
	then
		return true
	end

	return false
end

function Driver:CanDrive()
	return self:IsInvalidDriver() == false and self.minecar ~= nil
end

function Driver:UseMineCar(minecar, orbitPoint)
	if self:IsInvalidDriver() or minecar == nil then
		return false
	end

	self.minecar = minecar
	self.orbitPoint = orbitPoint

	-- 玩家提示
	if self.inst.components.talker ~= nil then
		self.inst.components.talker:Say(
			STRINGS.CHARACTERS.GENERIC.DESCRIBE.AIP_MINECAR_EXIT
		)
	end

	-- 司机上车了
	local pt = orbitPoint:GetPosition()
	self.minecar:Hide()

	self.inst.Physics:Teleport(pt.x, pt.y, pt.z)
	self.inst.sg:GoToState("aip_drive")
	self.inst:AddTag("aip_orbit_driver")

	MakeGhostPhysics(self.inst, 1, .5)

	self.inst.components.aipc_orbit_driver_client.isDriving:set(true)

	return true
end

function Driver:isDriving()
	return self.minecar ~= nil
end

-- 尝试继续驾驶，比如被飞行图腾带走了。落地后可以再找一下附近的轨道点，继续开下去。
function Driver:TryContinue()
	if self:isDriving() then
		local orbitPoint = findClosestPoint(self.inst)

		if orbitPoint ~= nil then
			self.orbitPoint = orbitPoint

			local nextPoints = findPoints(orbitPoint)
			if #nextPoints == 1 then
				self.nextOrbitPoint = nextPoints[1]

				local pt = self.orbitPoint:GetPosition()
				self.inst.Physics:Teleport(pt.x, pt.y, pt.z)

				-- 标记完了，走吧
				self.inst:StartUpdatingComponent(self)
			end

		else -- 没有就不开车了
			self:AbortDrive()
		end
	end
end

------------------------------- 开车啦 ------------------------------------------------
-- 如果没有在运行，则找下一个可过去的点开过去
function Driver:DriveFromPoint(angle)
	self.nextOrbitPoint = nil
	self.lastRotate = nil

	-- 找到附近所有的连接器，对应的端点
	local orbitPointList = findPoints(self.orbitPoint, nil, self.routeProvider)

	-- 找到角度最匹配的连接点
	local targetPoint = nil
	local minAngle = 90
	local srcOrbitPointPos = self.orbitPoint:GetPosition()

	for i, anotherPoint in ipairs(orbitPointList) do
		local toPointAngle = aipGetAngle(srcOrbitPointPos, anotherPoint:GetPosition())
		local diffAngle = aipDiffAngle(angle, toPointAngle)

		if diffAngle < minAngle then
			minAngle = diffAngle
			targetPoint = anotherPoint
		end
	end

	-- 没找到就算了
	if targetPoint == nil then
		return
	end

	-- 开过去吧
	self.nextOrbitPoint = targetPoint

	self.inst:StartUpdatingComponent(self)
end

-- 如果是驾驶过程中，则看看是不是顺路，不顺路则返回
function Driver:DriveBack(angle)
	local orbitAngle = aipGetAngle(self.orbitPoint:GetPosition(), self.nextOrbitPoint:GetPosition())

	if aipDiffAngle(angle, orbitAngle) > 90 then
		local tmpOrbitPoint = self.nextOrbitPoint
		self.nextOrbitPoint = self.orbitPoint
		self.orbitPoint = tmpOrbitPoint
		self.lastRotate = nil
	end
end

function Driver:DriveTo(x, z, exit)
	if not self:CanDrive() then
		return
	end

	-- 退出了就不要做什么操作了
	if exit then
		self:AbortDrive()
		return
	end

	local angle = aipGetAngle(Vector3(0, 0, 0), Vector3(x, 0, z))
	
	if self.nextOrbitPoint == nil then
		self:DriveFromPoint(angle)
	else
		self:DriveBack(angle)
	end
end

function Driver:StopDrive()
	self.inst:StopUpdatingComponent(self)
	self.inst.Physics:Stop()
end

function Driver:AbortDrive()
	self:StopDrive()
	self.inst:RemoveTag("aip_orbit_driver")
	MakeCharacterPhysics(self.inst, 75, .5)

	-- 矿车掉落
	if self.minecar ~= nil then
		self.inst.sg:GoToState("idle")

		local pt = self.inst:GetPosition()
		self.minecar:Show()
		self.inst.Physics:Teleport(pt.x, pt.y, pt.z)
		self.minecar.Physics:Teleport(pt.x, pt.y, pt.z)

		self.minecar:RemoveTag("NOCLICK")
		self.minecar:RemoveTag("fx")

		if self.minecar.components.lootdropper ~= nil then
			self.minecar.components.lootdropper:FlingItem(self.minecar, pt)
		end

		if self.minecar.components.inventoryitem ~= nil then
			self.minecar.components.inventoryitem.canbepickedup = true
		end

		-- 用完即弃
		if self.minecar.components.finiteuses ~= nil then
			self.minecar.components.finiteuses:Use()

			if self.minecar.components.finiteuses:GetUses() <= 0 then
				aipReplacePrefab(self.minecar, "collapse_big")
			end
		end
	end

	-- 清空状态
	self.minecar = nil
	self.orbitPoint = nil
	self.nextOrbitPoint = nil

	self.inst.components.aipc_orbit_driver_client.isDriving:set(false)
end

-- 每帧继续沿原矿车朝向设置运动向量，并对坡道纵向速度做连续补偿。
function Driver:OnUpdate(dt)
	-- 如果是飞行状态，我们就暂时停手
	if
		self.inst.components.aipc_flyer_sc ~= nil and
		self.inst.components.aipc_flyer_sc:IsFlying()
	then
		self:StopDrive()
		return
	end

	local hackY = 0.05
	local hackOffsetY = 0.1

	local pos = self.inst:GetPosition()
	local sourcePos = self.orbitPoint ~= nil and self.orbitPoint:GetPosition() or nil

	-- 如果是空中的，则要保持空中飞行状态
	if
		self.orbitPoint ~= nil and
		self.nextOrbitPoint == nil and
		sourcePos.y > hackY
	then
		local targetY = RideHeight(sourcePos.y, self.groundHeight or hackY,
			self.rideClearance or hackOffsetY)
		local gravityCompensation = self.verticalGravityCompensation or 0
		local ySpeed = (targetY - pos.y) * self.ySpeed + gravityCompensation
		if devMode then
			self.lastVerticalControl = { sourceY = sourcePos.y, targetY = sourcePos.y,
				trackY = sourcePos.y, rideY = targetY, progress = 1, slope = 0,
				feedForward = 0, gravityCompensation = gravityCompensation, motorY = ySpeed }
		end
		self.inst.Physics:SetMotorVel(0, ySpeed, 0)
		return
	end

	-- TODO: 如果运动无效，应该断开移动才对
	if self.orbitPoint == nil or self.nextOrbitPoint == nil then
		self:StopDrive()
		return
	end

	-- 数据准备
	local targetPos = self.nextOrbitPoint:GetPosition()

	local totalDist = aipDist(sourcePos, targetPos)
	if totalDist <= 0.001 then
		self:StopDrive()
		return
	end
	local currentDist = aipDist(pos, sourcePos)
	local progress = math.min(1, currentDist / totalDist)
	local sourceRideY = RideHeight(sourcePos.y, self.groundHeight or hackY,
		self.rideClearance or hackOffsetY)
	local targetRideY = RideHeight(targetPos.y, self.groundHeight or hackY,
		self.rideClearance or hackOffsetY)
	local targetY = sourceRideY + (targetRideY - sourceRideY) * progress

	-- 根据上下坡加减速度
	local speedX  = self.speed
	if targetPos.y > sourcePos.y then
		speedX = speedX - self.speed * self.speedMulti
	elseif targetPos.y < sourcePos.y then
		speedX = speedX + self.speed * self.speedMulti
	end

	-- 如果玩家在读标识牌则减速
	if
		self.inst.components.timer ~= nil and
		self.inst.components.timer:TimerExists("aip_reading_sign")
	then
		speedX = speedX * 0.4
	end

	-- 向目标移动
	local slope = (targetRideY - sourceRideY) / totalDist
	local feedForward = self.useVerticalFeedForward and slope * speedX or 0
	local gravityCompensation = targetY > (self.groundHeight or hackY)
		and (self.verticalGravityCompensation or 0) or 0
	local ySpeed = (targetY - pos.y) * self.ySpeed + feedForward + gravityCompensation
	-- 纵向控制快照只供开发模式的逐帧诊断读取。
	if devMode then
		self.lastVerticalControl = { sourceY = sourcePos.y, targetY = targetPos.y,
			trackY = sourcePos.y + (targetPos.y - sourcePos.y) * progress,
			rideY = targetY, progress = progress, slope = slope,
			feedForward = feedForward, gravityCompensation = gravityCompensation, motorY = ySpeed }
	end
	self.inst:ForceFacePoint(targetPos.x, 0, targetPos.z)
	self.inst.Physics:SetMotorVel(speedX, ySpeed, 0)

	-- 角度变化也可能是已经到了
	local rotate = self.inst.Transform:GetRotation()
	local largeTurn = false

	if self.lastRotate ~= nil then
		local rotateDiff = rotate - self.lastRotate
		rotateDiff = (rotateDiff + 360 + 180) % 360 - 180
		largeTurn = math.abs(rotateDiff) > 90
	end

	-- 如果到达了就选择下一个目标
	local playerPos = self.inst:GetPosition()
	local dist = aipDist(playerPos, targetPos)

	if dist < .2 or largeTurn then
		-- 矿车位移到玩家位置
		self.minecar.Physics:Teleport(targetPos.x, targetPos.y, targetPos.z)

		local points = findPoints(self.nextOrbitPoint, self.orbitPoint, self.routeProvider)
		local lastRotate = self.lastRotate
		self.orbitPoint = self.nextOrbitPoint
		self.nextOrbitPoint = nil
		self.lastRotate = nil

		if #points == 1 then
			self.nextOrbitPoint = points[1]

			local nextPoint = self.nextOrbitPoint:GetPosition()
			self.inst:ForceFacePoint(nextPoint.x, 0, nextPoint.z)

		else
			-- 没有新的地点，我们就重置一下位置 和 角度
			self.inst.Physics:Teleport(targetPos.x, playerPos.y, targetPos.z)
			self.inst.Physics:SetMotorVel(0, ySpeed, 0)

			if lastRotate ~= nil then
				self.inst.Transform:SetRotation(lastRotate)
			end

			-- 如果在地面上，则停止驾驶
			if targetPos.y <= hackY then
				self:StopDrive()
				return
			end
		end
	else
		self.lastRotate = rotate
	end
end

return Driver
