<#
.SYNOPSIS
  Builds a single-file setup .exe for any folder (no SDK needed, uses Windows' csc.exe).

.EXAMPLE
  .\Prefix.ps1 -Source .\myapp -Name MyApp -AddToPathCheckBox $false -SetupAdmin $true `
     -SetupIcon .\MyAppIcon.ico -InstallToWhatUserPopup $false -InstallLocation $true `
     -DefaultInstallLocation "C:\Program Files\MyApp" -Output .\MyAppSetup\MyAppInstaller.exe `
     -Publisher Cycoatrole -ProductName MyApp -FriendlyName "My App" -CLISetup $false -GUISetup $true

.EXAMPLE
  .\Prefix.ps1                    (no arguments, or -GUIOpen: opens the builder window)

.EXAMPLE
  .\Prefix.ps1 -InstallerFileScript .\MyAppSetup.prx      (alias: -prxr)

  Command-line parameters override values from the .prx file. Add -Verbose for build details.
  The .prx file is only parsed as text (Key: value); nothing in it is ever executed.

.NOTES
  Source                      folder to package (required, here or in the .prx)
  Name                        internal id (file names); default = ProductName or folder name
  ProductName                 product id: default install folder name, Add/Remove Programs key
  FriendlyName (FreindlyName) display name: window titles, shortcut, Add/Remove Programs
  Publisher, Version          exe version info + Add/Remove Programs
  Exe                         main exe inside Source (shortcut / run-as-admin); auto-detected
  Output                      path of the setup exe, or a folder (default .\dist\<Name>Setup.exe)
  SetupIcon                   .ico for the setup exe
  SetupAdmin                  setup always runs elevated (manifest requireAdministrator)
  InstallToWhatUserPopup      ask "current user / all users" (UAC shield on all users)
  InstallLocation             let the user pick the install folder
  DefaultInstallLocation      default folder (all users); %ENV% variables allowed
  DefaultUserInstallLocation  default folder for current-user installs
  AddToPathCheckBox / AddToPath                show the option / its default value
  DesktopShortcutCheckBox / DesktopShortcut    same, for the desktop shortcut
  RunAppAsAdminCheckBox / RunAppAsAdmin        same, for "always run the app as administrator"
  InstallDetails              show the details/summary page before installing
  CLISetup / GUISetup         console wizard / GUI wizard. Both = GUI, and --cli opens the console one
  SetupVerbose                the built setup shows a detailed (verbose) log by default
  SignCertThumbprint          optional: Authenticode-sign the setup with a code-signing cert you own
  TimestampServer             timestamp server used when signing

  Safety rules built into the generated setup:
   * All-users installs must live inside Program Files (a folder only admins can change).
   * Never installs into a drive root, the Windows folder, or well-known folders themselves.
   * Records exactly which files it wrote (.install-receipt); uninstall removes only those,
     never a recursive delete, and refuses folders that were not installed by this setup.
   * PATH is edited in the registry as REG_EXPAND_SZ (existing %VAR% entries are preserved).
   * Uninstall runs from a randomly named temp folder.

  Without the scope popup: the scope is "all users" if DefaultInstallLocation is under Program Files
  (or SetupAdmin is on and no DefaultInstallLocation is given), otherwise "current user".

  Silent flags of the built setup:
    --install-automatically --install-location:"<dir>" --scope:user|all
    --add-to-path:yes|no --desktop-shortcut:yes|no --run-as-admin:yes|no --uninstall:"<dir>"
    --verbose[:yes|no]   detailed log (console output in CLI mode; in GUI mode a checkbox on the details
                         page, and with silent/uninstall runs it attaches to the console you started it from)
#>
[CmdletBinding()]
param(
    [string]$Source,
    [string]$Name,
    [string]$ProductName,
    [Alias('FreindlyName')][string]$FriendlyName,
    [string]$Publisher = '',
    [string]$Version = '1.0.0.0',
    [string]$Exe,
    [Alias('Out')][string]$Output,
    [Alias('Icon')][string]$SetupIcon,
    [bool]$SetupAdmin = $false,
    [bool]$InstallToWhatUserPopup = $true,
    [bool]$InstallLocation = $true,
    [string]$DefaultInstallLocation = '',
    [string]$DefaultUserInstallLocation = '',
    [bool]$AddToPathCheckBox = $true,
    [bool]$AddToPath = $true,
    [bool]$DesktopShortcutCheckBox = $true,
    [bool]$DesktopShortcut = $true,
    [bool]$RunAppAsAdminCheckBox = $true,
    [bool]$RunAppAsAdmin = $false,
    [bool]$InstallDetails = $true,
    [bool]$CLISetup = $false,
    [bool]$GUISetup = $true,
    [bool]$SetupVerbose = $false,
    [string]$SignCertThumbprint,
    [string]$TimestampServer = 'http://timestamp.digicert.com',
    [switch]$GUIOpen,
    [Alias('prxr', 'prx')][string]$InstallerFileScript
)

$ErrorActionPreference = 'Stop'
function Resolve-Full([string]$p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }
function Clean-Text([string]$s) { ($s -replace '[\x00-\x1F\x7F]', '').Trim() }

# ---------------------------------------------------------------- .prx script
# & comment          &&& multi-line comment ... %&&          Key: "text" | @true | @false | bare text
function Read-Prx([string]$Path) {
    if ((Get-Item -LiteralPath $Path).Length -gt 1MB) { throw '.prx file is unexpectedly large (>1 MB).' }
    $text = [IO.File]::ReadAllText($Path)
    $text = [regex]::Replace($text, '&&&.*?%&&', '', [Text.RegularExpressions.RegexOptions]::Singleline)
    if ($text -match '&&&') { Write-Warning 'Unterminated &&& comment in .prx (close it with %&&).' }
    $cfg = [ordered]@{}
    foreach ($line in ($text -split "\r?\n")) {
        $l = $line.Trim()
        if ($l -eq '' -or $l.StartsWith('&')) { continue }
        if ($l -match '^([A-Za-z][\w\-]*)\s*:\s*(.*)$') {
            $key = ($Matches[1] -replace '[_\-]', '').ToLowerInvariant()
            $raw = $Matches[2].Trim()
            if ($raw -match '^"([^"]*)"\s*(?:&.*)?$') { $val = $Matches[1] }
            else {
                $raw = ($raw -replace '\s+&.*$', '').Trim()
                if ($raw -match '^(@true|true|yes)$') { $val = $true }
                elseif ($raw -match '^(@false|false|no)$') { $val = $false }
                else { $val = $raw }
            }
            $cfg[$key] = $val
        } else {
            throw ("Bad line in {0} (expected 'Key: value'): {1}" -f $Path, $line)
        }
    }
    $cfg
}

$prxMap = @{
    source = 'Source'; name = 'Name'; productname = 'ProductName'
    friendlyname = 'FriendlyName'; freindlyname = 'FriendlyName'
    publisher = 'Publisher'; version = 'Version'; exe = 'Exe'; output = 'Output'
    icon = 'SetupIcon'; setupicon = 'SetupIcon'; setupadmin = 'SetupAdmin'
    installtowhatuserpopup = 'InstallToWhatUserPopup'; installlocation = 'InstallLocation'
    defaultinstalllocation = 'DefaultInstallLocation'; defaultuserinstalllocation = 'DefaultUserInstallLocation'
    addtopathcheckbox = 'AddToPathCheckBox'; addtopath = 'AddToPath'
    desktopshortcutcheckbox = 'DesktopShortcutCheckBox'; desktopshortcut = 'DesktopShortcut'
    runappasadmincheckbox = 'RunAppAsAdminCheckBox'; runappasadmin = 'RunAppAsAdmin'
    installdetails = 'InstallDetails'; clisetup = 'CLISetup'; guisetup = 'GUISetup'; setupverbose = 'SetupVerbose'
    signcertthumbprint = 'SignCertThumbprint'; timestampserver = 'TimestampServer'
}

# ---------------------------------------------------------------- GUI (no arguments, or -GUIOpen)
function Get-Rel([string]$path, [string]$base) {
    if ($path -and [IO.Path]::IsPathRooted($path)) {
        $b = $base.TrimEnd('\') + '\'
        if ($path.StartsWith($b, [StringComparison]::OrdinalIgnoreCase)) { return '.\' + $path.Substring($b.Length) }
    }
    $path
}

function Show-PrefixGui {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    if (-not ('PrefixNative.Dpi' -as [type])) {
        Add-Type -Namespace PrefixNative -Name Dpi -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'
    }
    try { [void][PrefixNative.Dpi]::SetProcessDPIAware() } catch { }   # crisp text on high-DPI screens
    [Windows.Forms.Application]::EnableVisualStyles()

    # ---- palette & fonts
    function Col([string]$hex) { [Drawing.ColorTranslator]::FromHtml($hex) }
    $accent = Col '#6D5DFB'; $accent2 = Col '#22C3E6'; $accentDark = Col '#5646E8'
    $cBg = Col '#F4F6FB'; $cText = Col '#1F2937'; $cMuted = Col '#6B7280'; $cLine = Col '#DDE2EE'; $cHover = Col '#ECEFF8'
    $cLogBg = Col '#0B1220'; $cLogText = Col '#E2E8F0'; $cLogMuted = Col '#7C8BA5'
    $cWarn = Col '#FBBF24'; $cErr = Col '#F87171'; $cOk = Col '#34D399'
    $fBase = New-Object Drawing.Font('Segoe UI', 9.5)
    $fBold = New-Object Drawing.Font('Segoe UI', 9.5, [Drawing.FontStyle]::Bold)
    $fSection = New-Object Drawing.Font('Segoe UI Semibold', 10.5)
    $fTitle = New-Object Drawing.Font('Segoe UI Semibold', 20)
    $fSub = New-Object Drawing.Font('Segoe UI', 10)

    # ---- helpers
    function Get-RoundPath([Drawing.RectangleF]$r, [single]$rad) {
        $p = New-Object Drawing.Drawing2D.GraphicsPath
        $d = $rad * 2
        $p.AddArc($r.X, $r.Y, $d, $d, 180, 90)
        $p.AddArc($r.Right - $d, $r.Y, $d, $d, 270, 90)
        $p.AddArc($r.Right - $d, $r.Bottom - $d, $d, $d, 0, 90)
        $p.AddArc($r.X, $r.Bottom - $d, $d, $d, 90, 90)
        $p.CloseFigure()
        $p
    }
    function Draw-Logo($g, [single]$x, [single]$y, [single]$size, [bool]$gradient) {
        $rect = New-Object Drawing.RectangleF($x, $y, $size, $size)
        $path = Get-RoundPath $rect ($size * 0.24)
        if ($gradient) { $brush = New-Object Drawing.Drawing2D.LinearGradientBrush($rect, $accent, $accent2, 45.0) }
        else { $brush = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(70, 255, 255, 255)) }
        $g.FillPath($brush, $path)
        $f = New-Object Drawing.Font('Segoe UI', ($size * 0.55), [Drawing.FontStyle]::Bold, [Drawing.GraphicsUnit]::Pixel)
        $sf = New-Object Drawing.StringFormat
        $sf.Alignment = [Drawing.StringAlignment]::Center; $sf.LineAlignment = [Drawing.StringAlignment]::Center
        $g.DrawString('P', $f, [Drawing.Brushes]::White, (New-Object Drawing.RectangleF($x, ($y + ($size * 0.02)), $size, $size)), $sf)
        $brush.Dispose(); $path.Dispose(); $f.Dispose()
    }
    function New-AppIcon {
        $bmp = New-Object Drawing.Bitmap(64, 64)
        $g = [Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'AntiAlias'
        Draw-Logo $g 2 2 60 $true
        $g.Dispose()
        [Drawing.Icon]::FromHandle($bmp.GetHicon())
    }
    function Set-DoubleBuffered($ctl) {
        $ctl.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($ctl, $true, $null)
    }
    function Set-ButtonStyle($b, [bool]$primary) {
        $b.FlatStyle = 'Flat'
        $b.UseVisualStyleBackColor = $false
        $b.Cursor = [Windows.Forms.Cursors]::Hand
        $b.AutoSize = $true
        $b.Padding = New-Object Windows.Forms.Padding(12, 3, 12, 3)
        $b.Margin = New-Object Windows.Forms.Padding(3, 3, 6, 3)
        if ($primary) {
            $b.BackColor = $accent; $b.ForeColor = [Drawing.Color]::White; $b.Font = $fBold
            $b.FlatAppearance.BorderSize = 0
            $b.FlatAppearance.MouseOverBackColor = $accentDark
            $b.FlatAppearance.MouseDownBackColor = $accentDark
        } else {
            $b.BackColor = [Drawing.Color]::White; $b.ForeColor = $cText; $b.Font = $fBase
            $b.FlatAppearance.BorderSize = 1
            $b.FlatAppearance.BorderColor = $cLine
            $b.FlatAppearance.MouseOverBackColor = $cHover
            $b.FlatAppearance.MouseDownBackColor = $cLine
        }
    }

    $pathKeys = 'Source', 'Output', 'SetupIcon'
    $fields = @{}; $checks = @{}
    $textKeys = New-Object Collections.Generic.List[string]
    $checkKeys = New-Object Collections.Generic.List[string]
    $state = @{ Flow = $null; Last = $null }

    # ---- window (no title-bar icon: ShowIcon = false; the custom icon only shows in the taskbar)
    $form = New-Object Windows.Forms.Form
    $form.Text = 'Prefix - Setup Builder'
    $form.ShowIcon = $false
    $form.Icon = New-AppIcon
    $form.StartPosition = 'CenterScreen'
    $form.AutoScaleDimensions = New-Object Drawing.SizeF(96, 96)
    $form.AutoScaleMode = 'Dpi'
    $form.ClientSize = New-Object Drawing.Size(880, 780)
    $form.MinimumSize = New-Object Drawing.Size(720, 580)
    $form.BackColor = $cBg; $form.ForeColor = $cText; $form.Font = $fBase
    Set-DoubleBuffered $form
    $tip = New-Object Windows.Forms.ToolTip

    # ---- gradient header with the Prefix logo
    $header = New-Object Windows.Forms.Panel
    $header.Dock = 'Top'; $header.Height = 92
    Set-DoubleBuffered $header
    $header.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $r = $s.ClientRectangle
        if ($r.Width -lt 1 -or $r.Height -lt 1) { return }
        $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'ClearTypeGridFit'
        $br = New-Object Drawing.Drawing2D.LinearGradientBrush($r, $accent, $accent2, 0.0)
        $g.FillRectangle($br, $r); $br.Dispose()
        Draw-Logo $g 26 22 48 $false
        $g.DrawString('Prefix', $fTitle, [Drawing.Brushes]::White, 88, 15)
        $sub = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(225, 255, 255, 255))
        $g.DrawString('Build a single-file setup .exe from any folder', $fSub, $sub, 91, 56)
        $sub.Dispose()
    })

    # ---- scrollable form area
    $scroll = New-Object Windows.Forms.Panel
    $scroll.Dock = 'Fill'; $scroll.AutoScroll = $true; $scroll.BackColor = $cBg
    $tbl = New-Object Windows.Forms.TableLayoutPanel
    $tbl.Dock = 'Top'; $tbl.AutoSize = $true; $tbl.ColumnCount = 3; $tbl.BackColor = $cBg
    $tbl.Padding = New-Object Windows.Forms.Padding(26, 6, 26, 14)
    Set-DoubleBuffered $tbl
    [void]$tbl.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::AutoSize)))
    [void]$tbl.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent, 100)))
    [void]$tbl.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::AutoSize)))
    $scroll.Controls.Add($tbl)

    function New-Row {
        $r = $tbl.RowCount
        $tbl.RowCount = $r + 1
        [void]$tbl.RowStyles.Add((New-Object Windows.Forms.RowStyle([Windows.Forms.SizeType]::AutoSize)))
        $r
    }
    function Add-Header([string]$text) {
        $r = New-Row
        $l = New-Object Windows.Forms.Label
        $l.Text = $text.ToUpper(); $l.AutoSize = $true; $l.Font = $fSection; $l.ForeColor = $accent
        $l.Margin = New-Object Windows.Forms.Padding(3, 16, 3, 2)
        $tbl.Controls.Add($l, 0, $r); $tbl.SetColumnSpan($l, 3)
        $r2 = New-Row
        $line = New-Object Windows.Forms.Panel
        $line.Height = 1; $line.Dock = 'Fill'; $line.BackColor = $cLine
        $line.Margin = New-Object Windows.Forms.Padding(3, 0, 3, 6)
        $tbl.Controls.Add($line, 0, $r2); $tbl.SetColumnSpan($line, 3)
    }
    function Add-Field([string]$key, [string]$label, [string]$kind, [string]$default, [string]$hint) {
        $r = New-Row
        $l = New-Object Windows.Forms.Label
        $l.Text = $label; $l.AutoSize = $true; $l.Anchor = 'Left'; $l.ForeColor = $cMuted
        $l.Margin = New-Object Windows.Forms.Padding(3, 6, 14, 3)
        $t = New-Object Windows.Forms.TextBox
        $t.Dock = 'Fill'; $t.Text = $default; $t.BorderStyle = 'FixedSingle'
        $t.BackColor = [Drawing.Color]::White; $t.ForeColor = $cText
        $t.Margin = New-Object Windows.Forms.Padding(3, 5, 3, 5)
        $tbl.Controls.Add($l, 0, $r); $tbl.Controls.Add($t, 1, $r)
        $tip.SetToolTip($t, $hint); $tip.SetToolTip($l, $hint)
        if ($kind) {
            $b = New-Object Windows.Forms.Button
            $b.Text = 'Browse'
            Set-ButtonStyle $b $false
            $b.Add_Click({
                if ($kind -eq 'folder') {
                    $d = New-Object Windows.Forms.FolderBrowserDialog
                    if ($d.ShowDialog() -eq 'OK') { $t.Text = $d.SelectedPath }
                } elseif ($kind -eq 'save') {
                    $d = New-Object Windows.Forms.SaveFileDialog
                    $d.Filter = 'Setup program (*.exe)|*.exe'
                    if ($d.ShowDialog() -eq 'OK') { $t.Text = $d.FileName }
                } elseif ($kind -eq 'ico') {
                    $d = New-Object Windows.Forms.OpenFileDialog
                    $d.Filter = 'Icon (*.ico)|*.ico'
                    if ($d.ShowDialog() -eq 'OK') { $t.Text = $d.FileName }
                }
            }.GetNewClosure())
            $tbl.Controls.Add($b, 2, $r)
        }
        $fields[$key] = $t; $textKeys.Add($key)
    }
    function Add-FlowRow {
        $r = New-Row
        $f = New-Object Windows.Forms.FlowLayoutPanel
        $f.AutoSize = $true; $f.Dock = 'Fill'; $f.WrapContents = $true; $f.BackColor = $cBg
        $tbl.Controls.Add($f, 0, $r); $tbl.SetColumnSpan($f, 3)
        $state.Flow = $f
    }
    function Add-Check([string]$key, [string]$label, [bool]$default, [string]$hint) {
        $c = New-Object Windows.Forms.CheckBox
        $c.Text = $label; $c.Checked = $default; $c.AutoSize = $false; $c.Width = 385; $c.Height = 26
        $c.ForeColor = $cText; $c.Cursor = [Windows.Forms.Cursors]::Hand
        $tip.SetToolTip($c, $hint)
        $state.Flow.Controls.Add($c)
        $checks[$key] = $c; $checkKeys.Add($key)
    }

    Add-Header 'Package'
    Add-Field 'Source' 'Source folder *' 'folder' '' 'Folder with the files to package (required).'
    Add-Field 'Output' 'Output setup .exe' 'save' '' 'Where to write the setup. Empty = .\dist\<Name>Setup.exe'
    Add-Field 'Name' 'Name' '' '' 'Internal id used for file names. Default: ProductName or folder name.'
    Add-Field 'ProductName' 'Product name' '' '' 'Default install folder name and Apps & features key. No \ / : * ? " < > |'
    Add-Field 'FriendlyName' 'Friendly name' '' '' 'Name shown in windows, the desktop shortcut and Apps & features.'
    Add-Field 'Publisher' 'Publisher' '' '' 'Company / author shown in the exe properties and Apps & features.'
    Add-Field 'Version' 'Version' '' '1.0.0.0' 'Up to four numbers, e.g. 1.2.3.4'
    Add-Field 'Exe' 'Main exe (inside source)' '' '' 'Used for the shortcut and run-as-admin. Empty = auto-detect.'
    Add-Field 'SetupIcon' 'Setup icon (.ico)' 'ico' '' 'Icon of the setup exe.'

    Add-Header 'Install locations'
    Add-Field 'DefaultInstallLocation' 'Default (all users)' '' '' 'e.g. C:\Program Files\MyApp  (%ENV% variables allowed). All-users installs must be inside Program Files.'
    Add-Field 'DefaultUserInstallLocation' 'Default (current user)' '' '' 'Empty = %LocalAppData%\Programs\<ProductName>'

    Add-Header 'Setup behavior'
    Add-FlowRow
    Add-Check 'SetupAdmin' 'Setup always runs as administrator' $false 'Manifest requireAdministrator (UAC prompt on start).'
    Add-Check 'InstallToWhatUserPopup' 'Ask: current user / all users' $true 'Shows the "install for" page with the UAC shield.'
    Add-Check 'InstallLocation' 'Let the user choose the folder' $true 'Shows the install location page.'
    Add-Check 'InstallDetails' 'Show install details page' $true 'Summary page before installing.'
    Add-Check 'AddToPathCheckBox' 'Show "Add to PATH" option' $true ''
    Add-Check 'AddToPath' '   ...add to PATH by default' $true 'Value used (or default of the checkbox).'
    Add-Check 'DesktopShortcutCheckBox' 'Show "Desktop shortcut" option' $true ''
    Add-Check 'DesktopShortcut' '   ...create shortcut by default' $true ''
    Add-Check 'RunAppAsAdminCheckBox' 'Show "Run app as administrator" option' $true ''
    Add-Check 'RunAppAsAdmin' '   ...run app as administrator by default' $false 'Forces the installed app to always ask for admin rights.'
    Add-Check 'GUISetup' 'GUI setup (window)' $true ''
    Add-Check 'CLISetup' 'CLI setup (console, --cli)' $false 'With GUI also on, start the setup with --cli for the console wizard.'
    Add-Check 'SetupVerbose' 'Setup shows a verbose log by default' $false 'The built setup logs every step (also available with --verbose).'

    Add-Header 'Signing (optional)'
    Add-Field 'SignCertThumbprint' 'Certificate thumbprint' '' '' 'Thumbprint of a code-signing certificate in your personal store.'

    # ---- bottom: actions + terminal-style log
    $bottom = New-Object Windows.Forms.Panel
    $bottom.Dock = 'Bottom'; $bottom.Height = 290; $bottom.BackColor = $cBg
    $logHost = New-Object Windows.Forms.Panel
    $logHost.Dock = 'Fill'; $logHost.BackColor = $cLogBg
    $logHost.Padding = New-Object Windows.Forms.Padding(16, 12, 8, 10)
    $log = New-Object Windows.Forms.RichTextBox
    $log.Dock = 'Fill'; $log.ReadOnly = $true; $log.BorderStyle = 'None'; $log.BackColor = $cLogBg
    $log.ForeColor = $cLogText; $log.Font = New-Object Drawing.Font('Consolas', 9.5); $log.DetectUrls = $false
    $logHost.Controls.Add($log)

    $prog = New-Object Windows.Forms.ProgressBar
    $prog.Style = 'Marquee'; $prog.MarqueeAnimationSpeed = 25; $prog.Dock = 'Top'; $prog.Height = 5; $prog.Visible = $false

    $btns = New-Object Windows.Forms.FlowLayoutPanel
    $btns.Dock = 'Top'; $btns.Height = 52; $btns.BackColor = $cBg
    $btns.Padding = New-Object Windows.Forms.Padding(23, 9, 8, 0)
    $btnBuild = New-Object Windows.Forms.Button; $btnBuild.Text = 'Build setup'; Set-ButtonStyle $btnBuild $true
    $btnLoad = New-Object Windows.Forms.Button; $btnLoad.Text = 'Load .prx'; Set-ButtonStyle $btnLoad $false
    $btnSave = New-Object Windows.Forms.Button; $btnSave.Text = 'Save .prx'; Set-ButtonStyle $btnSave $false
    $btnShow = New-Object Windows.Forms.Button; $btnShow.Text = 'Show in folder'; Set-ButtonStyle $btnShow $false; $btnShow.Enabled = $false
    $btnClose = New-Object Windows.Forms.Button; $btnClose.Text = 'Close'; Set-ButtonStyle $btnClose $false
    $chkVerbose = New-Object Windows.Forms.CheckBox
    $chkVerbose.Text = 'Verbose'; $chkVerbose.Checked = $true; $chkVerbose.AutoSize = $true; $chkVerbose.ForeColor = $cText
    $chkVerbose.Margin = New-Object Windows.Forms.Padding(10, 8, 3, 3)
    $status = New-Object Windows.Forms.Label
    $status.Text = 'Ready'; $status.AutoSize = $true; $status.ForeColor = $cMuted
    $status.Margin = New-Object Windows.Forms.Padding(14, 9, 3, 3)
    $btns.Controls.AddRange([Windows.Forms.Control[]]@($btnBuild, $btnLoad, $btnSave, $btnShow, $btnClose, $chkVerbose, $status))

    $bottom.Controls.Add($logHost)   # fill first, then the edge-docked controls
    $bottom.Controls.Add($prog)
    $bottom.Controls.Add($btns)
    $form.Controls.Add($scroll)
    $form.Controls.Add($bottom)
    $form.Controls.Add($header)

    # one place for all log output: coloured line in the window AND the same line in the console that started Prefix
    $logColors = @{ info = $cLogText; muted = $cLogMuted; warn = $cWarn; err = $cErr; ok = $cOk }
    $conColors = @{ info = 'Gray'; muted = 'DarkGray'; warn = 'Yellow'; err = 'Red'; ok = 'Green' }
    function Write-Log([string]$text, [string]$kind = 'info', [switch]$NoConsole) {
        $log.SelectionStart = $log.TextLength
        $log.SelectionLength = 0
        $log.SelectionColor = $logColors[$kind]
        $log.AppendText($text + "`n")
        $log.SelectionColor = $log.ForeColor
        $log.ScrollToCaret()
        if (-not $NoConsole) {
            try { Write-Host $text -ForegroundColor $conColors[$kind] } catch { }
        }
    }
    Write-Log 'Fill in the fields above and press "Build setup".' 'muted' -NoConsole

    $collect = {
        $p = [ordered]@{}
        foreach ($k in $textKeys) { $v = $fields[$k].Text.Trim(); if ($v) { $p[$k] = $v } }
        foreach ($k in $checkKeys) { $p[$k] = [bool]$checks[$k].Checked }
        $p
    }

    $btnBuild.Add_Click({
        $p = & $collect
        if (-not $p.Contains('Source')) {
            [void][Windows.Forms.MessageBox]::Show('Choose a source folder first.', 'Prefix', 'OK', 'Warning'); return
        }
        if (-not ($p['GUISetup'] -or $p['CLISetup'])) {
            [void][Windows.Forms.MessageBox]::Show('Enable GUI setup and/or CLI setup.', 'Prefix', 'OK', 'Warning'); return
        }
        $verbose = $chkVerbose.Checked
        $btnBuild.Enabled = $false; $btnShow.Enabled = $false
        $form.Cursor = [Windows.Forms.Cursors]::WaitCursor
        $log.Clear(); $state.Last = $null
        $prog.Visible = $true
        $status.ForeColor = $cMuted; $status.Text = 'Building...'
        $ok = $true
        Write-Host ''
        Write-Host ('==== Prefix build started {0} ====' -f (Get-Date -Format 'HH:mm:ss')) -ForegroundColor Cyan
        try {
            & $PSCommandPath @p -Verbose:$verbose *>&1 | ForEach-Object {
                $rec = $_; $line = "$rec"; $kind = 'info'
                if ($rec -is [Management.Automation.VerboseRecord]) { $kind = 'muted' }
                elseif ($rec -is [Management.Automation.WarningRecord]) { $kind = 'warn'; $line = 'WARNING: ' + $line }
                elseif ($rec -is [Management.Automation.ErrorRecord]) { $kind = 'err'; $line = 'ERROR: ' + $line; $ok = $false }
                elseif ($line -match '^Created:\s+(.+)$') { $kind = 'ok'; $state.Last = $Matches[1].Trim() }
                elseif ($line -match '^SHA256:') { $kind = 'ok' }
                Write-Log $line $kind
                [Windows.Forms.Application]::DoEvents()
            }
        } catch {
            $ok = $false
            Write-Log ('ERROR: ' + $_.Exception.Message) 'err'
        } finally {
            $form.Cursor = [Windows.Forms.Cursors]::Default
            $prog.Visible = $false
            $btnBuild.Enabled = $true
            if ($state.Last -and (Test-Path -LiteralPath $state.Last)) { $btnShow.Enabled = $true }
        }
        if ($ok -and $state.Last) {
            $status.ForeColor = $cOk; $status.Text = 'Done'
            Write-Host '==== Build finished ====' -ForegroundColor Green
        } else {
            $status.ForeColor = $cErr; $status.Text = 'Failed - see the log'
            Write-Host '==== Build failed ====' -ForegroundColor Red
        }
    })

    $btnShow.Add_Click({
        if ($state.Last) { Start-Process explorer.exe -ArgumentList ('/select,"{0}"' -f $state.Last) }
    })

    $btnLoad.Add_Click({
        $d = New-Object Windows.Forms.OpenFileDialog
        $d.Filter = 'Prefix script (*.prx)|*.prx|All files (*.*)|*.*'
        if ($d.ShowDialog() -ne 'OK') { return }
        try {
            $cfg = Read-Prx $d.FileName
            $dir = Split-Path $d.FileName
            foreach ($k in $cfg.Keys) {
                if (-not $prxMap.ContainsKey($k)) { Write-Log "Unknown key ignored: $k" 'warn'; continue }
                $n = $prxMap[$k]; $v = $cfg[$k]
                if ($fields.ContainsKey($n)) {
                    $s = [string]$v
                    if (($pathKeys -contains $n) -and $s -and -not [IO.Path]::IsPathRooted($s)) { $s = Join-Path $dir $s }
                    $fields[$n].Text = $s
                } elseif ($checks.ContainsKey($n)) {
                    if ($v -is [string]) { $v = [bool]($v -match '^(@?true|yes|1)$') }
                    $checks[$n].Checked = [bool]$v
                }
            }
            Write-Log ('Loaded ' + $d.FileName) 'ok'
        } catch {
            [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Prefix', 'OK', 'Error')
        }
    })

    $btnSave.Add_Click({
        $d = New-Object Windows.Forms.SaveFileDialog
        $d.Filter = 'Prefix script (*.prx)|*.prx'; $d.DefaultExt = 'prx'
        if ($d.ShowDialog() -ne 'OK') { return }
        $p = & $collect
        $dir = Split-Path $d.FileName
        $lines = New-Object Collections.Generic.List[string]
        $lines.Add('& Created by the Prefix GUI')
        foreach ($k in $p.Keys) {
            $v = $p[$k]
            if ($v -is [bool]) { $lines.Add(('{0}: {1}' -f $k, $(if ($v) { '@true' } else { '@false' }))) }
            else {
                $s = ([string]$v) -replace '"', ''
                if ($pathKeys -contains $k) { $s = Get-Rel $s $dir }
                $lines.Add(('{0}: "{1}"' -f $k, $s))
            }
        }
        [IO.File]::WriteAllLines($d.FileName, $lines.ToArray())
        Write-Log ('Saved ' + $d.FileName) 'ok'
    })

    $btnClose.Add_Click({ $form.Close() })
    [void]$form.ShowDialog()
}

$onlyCommon = @($PSBoundParameters.Keys | Where-Object { $_ -notin 'Verbose', 'Debug' }).Count -eq 0
if ($GUIOpen -or $onlyCommon) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
        # WinForms needs a single-threaded apartment: restart this script as STA
        $hostExe = (Get-Process -Id $PID).Path
        & $hostExe -STA -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -GUIOpen
        return
    }
    Show-PrefixGui
    return
}

if ($InstallerFileScript) {
    $prxPath = (Resolve-Path -LiteralPath $InstallerFileScript).Path
    $prxDir = Split-Path $prxPath
    Write-Verbose "Reading $prxPath"
    $cfg = Read-Prx $prxPath
    foreach ($k in @($cfg.Keys)) {
        if (-not $prxMap.ContainsKey($k)) { Write-Warning "Unknown key in .prx: $k"; continue }
        $p = $prxMap[$k]
        if ($PSBoundParameters.ContainsKey($p)) { Write-Verbose "-$p given on the command line; ignoring the .prx value"; continue }
        $v = $cfg[$k]
        $type = $MyInvocation.MyCommand.Parameters[$p].ParameterType
        if ($type -eq [bool]) {
            if ($v -is [string]) { $v = [bool]($v -match '^(@?true|yes|1)$') }
        } elseif ($p -in 'Source', 'Output', 'SetupIcon') {
            if ($v -and -not [IO.Path]::IsPathRooted([string]$v)) { $v = Join-Path $prxDir $v }
        }
        Set-Variable -Name $p -Value $v
        Write-Verbose ("  .prx: {0} = {1}" -f $p, $v)
    }
}

# ---------------------------------------------------------------- validate / defaults
if (-not $Source) { throw 'No -Source given (and none in the .prx).' }
if (-not (Test-Path -LiteralPath $Source -PathType Container)) { throw "-Source must be an existing folder: $Source" }
$Source = (Resolve-Path -LiteralPath $Source).Path
if (-not $CLISetup -and -not $GUISetup) { throw 'Enable at least one of -CLISetup / -GUISetup.' }
if ($Version -notmatch '^\d+(\.\d+){0,3}$') { throw "Bad -Version '$Version' (use 1.2.3.4)." }
if (-not $Name) { $Name = if ($ProductName) { $ProductName } else { Split-Path $Source -Leaf } }
$Name = ($Name -replace '[^\w\- ]', '').Trim()
if (-not $Name) { throw 'The app name is empty after removing invalid characters.' }
$ProductName = if ($ProductName) { Clean-Text $ProductName } else { $Name }
$FriendlyName = if ($FriendlyName) { Clean-Text $FriendlyName } else { $ProductName }
$Publisher = Clean-Text $Publisher
if (-not $ProductName -or $ProductName -match '[\\/:*?"<>|]') { throw "-ProductName must be a plain folder-safe name (no \ / : * ? `" < > |): '$ProductName'" }
if (-not $Output) { $Output = Join-Path 'dist' "${Name}Setup.exe" }
if ([IO.Path]::GetExtension($Output) -ne '.exe') { $Output = Join-Path $Output "${Name}Setup.exe" }
$Output = Resolve-Full $Output
if (($Output + '\').StartsWith($Source.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw '-Output is inside -Source; the setup would package itself. Choose an output folder outside the source folder.'
}
New-Item -ItemType Directory -Path (Split-Path $Output) -Force | Out-Null
if ($SetupIcon) { $SetupIcon = (Resolve-Path -LiteralPath $SetupIcon).Path }

Write-Verbose "Source:        $Source"
Write-Verbose "Output:        $Output"
Write-Verbose "Name/Product/Friendly: $Name / $ProductName / $FriendlyName   Publisher: $Publisher   Version: $Version"
Write-Verbose "Modes:         GUI=$GUISetup CLI=$CLISetup   SetupAdmin=$SetupAdmin   SetupVerbose=$SetupVerbose"
Write-Verbose "Pages:         scopePopup=$InstallToWhatUserPopup location=$InstallLocation details=$InstallDetails"
Write-Verbose "Options:       pathBox=$AddToPathCheckBox($AddToPath) shortcutBox=$DesktopShortcutCheckBox($DesktopShortcut) adminBox=$RunAppAsAdminCheckBox($RunAppAsAdmin)"

# main exe
$mainExe = ''
if ($Exe) {
    if (-not (Test-Path -LiteralPath (Join-Path $Source $Exe))) { Write-Warning "-Exe '$Exe' not found in the source folder." }
    $mainExe = $Exe
} else {
    $roots = @(Get-ChildItem -LiteralPath $Source -Filter *.exe -File)
    if ($roots.Count -eq 1) { $mainExe = $roots[0].Name }
    else {
        $m = $roots | Where-Object { $_.BaseName -eq $Name -or $_.BaseName -eq $ProductName } | Select-Object -First 1
        if ($m) { $mainExe = $m.Name }
    }
}
if ($mainExe) { Write-Verbose "Main exe:      $mainExe" }
else { Write-Warning 'No main exe detected: desktop shortcut and run-as-admin are disabled. Use -Exe.' }

# compiler (Windows' own .NET Framework compiler)
$csc = @("$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe",
         "$env:WINDIR\Microsoft.NET\Framework\v4.0.30319\csc.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $csc) { throw 'csc.exe (.NET Framework 4) not found.' }
Write-Verbose "Compiler:      $csc"

$build = Join-Path $env:TEMP ("mkinst_" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $build | Out-Null
Write-Verbose "Build folder:  $build"

$zip = Join-Path $build 'payload.zip'
Write-Verbose 'Zipping payload...'
Compress-Archive -Path (Join-Path $Source '*') -DestinationPath $zip -Force
Write-Verbose ("Payload size:  {0:N0} bytes" -f (Get-Item -LiteralPath $zip).Length)

# manifest
$level = if ($SetupAdmin) { 'requireAdministrator' } else { 'asInvoker' }
@"
<?xml version="1.0" encoding="utf-8"?>
<assembly manifestVersion="1.0" xmlns="urn:schemas-microsoft-com:asm.v1">
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security><requestedPrivileges>
      <requestedExecutionLevel level="$level" uiAccess="false"/>
    </requestedPrivileges></security>
  </trustInfo>
</assembly>
"@ | Set-Content -LiteralPath (Join-Path $build 'app.manifest') -Encoding UTF8

# ---------------------------------------------------------------- setup program source
$cs = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using Microsoft.Win32;
#if HAS_GUI
using System.Drawing;
using System.Windows.Forms;
#endif

[assembly: AssemblyTitle(__FRIENDLY__)]
[assembly: AssemblyDescription(__FRIENDLY__)]
[assembly: AssemblyProduct(__PRODUCT__)]
[assembly: AssemblyCompany(__PUBLISHER__)]
[assembly: AssemblyVersion(__VERSION__)]
[assembly: AssemblyFileVersion(__VERSION__)]

internal delegate void Progress(int percent, string text);

internal class Options
{
    public string Dir;
    public bool AllUsers;
    public bool AddPath;
    public bool Shortcut;
    public bool RunAsAdmin;
}

internal static class Setup
{
    internal const string AppName = __NAME__;
    internal const string Product = __PRODUCT__;
    internal const string Friendly = __FRIENDLY__;
    internal const string Publisher = __PUBLISHER__;
    internal const string AppVersion = __VERSION__;
    internal const string MainExe = __EXE__;
    internal const string DefLoc = __DEFLOC__;
    internal const string DefUserLoc = __DEFUSERLOC__;
    internal const bool SetupIsAdmin = __SETUPADMIN__;
    internal const bool ShowScopePopup = __SCOPEPOPUP__;
    internal const bool AskLocation = __ASKLOC__;
    internal const bool ShowDetails = __DETAILS__;
    internal const bool ShowPathBox = __PATHBOX__;
    internal const bool DefAddPath = __PATHDEF__;
    internal const bool ShowShortBox = __SHORTBOX__;
    internal const bool DefShortcut = __SHORTDEF__;
    internal const bool ShowAdminBox = __ADMINBOX__;
    internal const bool DefRunAdmin = __ADMINDEF__;
    internal const bool DefVerbose = __VERBOSE__;

    const string ReceiptName = ".install-receipt";
    const string LayersKey = @"Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers";
    const string MachineEnvKey = @"SYSTEM\CurrentControlSet\Control\Session Manager\Environment";
    static readonly StringComparison IC = StringComparison.OrdinalIgnoreCase;

    internal static bool CliMode;
    internal static bool Verbose;        // detailed log (--verbose)
    internal static bool ConsoleReady;   // a console we can print to
    internal static readonly string Exe = Assembly.GetExecutingAssembly().Location;

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool MoveFileEx(string existing, string newName, int flags);

    [STAThread]
    static int Main(string[] args)
    {
        try { return Run(args); }
        catch (Exception ex)
        {
            if (Array.IndexOf(args, "--install-automatically") < 0) Msg(ex.ToString());
            return 1;
        }
    }

    static int Run(string[] args)
    {
        bool silent = false, showDone = false, wantCli = false;
        string uninstall = null, scope = null, dir = null;
        bool? addPath = null, shortcut = null, runAdmin = null;
        Verbose = DefVerbose;
        foreach (string a in args)
        {
            if (a.Equals("--install-automatically", IC)) silent = true;
            else if (a.Equals("--show-done", IC)) showDone = true;
            else if (a.Equals("--cli", IC)) wantCli = true;
            else if (a.StartsWith("--verbose", IC)) Verbose = a.Length == 9 || (a.Length > 10 && a[9] == ':' && Yes(a.Substring(10)));
            else if (a.StartsWith("--add-to-path:", IC)) addPath = Yes(a.Substring(14));
            else if (a.StartsWith("--desktop-shortcut:", IC)) shortcut = Yes(a.Substring(19));
            else if (a.StartsWith("--run-as-admin:", IC)) runAdmin = Yes(a.Substring(15));
            else if (a.StartsWith("--scope:", IC)) scope = a.Substring(8).Trim('"').ToLowerInvariant();
            else if (a.StartsWith("--install-location:", IC)) dir = a.Substring(19).Trim('"').TrimEnd('\\');
            else if (a.StartsWith("--uninstall:", IC)) uninstall = a.Substring(12).Trim('"').TrimEnd('\\');
        }
#if !HAS_GUI
        CliMode = true; ConsoleReady = true;
#elif HAS_CLI
        if (wantCli) { OpenConsole(); CliMode = true; ConsoleReady = true; }
#endif
#if HAS_GUI
        if (!CliMode) Application.EnableVisualStyles();
        // silent / uninstall runs have no window: with --verbose attach to the console we were started from
        if (!CliMode && Verbose && (silent || uninstall != null)) { OpenConsole(); ConsoleReady = true; }
#endif
        if (uninstall != null) return Uninstall(uninstall, showDone);

        // uninstall.exe started by hand (or from Add/Remove Programs)
        if (Path.GetFileName(Exe).Equals("uninstall.exe", IC))
        {
            string self = Path.GetDirectoryName(Exe);
            if (!Confirm("Uninstall " + Friendly + " from " + self + "?")) return 0;
            return Uninstall(self, true);
        }

        bool admin = IsAdmin();
        if (silent)
        {
            Options o = new Options();
            o.AllUsers = scope == null ? DefaultAll() : scope == "all";
            if (o.AllUsers && !admin) return Relaunch(QuoteArgs(args), true);
            o.Dir = dir != null ? dir : DefaultDir(o.AllUsers);
            o.AddPath = addPath.HasValue ? addPath.Value : DefAddPath;
            o.Shortcut = shortcut.HasValue ? shortcut.Value : DefShortcut;
            o.RunAsAdmin = runAdmin.HasValue ? runAdmin.Value : DefRunAdmin;
            try { Install(o, (Verbose && ConsoleReady) ? new Progress(ConsoleLog) : null); return 0; }
            catch (Exception ex)
            {
                if (ConsoleReady) Console.WriteLine("Error: " + ex.Message);
                return 1;
            }
        }

        bool lockedAll = scope == "all" && admin;
        bool popup = ShowScopePopup && !lockedAll;
        bool initAll = lockedAll || DefaultAll();
        if (!popup && initAll && !admin) return Relaunch(ModeArg + "--scope:all", false);
#if HAS_GUI
        if (!CliMode)
        {
            Application.Run(new SetupForm(admin, popup, initAll));
            return 0;
        }
#endif
        return ConsoleWizard(admin, popup, initAll);
    }

#if HAS_GUI
    [DllImport("kernel32.dll")] static extern bool AttachConsole(int pid);
    [DllImport("kernel32.dll")] static extern bool AllocConsole();
    static void OpenConsole()
    {
        if (!AttachConsole(-1)) AllocConsole();
        StreamWriter o = new StreamWriter(Console.OpenStandardOutput()); o.AutoFlush = true;
        StreamWriter e = new StreamWriter(Console.OpenStandardError()); e.AutoFlush = true;
        Console.SetOut(o); Console.SetError(e);
        Console.SetIn(new StreamReader(Console.OpenStandardInput()));
    }
#endif

    internal static string ModeArg { get { return CliMode ? "--cli " : ""; } }

    static bool Yes(string s)
    {
        s = s.Trim('"').ToLowerInvariant();
        return s == "yes" || s == "y" || s == "true" || s == "1";
    }

    internal static bool IsAdmin()
    {
        return new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
    }

    static string Expand(string s) { return Environment.ExpandEnvironmentVariables(s); }

    static string FullTrim(string p) { return Path.GetFullPath(p).TrimEnd('\\'); }

    // true if path is parent itself or inside it (proper path-segment comparison)
    static bool IsUnder(string path, string parent)
    {
        if (string.IsNullOrEmpty(path) || string.IsNullOrEmpty(parent)) return false;
        try
        {
            string p = Path.GetFullPath(path).TrimEnd('\\') + "\\";
            string q = Path.GetFullPath(parent).TrimEnd('\\') + "\\";
            return p.StartsWith(q, IC);
        }
        catch (Exception) { return false; }
    }

    static bool UnderPF(string p)
    {
        return IsUnder(p, Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles))
            || IsUnder(p, Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86))
            || IsUnder(p, Environment.GetEnvironmentVariable("ProgramW6432"));
    }

    // scope used when the "who is it for" popup is off
    internal static bool DefaultAll()
    {
        if (DefLoc.Length > 0) return UnderPF(Expand(DefLoc));
        return SetupIsAdmin;
    }

    internal static string DefaultDir(bool allUsers)
    {
        string d = "";
        if (allUsers) d = DefLoc;
        else if (DefUserLoc.Length > 0) d = DefUserLoc;
        else if (DefLoc.Length > 0 && !UnderPF(Expand(DefLoc))) d = DefLoc;
        if (d.Length > 0) return Expand(d).TrimEnd('\\');
        if (allUsers) return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), Product);
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", Product);
    }

    // returns an error text if the folder must not be used, otherwise null
    internal static string CheckDir(string dir, bool allUsers)
    {
        if (string.IsNullOrWhiteSpace(dir)) return "Choose an install folder.";
        string full;
        try { full = FullTrim(dir); }
        catch (Exception) { return "That is not a valid folder path."; }
        string pathRoot = Path.GetPathRoot(full);
        if (string.IsNullOrEmpty(pathRoot) || full.Length <= pathRoot.TrimEnd('\\').Length)
            return "Please do not install into a drive root.";
        Environment.SpecialFolder[] special = {
            Environment.SpecialFolder.Windows, Environment.SpecialFolder.System,
            Environment.SpecialFolder.ProgramFiles, Environment.SpecialFolder.ProgramFilesX86,
            Environment.SpecialFolder.CommonApplicationData, Environment.SpecialFolder.UserProfile,
            Environment.SpecialFolder.DesktopDirectory, Environment.SpecialFolder.CommonDesktopDirectory,
            Environment.SpecialFolder.MyDocuments, Environment.SpecialFolder.LocalApplicationData,
            Environment.SpecialFolder.ApplicationData };
        foreach (Environment.SpecialFolder f in special)
        {
            string p = Environment.GetFolderPath(f);
            if (p.Length > 0 && full.Equals(p.TrimEnd('\\'), IC))
                return "Please choose a dedicated sub-folder, not " + p + " itself.";
        }
        if (IsUnder(full, Environment.GetFolderPath(Environment.SpecialFolder.Windows)))
            return "Do not install into the Windows folder.";
        if (allUsers && !UnderPF(full))
            return "Installs for all users must be inside Program Files (a folder only administrators can change). Choose a folder there, or install for the current user only.";
        return null;
    }

    static string LnkName
    {
        get
        {
            string n = Friendly;
            foreach (char c in Path.GetInvalidFileNameChars()) n = n.Replace(c, '_');
            return n + ".lnk";
        }
    }

    static string QuoteArgs(string[] args)
    {
        StringBuilder b = new StringBuilder();
        foreach (string a in args)
        {
            if (b.Length > 0) b.Append(' ');
            b.Append('"').Append(a.TrimEnd('\\').Replace("\"", "\\\"")).Append('"');
        }
        return b.ToString();
    }

    // restart this exe elevated (UAC). Returns 1223 if the user cancels the prompt.
    internal static int Relaunch(string rawArgs, bool wait)
    {
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo(Exe, rawArgs);
            psi.Verb = "runas";
            psi.UseShellExecute = true;
            Process p = Process.Start(psi);
            if (wait && p != null) { p.WaitForExit(); return p.ExitCode; }
            return 0;
        }
        catch (Win32Exception) { return 1223; }
    }

    // log(percent, text): percent < 0 = detail line only, text == null = progress only
    static void Say(Progress log, int percent, string text)
    {
        if (log != null) log(percent, text);
    }

    static void V(Progress log, string text)
    {
        if (Verbose && log != null) log(-1, text);
    }

    // verbose line straight to the console (uninstall has no progress callback)
    static void Vc(string text)
    {
        if (Verbose && ConsoleReady) Console.WriteLine("       " + text);
    }

    internal static void ConsoleLog(int p, string t)
    {
        if (t == null) return;
        Console.WriteLine(p < 0 ? "       " + t : "[" + p.ToString().PadLeft(3) + "%] " + t);
    }

    internal static string Summary(Options o)
    {
        StringBuilder b = new StringBuilder();
        b.AppendLine("Application:      " + Friendly);
        if (Publisher.Length > 0) b.AppendLine("Publisher:        " + Publisher);
        b.AppendLine("Version:          " + AppVersion);
        b.AppendLine("Installed for:    " + (o.AllUsers ? "all users" : "current user"));
        b.AppendLine("Location:         " + o.Dir);
        b.AppendLine("Add to PATH:      " + (o.AddPath ? "yes" : "no"));
        if (MainExe.Length > 0)
        {
            b.AppendLine("Desktop shortcut: " + (o.Shortcut ? "yes" : "no"));
            b.AppendLine("Run as admin:     " + (o.RunAsAdmin ? "yes" : "no"));
        }
        return b.ToString();
    }

    static void AddOnce(List<string> list, string v)
    {
        if (!list.Contains(v)) list.Add(v);
    }

    internal static void Install(Options o, Progress log)
    {
        Stopwatch sw = Stopwatch.StartNew();
        string dir = FullTrim(o.Dir);
        string err = CheckDir(dir, o.AllUsers);
        if (err != null) throw new InvalidOperationException(err);
        if (o.AllUsers && !IsAdmin()) throw new InvalidOperationException("Installing for all users needs administrator rights.");
        o.Dir = dir;
        Directory.CreateDirectory(dir);
        Say(log, 0, "Installing to " + dir);
        V(log, "Scope: " + (o.AllUsers ? "all users" : "current user") + "; running as administrator: " + IsAdmin());
        V(log, "Setup file: " + Exe);

        List<string> files = new List<string>();
        List<string> dirs = new List<string>();
        string root = dir + "\\";
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip"))
        using (ZipArchive zip = new ZipArchive(s, ZipArchiveMode.Read))
        {
            int n = zip.Entries.Count, i = 0;
            Say(log, 1, "Extracting " + n + " entries...");
            foreach (ZipArchiveEntry e in zip.Entries)
            {
                i++;
                string rel = e.FullName.Replace('/', '\\');
                if (rel.Length == 0) continue;
                string dest = Path.GetFullPath(Path.Combine(dir, rel));
                if (!dest.StartsWith(root, IC))   // never write outside the install folder
                {
                    V(log, "Skipped (outside the install folder): " + rel);
                    continue;
                }
                if (rel.EndsWith("\\"))
                {
                    Directory.CreateDirectory(dest);
                    AddOnce(dirs, rel.TrimEnd('\\'));
                }
                else
                {
                    if (rel.Equals(ReceiptName, IC)) continue;
                    string parent = Path.GetDirectoryName(rel);
                    while (!string.IsNullOrEmpty(parent)) { AddOnce(dirs, parent); parent = Path.GetDirectoryName(parent); }
                    Directory.CreateDirectory(Path.GetDirectoryName(dest));
                    using (Stream src = e.Open())
                    using (FileStream dst = File.Create(dest)) src.CopyTo(dst);
                    files.Add(rel);
                }
                Say(log, i * 80 / n, Verbose ? "Extracted " + rel : null);
            }
            Say(log, 80, "Extracted " + files.Count + " files");
        }
        string un = Path.Combine(dir, "uninstall.exe");
        File.Copy(Exe, un, true);
        Say(log, 82, "Created uninstall.exe");
        V(log, "uninstall.exe: " + un);

        // receipt: exactly what we wrote, so uninstall removes only that
        List<string> lines = new List<string>();
        lines.Add("PRODUCT=" + Product);
        lines.Add("SCOPE=" + (o.AllUsers ? "all" : "user"));
        foreach (string f in files) lines.Add("F=" + f);
        foreach (string d in dirs) lines.Add("D=" + d);
        string receipt = Path.Combine(dir, ReceiptName);
        File.WriteAllLines(receipt, lines.ToArray(), new UTF8Encoding(false));
        V(log, "Receipt: " + receipt + " (" + files.Count + " files, " + dirs.Count + " folders)");

        string main = MainExe.Length > 0 ? Path.Combine(dir, MainExe) : null;
        RegisterUninstall(dir, main, o.AllUsers);
        Say(log, 88, "Registered in Apps & features");
        V(log, "Registry: " + (o.AllUsers ? "HKLM" : "HKCU") + "\\" + ArpKey);
        if (o.AddPath)
        {
            SetPath(dir, true, o.AllUsers);
            Say(log, 92, "Added to PATH (" + (o.AllUsers ? "all users" : "current user") + ")");
            V(log, "Registry: " + (o.AllUsers ? "HKLM\\" + MachineEnvKey : "HKCU\\Environment") + "  Path (REG_EXPAND_SZ), then WM_SETTINGCHANGE broadcast");
        }
        if (o.Shortcut && main != null)
        {
            CreateShortcut(main, dir, o.AllUsers);
            Say(log, 95, "Created desktop shortcut");
            V(log, "Shortcut: " + Path.Combine(DesktopDir(o.AllUsers), LnkName) + " -> " + main);
        }
        if (o.RunAsAdmin && main != null)
        {
            SetRunAsAdmin(main, true, o.AllUsers);
            Say(log, 98, Friendly + " will always run as administrator");
            V(log, "Registry: " + (o.AllUsers ? "HKLM" : "HKCU") + "\\" + LayersKey + "  [" + main + "] = ~ RUNASADMIN");
        }
        Say(log, 100, "Done.");
        V(log, "Finished in " + sw.ElapsedMilliseconds + " ms");
    }

    static bool ReadReceipt(string dir, out string scope, List<string> files, List<string> dirs)
    {
        scope = null;
        string f = Path.Combine(dir, ReceiptName);
        if (!File.Exists(f)) return false;
        bool productOk = false;
        foreach (string line in File.ReadAllLines(f))
        {
            if (line.StartsWith("PRODUCT=")) productOk = line.Substring(8) == Product;
            else if (line.StartsWith("SCOPE=")) scope = line.Substring(6);
            else if (line.StartsWith("F=")) files.Add(line.Substring(2));
            else if (line.StartsWith("D=")) dirs.Add(line.Substring(2));
        }
        return productOk;
    }

    static string ArpKey { get { return @"Software\Microsoft\Windows\CurrentVersion\Uninstall\" + Product; } }

    static void RegisterUninstall(string dir, string main, bool allUsers)
    {
        RegistryKey root = allUsers ? Registry.LocalMachine : Registry.CurrentUser;
        string un = Path.Combine(dir, "uninstall.exe");
        using (RegistryKey k = root.CreateSubKey(ArpKey))
        {
            k.SetValue("DisplayName", Friendly);
            if (Publisher.Length > 0) k.SetValue("Publisher", Publisher);
            k.SetValue("DisplayVersion", AppVersion);
            k.SetValue("InstallLocation", dir);
            k.SetValue("UninstallString", "\"" + un + "\"");
            k.SetValue("DisplayIcon", main != null ? main : un);
            k.SetValue("NoModify", 1, RegistryValueKind.DWord);
            k.SetValue("NoRepair", 1, RegistryValueKind.DWord);
        }
    }

    static void UnregisterUninstall(string dir)
    {
        foreach (RegistryKey root in new RegistryKey[] { Registry.CurrentUser, Registry.LocalMachine })
        {
            try
            {
                bool match = false;
                using (RegistryKey k = root.OpenSubKey(ArpKey))
                {
                    if (k != null)
                    {
                        string loc = k.GetValue("InstallLocation") as string;
                        match = loc != null && loc.TrimEnd('\\').Equals(dir.TrimEnd('\\'), IC);
                    }
                }
                if (match) root.DeleteSubKeyTree(ArpKey);
            }
            catch (Exception) { }
        }
    }

    // ---- PATH: edited in the registry as REG_EXPAND_SZ so existing %VAR% entries survive ----
    static bool SamePath(string a, string b)
    {
        return Expand(a).TrimEnd('\\').Equals(Expand(b).TrimEnd('\\'), IC);
    }

    static void SetPath(string dir, bool add, bool machine)
    {
        using (RegistryKey k = machine
            ? Registry.LocalMachine.OpenSubKey(MachineEnvKey, true)
            : Registry.CurrentUser.OpenSubKey("Environment", true))
        {
            if (k == null) return;
            string cur = (k.GetValue("Path", "", RegistryValueOptions.DoNotExpandEnvironmentNames) as string) ?? "";
            List<string> parts = new List<string>();
            foreach (string p in cur.Split(new char[] { ';' }, StringSplitOptions.RemoveEmptyEntries))
                if (!SamePath(p, dir)) parts.Add(p);
            if (add) parts.Add(dir);
            k.SetValue("Path", string.Join(";", parts.ToArray()), RegistryValueKind.ExpandString);
        }
        try
        {
            UIntPtr r;
            SendMessageTimeout((IntPtr)0xFFFF, 0x1A, UIntPtr.Zero, "Environment", 2, 5000, out r);   // tell running apps
        }
        catch (Exception) { }
    }

    static string DesktopDir(bool allUsers)
    {
        return Environment.GetFolderPath(allUsers ? Environment.SpecialFolder.CommonDesktopDirectory : Environment.SpecialFolder.DesktopDirectory);
    }

    static void CreateShortcut(string exe, string dir, bool allUsers)
    {
        dynamic sh = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));
        dynamic lnk = sh.CreateShortcut(Path.Combine(DesktopDir(allUsers), LnkName));
        lnk.TargetPath = exe;
        lnk.WorkingDirectory = dir;
        lnk.Save();
    }

    // "run as administrator" through the Windows compatibility layer (applies to every way of launching the exe)
    static void SetRunAsAdmin(string exe, bool on, bool machine)
    {
        RegistryKey root = machine ? Registry.LocalMachine : Registry.CurrentUser;
        if (on)
        {
            using (RegistryKey k = root.CreateSubKey(LayersKey)) k.SetValue(exe, "~ RUNASADMIN");
        }
        else
        {
            using (RegistryKey k = root.OpenSubKey(LayersKey, true))
                if (k != null) k.DeleteValue(exe, false);
        }
    }

    static void RemoveShortcuts(string dir)
    {
        foreach (bool all in new bool[] { false, true })
        {
            string f = Path.Combine(DesktopDir(all), LnkName);
            try
            {
                if (!File.Exists(f)) continue;
                dynamic sh = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));
                dynamic lnk = sh.CreateShortcut(f);
                string t = (string)lnk.TargetPath;
                if (t != null && t.StartsWith(dir + "\\", IC)) File.Delete(f);
            }
            catch (Exception) { }
        }
    }

    static void DeleteInside(string dir, string rel, bool isDir)
    {
        try
        {
            string full = Path.GetFullPath(Path.Combine(dir, rel));
            if (!full.StartsWith(dir + "\\", IC)) return;   // ignore anything outside the install folder
            if (isDir)
            {
                if (Directory.Exists(full)) Directory.Delete(full, false);   // only if empty, never recursive
            }
            else if (File.Exists(full))
            {
                File.SetAttributes(full, FileAttributes.Normal);
                File.Delete(full);
            }
        }
        catch (Exception) { }
    }

    static int Uninstall(string dir, bool showDone)
    {
        string scope = null;
        List<string> files = new List<string>();
        List<string> dirs = new List<string>();
        try { dir = FullTrim(dir); } catch (Exception) { Msg("Invalid folder."); return 1; }
        if (CheckDir(dir, false) != null || !ReadReceipt(dir, out scope, files, dirs))
        {
            Msg("This folder was not installed by " + Friendly + " setup, so nothing was removed:" + Environment.NewLine + dir);
            return 1;
        }
        string raw = ModeArg + "--uninstall:\"" + dir + "\"" + (showDone ? " --show-done" : "");
        if (scope == "all" && !IsAdmin()) return Relaunch(raw, false);

        string exeDir = Path.GetDirectoryName(Exe).TrimEnd('\\');
        if (exeDir.Equals(dir, IC))
        {
            // run from a randomly named temp folder so this folder (and this exe) can be removed
            string td = Path.Combine(Path.GetTempPath(), "setup_" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(td);
            string tmp = Path.Combine(td, AppName + "_remove.exe");
            File.Copy(Exe, tmp, true);
            try { MoveFileEx(tmp, null, 4); MoveFileEx(td, null, 4); } catch (Exception) { }   // best-effort cleanup at reboot
            Process.Start(tmp, raw);
            return 0;
        }
        try
        {
            Vc("Uninstalling " + Friendly + " from " + dir + " (scope: " + scope + ")");
            RemoveShortcuts(dir);
            Vc("Desktop shortcuts removed (if present)");
            if (MainExe.Length > 0)
            {
                string main = Path.Combine(dir, MainExe);
                try { SetRunAsAdmin(main, false, false); } catch (Exception) { }
                try { SetRunAsAdmin(main, false, true); } catch (Exception) { }
            }
            try { SetPath(dir, false, false); } catch (Exception) { }
            try { SetPath(dir, false, true); } catch (Exception) { }
            Vc("PATH entries removed (user and machine)");
            UnregisterUninstall(dir);
            Vc("Apps & features entry removed");

            for (int i = files.Count - 1; i >= 0; i--) DeleteInside(dir, files[i], false);
            dirs.Sort(delegate(string a, string b) { return b.Length.CompareTo(a.Length); });
            foreach (string d in dirs) DeleteInside(dir, d, true);
            for (int i = 0; i < 20; i++)
            {
                try { File.Delete(Path.Combine(dir, "uninstall.exe")); break; }
                catch (Exception) { Thread.Sleep(250); }
            }
            try { File.Delete(Path.Combine(dir, ReceiptName)); } catch (Exception) { }
            Vc("Removed " + files.Count + " files / " + dirs.Count + " folders listed in the receipt");
            try { Directory.Delete(dir, false); } catch (Exception) { }

            if (showDone)
                Msg(Directory.Exists(dir)
                    ? Friendly + " was uninstalled. Files that are not part of the installation were left in " + dir + "."
                    : Friendly + " was uninstalled.");
            return 0;
        }
        catch (Exception ex)
        {
            if (showDone) Msg(ex.Message);
            return 1;
        }
    }

    internal static void Msg(string text)
    {
#if HAS_GUI
        if (!CliMode) { MessageBox.Show(text, Friendly); return; }
#endif
        Console.WriteLine(text);
    }

    internal static bool Confirm(string text)
    {
#if HAS_GUI
        if (!CliMode) return MessageBox.Show(text, Friendly, MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes;
#endif
        return Ask(text, true);
    }

    static string AskStr(string q, string def)
    {
        Console.Write(q + " [" + def + "]: ");
        string s = Console.ReadLine();
        return string.IsNullOrWhiteSpace(s) ? def : s.Trim().Trim('"');
    }

    internal static bool Ask(string q, bool def)
    {
        Console.Write(q + (def ? " [Y/n]: " : " [y/N]: "));
        string s = (Console.ReadLine() ?? "").Trim().ToLowerInvariant();
        if (s.Length == 0) return def;
        return s[0] == 'y';
    }

    static int ConsoleWizard(bool admin, bool popup, bool initAll)
    {
        Console.WriteLine(Friendly + " Setup");
        Console.WriteLine();
        Options o = new Options();
        o.AllUsers = initAll;
        if (popup)
        {
            Console.WriteLine("Install for:");
            Console.WriteLine("  1) Current user only");
            Console.WriteLine("  2) All users" + (admin ? "" : "  (needs administrator - UAC prompt)"));
            o.AllUsers = AskStr("Choose", initAll ? "2" : "1") == "2";
            if (o.AllUsers && !admin) return Relaunch(ModeArg + "--scope:all", false);
        }
        if (AskLocation)
        {
            while (true)
            {
                o.Dir = AskStr("Install location", DefaultDir(o.AllUsers)).TrimEnd('\\');
                string err = CheckDir(o.Dir, o.AllUsers);
                if (err == null) break;
                Console.WriteLine(err);
            }
        }
        else o.Dir = DefaultDir(o.AllUsers);
        o.AddPath = ShowPathBox ? Ask("Add to PATH?", DefAddPath) : DefAddPath;
        if (MainExe.Length > 0)
        {
            o.Shortcut = ShowShortBox ? Ask("Create a desktop shortcut?", DefShortcut) : DefShortcut;
            o.RunAsAdmin = ShowAdminBox ? Ask("Always run " + Friendly + " as administrator?", DefRunAdmin) : DefRunAdmin;
        }
        if (ShowDetails)
        {
            Console.WriteLine();
            Console.WriteLine("Install details:");
            Console.WriteLine(Summary(o));
            if (!Verbose) Verbose = Ask("Show a detailed (verbose) log?", false);
            if (!Ask("Install now?", true)) return 0;
        }
        int code = 0;
        try
        {
            Install(o, ConsoleLog);
            Console.WriteLine();
            Console.WriteLine(Friendly + " installed.");
        }
        catch (Exception ex)
        {
            Console.WriteLine("Error: " + ex.Message);
            code = 1;
        }
        Console.Write("Press Enter to exit...");
        Console.ReadLine();
        return code;
    }
}

#if HAS_GUI
internal class SetupForm : Form
{
    [DllImport("user32.dll")]
    static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, IntPtr l);

    const int PScope = 0, PLoc = 1, POpt = 2, PDet = 3, PRun = 4;
    static readonly string[] Titles = { "Install for", "Install location", "Options", "Install details", "Installing" };
    Panel[] pages = new Panel[5];
    List<int> flow = new List<int>();
    int idx;
    bool admin;
    Options o = new Options();
    Label title;
    Button back, next, cancel;
    RadioButton rbUser, rbAll;
    TextBox box, summary;
    CheckBox chkPath, chkShort, chkAdmin, chkVerbose;
    ProgressBar bar;
    ListBox log;

    int Cur { get { return flow[idx]; } }

    public SetupForm(bool isAdmin, bool popup, bool initAll)
    {
        admin = isAdmin;
        Text = Setup.Friendly + " Setup";
        ClientSize = new Size(520, 340);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        Font = SystemFonts.MessageBoxFont;

        title = new Label();
        title.SetBounds(15, 12, 490, 28);
        title.Font = new Font(Font.FontFamily, 12f, FontStyle.Bold);
        Controls.Add(title);
        for (int i = 0; i < 5; i++)
        {
            pages[i] = new Panel();
            pages[i].SetBounds(15, 50, 490, 230);
            Controls.Add(pages[i]);
        }

        // scope
        rbUser = new RadioButton(); rbUser.Text = "Install for me only (current user)"; rbUser.SetBounds(10, 20, 460, 24);
        Label d1 = new Label(); d1.Text = "No administrator rights needed."; d1.SetBounds(30, 46, 440, 20);
        rbAll = new RadioButton(); rbAll.Text = "Install for all users"; rbAll.SetBounds(10, 90, 460, 24);
        Label d2 = new Label(); d2.Text = admin ? "Running as administrator." : "Requires administrator permission (UAC prompt).";
        d2.SetBounds(30, 116, 440, 20);
        rbAll.CheckedChanged += delegate { UpdateShield(); };
        pages[PScope].Controls.AddRange(new Control[] { rbUser, d1, rbAll, d2 });

        // location
        Label l1 = new Label(); l1.Text = "Setup will install " + Setup.Friendly + " in this folder:"; l1.SetBounds(0, 20, 480, 20);
        box = new TextBox(); box.SetBounds(0, 48, 400, 24);
        Button browse = new Button(); browse.Text = "Browse..."; browse.SetBounds(410, 46, 75, 27);
        browse.Click += delegate
        {
            using (FolderBrowserDialog d = new FolderBrowserDialog())
                if (d.ShowDialog() == DialogResult.OK) box.Text = d.SelectedPath;
        };
        pages[PLoc].Controls.AddRange(new Control[] { l1, box, browse });

        // options (only the ones that are enabled)
        chkPath = new CheckBox(); chkPath.Text = "Add to PATH"; chkPath.Checked = Setup.DefAddPath;
        chkShort = new CheckBox(); chkShort.Text = "Create a desktop shortcut"; chkShort.Checked = Setup.DefShortcut;
        chkAdmin = new CheckBox(); chkAdmin.Text = "Always run " + Setup.Friendly + " as administrator"; chkAdmin.Checked = Setup.DefRunAdmin;
        int y = 20;
        bool anyOpt = false;
        if (Setup.ShowPathBox) { chkPath.SetBounds(10, y, 460, 24); pages[POpt].Controls.Add(chkPath); y += 40; anyOpt = true; }
        if (Setup.MainExe.Length > 0 && Setup.ShowShortBox) { chkShort.SetBounds(10, y, 460, 24); pages[POpt].Controls.Add(chkShort); y += 40; anyOpt = true; }
        if (Setup.MainExe.Length > 0 && Setup.ShowAdminBox) { chkAdmin.SetBounds(10, y, 460, 24); pages[POpt].Controls.Add(chkAdmin); y += 40; anyOpt = true; }

        // details
        summary = new TextBox(); summary.Multiline = true; summary.ReadOnly = true; summary.SetBounds(0, 10, 490, 175);
        chkVerbose = new CheckBox(); chkVerbose.Text = "Show a detailed (verbose) log"; chkVerbose.Checked = Setup.Verbose; chkVerbose.SetBounds(0, 195, 440, 24);
        pages[PDet].Controls.AddRange(new Control[] { summary, chkVerbose });

        // progress
        bar = new ProgressBar(); bar.SetBounds(0, 10, 490, 20);
        log = new ListBox(); log.SetBounds(0, 40, 490, 185);
        pages[PRun].Controls.AddRange(new Control[] { bar, log });

        back = new Button(); back.Text = "< Back"; back.SetBounds(265, 295, 75, 28);
        next = new Button(); next.SetBounds(345, 295, 75, 28); next.FlatStyle = FlatStyle.System;
        cancel = new Button(); cancel.Text = "Cancel"; cancel.SetBounds(430, 295, 75, 28);
        back.Click += delegate { idx--; Go(); };
        next.Click += OnNext;
        cancel.Click += delegate { Close(); };
        Controls.AddRange(new Control[] { back, next, cancel });

        o.AllUsers = initAll;
        rbAll.Checked = initAll;
        rbUser.Checked = !initAll;
        box.Text = Setup.DefaultDir(initAll);

        if (popup) flow.Add(PScope);
        if (Setup.AskLocation) flow.Add(PLoc);
        if (anyOpt) flow.Add(POpt);
        if (Setup.ShowDetails) flow.Add(PDet);
        flow.Add(PRun);
        idx = 0;
        Go();
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        UpdateShield();
        if (Cur == PRun) { Gather(); DoInstall(); }   // nothing to ask: install straight away
    }

    void UpdateShield()
    {
        if (flow.Count == 0) return;   // called by CheckedChanged while the form is still being built
        bool show = Cur == PScope && rbAll.Checked && !admin;
        SendMessage(next.Handle, 0x160C, IntPtr.Zero, show ? new IntPtr(1) : IntPtr.Zero);
    }

    void Go()
    {
        for (int i = 0; i < pages.Length; i++) pages[i].Visible = i == Cur;
        title.Text = Titles[Cur];
        back.Enabled = idx > 0 && Cur != PRun;
        bool nextIsRun = idx + 1 < flow.Count && flow[idx + 1] == PRun;
        next.Text = Cur == PRun ? "Finish" : (nextIsRun ? "Install" : "Next");
        UpdateShield();
    }

    void Gather()
    {
        o.Dir = Setup.AskLocation ? box.Text.Trim().TrimEnd('\\') : Setup.DefaultDir(o.AllUsers);
        o.AddPath = chkPath.Checked;
        o.Shortcut = chkShort.Checked && Setup.MainExe.Length > 0;
        o.RunAsAdmin = chkAdmin.Checked && Setup.MainExe.Length > 0;
    }

    void OnNext(object sender, EventArgs e)
    {
        int c = Cur;
        if (c == PRun) { Close(); return; }
        if (c == PScope)
        {
            if (rbAll.Checked && !admin)
            {
                if (Setup.Relaunch(Setup.ModeArg + "--scope:all", false) == 0) Close();
                return;
            }
            o.AllUsers = rbAll.Checked;
            box.Text = Setup.DefaultDir(o.AllUsers);
        }
        else if (c == PLoc)
        {
            string err = Setup.CheckDir(box.Text.Trim(), o.AllUsers);
            if (err != null)
            {
                MessageBox.Show(err, Setup.Friendly, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
        }
        idx++;
        int n = Cur;
        if (n == PDet || n == PRun) Gather();
        if (n == PDet) summary.Text = Setup.Summary(o);
        Go();
        if (n == PRun) DoInstall();
    }

    void DoInstall()
    {
        next.Enabled = false; back.Enabled = false; cancel.Enabled = false;
        Setup.Verbose = chkVerbose.Checked;
        try
        {
            Setup.Install(o, delegate(int p, string t)
            {
                if (p >= 0) bar.Value = Math.Min(100, p);
                if (t != null)
                {
                    log.Items.Add(t);
                    log.TopIndex = log.Items.Count - 1;
                }
                Application.DoEvents();
            });
            log.Items.Add("Installation complete.");
        }
        catch (Exception ex)
        {
            log.Items.Add("ERROR: " + ex.Message);
        }
        next.Text = "Finish";
        next.Enabled = true;
    }
}
#endif
'@

# C# string literal with every special character escaped (nothing a value contains can break out of the string)
function CsStr([string]$s) {
    $sb = New-Object Text.StringBuilder
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '\'  { [void]$sb.Append('\\') }
            '"'  { [void]$sb.Append('\"') }
            default {
                if ([int]$ch -lt 32 -or [int]$ch -gt 126) { [void]$sb.AppendFormat('\u{0:X4}', [int]$ch) }
                else { [void]$sb.Append($ch) }
            }
        }
    }
    '"' + $sb.ToString() + '"'
}
function CsBool([bool]$b) { if ($b) { 'true' } else { 'false' } }

$tokens = @{
    '__FRIENDLY__'   = CsStr $FriendlyName
    '__PRODUCT__'    = CsStr $ProductName
    '__PUBLISHER__'  = CsStr $Publisher
    '__VERSION__'    = CsStr $Version
    '__NAME__'       = CsStr $Name
    '__EXE__'        = CsStr $mainExe
    '__DEFLOC__'     = CsStr $DefaultInstallLocation
    '__DEFUSERLOC__' = CsStr $DefaultUserInstallLocation
    '__SETUPADMIN__' = CsBool $SetupAdmin
    '__SCOPEPOPUP__' = CsBool $InstallToWhatUserPopup
    '__ASKLOC__'     = CsBool $InstallLocation
    '__DETAILS__'    = CsBool $InstallDetails
    '__PATHBOX__'    = CsBool $AddToPathCheckBox
    '__PATHDEF__'    = CsBool $AddToPath
    '__SHORTBOX__'   = CsBool $DesktopShortcutCheckBox
    '__SHORTDEF__'   = CsBool $DesktopShortcut
    '__ADMINBOX__'   = CsBool $RunAppAsAdminCheckBox
    '__ADMINDEF__'   = CsBool $RunAppAsAdmin
    '__VERBOSE__'    = CsBool $SetupVerbose
}
# single pass: a value containing "__SOMETHING__" can never be re-substituted
$cs = [regex]::Replace($cs, '__[A-Z]+__', [Text.RegularExpressions.MatchEvaluator]{
    param($m)
    if ($tokens.ContainsKey($m.Value)) { $tokens[$m.Value] } else { $m.Value }
})
$cs | Set-Content -LiteralPath (Join-Path $build 'Setup.cs') -Encoding UTF8

# ---------------------------------------------------------------- compile
$defines = @(); if ($GUISetup) { $defines += 'HAS_GUI' }; if ($CLISetup) { $defines += 'HAS_CLI' }
$cscArgs = @('/nologo', '/optimize+', '/nowarn:162,219', "/out:$Output",
             "/win32manifest:$(Join-Path $build 'app.manifest')",
             "/resource:$zip,payload.zip",
             "/define:$($defines -join ',')",
             '/r:System.IO.Compression.dll', '/r:System.Windows.Forms.dll',
             '/r:System.Drawing.dll', '/r:Microsoft.CSharp.dll')
if ($GUISetup) { $cscArgs += '/target:winexe'; Write-Verbose 'Subsystem: GUI (winexe)' }
else { $cscArgs += '/target:exe'; Write-Verbose 'Subsystem: console' }
if ($SetupIcon) { $cscArgs += "/win32icon:$SetupIcon"; Write-Verbose "Icon: $SetupIcon" }
$cscArgs += (Join-Path $build 'Setup.cs')

Write-Verbose "csc $($cscArgs -join ' ')"
$cscOut = & $csc @cscArgs 2>&1
if ($LASTEXITCODE -ne 0) { $cscOut | Out-Host; throw "csc failed ($LASTEXITCODE). Build folder kept: $build" }
$cscOut | ForEach-Object { Write-Verbose "$_" }
Remove-Item -LiteralPath $build -Recurse -Force
Write-Verbose 'Build folder cleaned up.'

# optional code signing (reduces SmartScreen / antivirus warnings)
if ($SignCertThumbprint) {
    $thumb = $SignCertThumbprint -replace '\s', ''
    $cert = Get-ChildItem Cert:\CurrentUser\My, Cert:\LocalMachine\My -ErrorAction SilentlyContinue |
            Where-Object { $_.Thumbprint -eq $thumb } | Select-Object -First 1
    if (-not $cert) { throw "Signing certificate $thumb not found in the CurrentUser/LocalMachine personal stores." }
    $sig = Set-AuthenticodeSignature -FilePath $Output -Certificate $cert -TimestampServer $TimestampServer -HashAlgorithm SHA256
    if ($sig.Status -ne 'Valid') { Write-Warning "Signature status: $($sig.Status) $($sig.StatusMessage)" }
    else { Write-Verbose "Signed with $($cert.Subject)" }
}

Write-Host "Created: $Output"
Write-Host ("SHA256:  " + (Get-FileHash -LiteralPath $Output -Algorithm SHA256).Hash)
