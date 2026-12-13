@echo off
setlocal
:: Runs Prefix.ps1. Everything you type after the command is handed to PowerShell as-is,
:: so $true, $false, $(...) and other PowerShell syntax work.

if not exist "%~dp0Prefix.ps1" (
	echo Could not find Prefix.ps1!
	echo Move this file to the directory where Prefix.ps1 exists.
	exit /b 1
)

set "powershell="
where /q pwsh.exe
if not errorlevel 1 (
	for /f "usebackq delims=" %%P in (`where pwsh.exe`) do if not defined powershell set "powershell=%%P"
) else (
	where /q powershell.exe
	if errorlevel 1 (
		echo Could not find PowerShell!
		echo Install Windows PowerShell or PowerShell 7
		echo Tip: Install PowerShell 7 with this command: winget install --id Microsoft.PowerShell
		exit /b 1
	)
	for /f "usebackq delims=" %%P in (`where powershell.exe`) do if not defined powershell set "powershell=%%P"
)

set "PRX_SCRIPT=%~dp0Prefix.ps1"
set "PRX_ARGS=%*"

if /i "%~1"=="--help" goto help
if /i "%~1"=="-help" goto help
if "%~1"=="/?" goto help

:: the argument text is evaluated by PowerShell itself (not parsed by -File)
"%powershell%" -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Expression ('& $env:PRX_SCRIPT ' + $env:PRX_ARGS)"
exit /b %ERRORLEVEL%

:help
"%powershell%" -NoProfile -ExecutionPolicy Bypass -Command "Get-Help $env:PRX_SCRIPT -Full"
exit /b %ERRORLEVEL%
