@echo off
chcp 936 >nul 2>&1
setlocal
set FLAG=C:\Users\test_\ollama-pause.flag
set LOG=C:\Users\test_\ollama-game-toggle.log
set TASKS=ollama-serve ollama-day-start ollama-night-stop
echo.
echo   ===== ollama 游戏模式开关 =====
echo.
if exist "%FLAG%" goto resume

echo   [暂停中] 正在释放显存并停用 ollama ...
rem 1) 立即卸载模型：显存马上还给游戏（这一步不需要管理员权限）
rem    用 PowerShell 传 JSON，避免 cmd 引号转义把 JSON 弄坏；结果写日志可自证
powershell -NoProfile -Command "$b=@{model='qwen3:8b';keep_alive=0}|ConvertTo-Json; try{Invoke-RestMethod -Uri http://127.0.0.1:11434/api/generate -Method Post -ContentType 'application/json' -Body $b -TimeoutSec 10|Out-Null; 'UNLOAD-OK'}catch{'UNLOAD-FAIL: ' + $_.Exception.Message}" >> "%LOG%" 2>&1
rem 2) 立旗：Mac 侧与看门狗都会尊重它，不再把 ollama 拉回来
>"%FLAG%" echo paused %date% %time%
rem 3) 尽力停服（桌面双击是 UAC 过滤令牌，这几步可能被拒；被拒则由 SYSTEM 看门狗兜底）
for %%T in (%TASKS%) do schtasks /Change /TN %%T /DISABLE >nul 2>&1
schtasks /End /TN ollama-serve >nul 2>&1
taskkill /IM ollama.exe /F >nul 2>&1
taskkill /IM llama-server.exe /F >nul 2>&1
echo [%date% %time%] PAUSE >> "%LOG%"
echo.
echo   [已暂停] 模型已卸载，显存已释放。
echo   若此处提示权限不足，游戏本看门狗会在 1 分钟内完成停服。
echo.
echo   注意：暂停期间 DSH 的记忆处理会暂停（hindsight daemon 停用），不会改走云端；
echo         游戏结束后双击本文件即自动恢复（Mac 侧每分钟检查旗标）。
echo   游戏结束后，再双击本文件即可恢复。
echo.
timeout /t 10 /nobreak >nul 2>&1
exit /b

:resume
echo   [恢复中] 正在重新启用 ollama ...
del "%FLAG%" >nul 2>&1
for %%T in (%TASKS%) do schtasks /Change /TN %%T /ENABLE >nul 2>&1
schtasks /Run /TN ollama-serve >nul 2>&1
schtasks /Run /TN ollama-day-start >nul 2>&1
echo [%date% %time%] RESUME >> "%LOG%"
echo.
echo   [已恢复] 自启任务已启用，ollama 已请求启动。
echo   模型会在首次调用时自动加载，记忆处理回到本地算力。
echo.
timeout /t 8 /nobreak >nul 2>&1
exit /b
