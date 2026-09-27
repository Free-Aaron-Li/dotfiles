-- Kagemusha Alert.app —— 告警面板 / 事件流查看器
-- 形态（2026-09-27 先生令「其他提示地方如果可以也可以配置动画，并带上mac自带的透明特性」）：
--   不再用 AppleScript 原生 display dialog（系统 stock alert 面板 **无法**上动效/透明），
--   改为**薄启动器**：直接打开 Kagemusha Notify 的原生 HUD 窗口
--   （NSVisualEffectView .hudWindow 透明材质 + 开窗淡入 + 「确认全部」确认动画 + 标题里的未确认告警计数）。
--   原面板的四项功能依然可用：刷新 = 窗口「刷新」、确认全部 = 窗口「确认全部」、
--   打开事件流 = 本窗口自身、关闭 = 窗口「关闭」。
-- 源文件：~/.files/dsh/bin/lib/KagemushaAlert.applescript（用「脚本编辑器 Script Editor」直接打开即可修改）
-- 重新编译：osacompile -o "$HOME/Applications/Kagemusha Alert.app" ~/.files/dsh/bin/lib/KagemushaAlert.applescript
property notifyApp : "/Users/lijc/Applications/Kagemusha Notify.app"
property panelLines : 60

on run
	-- 先关掉上一次的面板窗（每次 open -n 都是独立进程，不清理会越叠越多——同 AGENTS.md §4「两处坑 ②」）
	do shell script "pkill -f 'KagemushaNotify[ ]events' >/dev/null 2>&1; open -n -a " & quoted form of notifyApp & " --args events --lines " & panelLines
end run
