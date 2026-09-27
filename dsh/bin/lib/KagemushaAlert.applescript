-- Kagemusha Alert.app —— 事件流查看器 / 未确认告警面板（2026-09-26）
-- 源文件：~/.files/dsh/bin/lib/KagemushaAlert.applescript（用「脚本编辑器 Script Editor」直接打开即可修改）
-- 依赖：~/.files/dsh/bin/lib/notify.sh ；事件流 ~/.dsh/logs/notify-events.jsonl
-- 重新编译：osacompile -o ~/Applications/Kagemusha Alert.app ~/.files/dsh/bin/lib/KagemushaAlert.applescript

property notifyLib : "/Users/lijc/.files/dsh/bin/lib/notify.sh"
property notifyApp : "/Users/lijc/Applications/Kagemusha Notify.app/Contents/MacOS/KagemushaNotify"
property eventLog : "/Users/lijc/.dsh/logs/notify-events.jsonl"

on run
	set btn to "刷新"
	repeat
		set msg to "最近事件：" & return & my recentEvents(5) & return & "未确认告警：" & return & my pendingText(4)
		try
			set r to display dialog msg buttons {"刷新", "确认全部", "打开事件流", "关闭"} default button btn with title "Kagemusha Alert" with icon note giving up after 600
		on error number -128
			exit repeat
		end try
		if gave up of r then exit repeat
		set btn to button returned of r
		if btn is "关闭" then
			exit repeat
		else if btn is "确认全部" then
			try
				do shell script quoted form of notifyLib & " ack all"
			end try
		else if btn is "打开事件流" then
			do shell script "nohup " & quoted form of notifyApp & " events --lines 300 >/dev/null 2>&1 &"
		end if
	end repeat
end run

on trim(raw, n)
	if raw is "" then return "（无）"
	set out to ""
	repeat with ln in paragraphs of raw
		set s to (ln as text)
		if (count of characters of s) > n then set s to (text 1 thru n of s) & "…"
		set out to out & s & return
	end repeat
	return out
end trim

on recentEvents(n)
	try
		set raw to do shell script quoted form of notifyLib & " events " & n
	on error
		return "（读取失败）"
	end try
	return my trim(raw, 74)
end recentEvents

on pendingText(n)
	try
		set raw to do shell script quoted form of notifyLib & " pending"
	on error
		return "（读取失败）"
	end try
	return my trim(raw, 74)
end pendingText
