@echo off
set powershell=
if not exist "%~dp0Prefix.ps1" (
	echo Could not find Prefix.ps1!
	echo Move this file to the directory where Prefix.ps1 exsits.
	exit /b 1
)
where pwsh.exe >nul 2>&1
if errorlevel 1 (
	where powershell.exe >nul 2>&1
	if errorlevel 1 (
		echo Could not find PowerShell!
		echo Install Windows PowerShell or PowerShell 7
		echo Tip: Install PowerShell 7 with this command: winget install --id Microsoft.PowerShell
		exit /b 1
	) else for /f "usebackq delims=" %%P in (`where powershell.exe`) do set "powershell=%%P"
) else for /f "usebackq delims=" %%P in (`where pwsh.exe`) do set "powershell=%%P"

if /i "%1" == "--help" (
	"%powershell%" -NoProfile -Command "Get-Help '%~dp0Prefix.ps1'" 
	exit /b "%errorlevel%"
)

if /i "%1" == "-Help" (
	"%powershell%" -NoProfile -Command "Get-Help '%~dp0Prefix.ps1'" 
	exit /b "%errorlevel%"
)

"%powershell%" -ExecutionPolicy Bypass -File "%~dp0Prefix.ps1" %*
exit /b %ERRORLEVEL%