# NexusOptimizer.ps1
# Requires: Windows PowerShell 5.1, WPF
# Safe-by-default: shows commands and requires confirmation before applying system changes.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing

$firstInstance = $false
$Script:ShowEvent = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::AutoReset, 'Local\NexusOptimizerShow', [ref]$firstInstance)
if (!$firstInstance) {
    [void]$Script:ShowEvent.Set()
    $Script:ShowEvent.Dispose()
    return
}

$Script:AppRoot = $null
try { if ($PSScriptRoot) { $Script:AppRoot = $PSScriptRoot } } catch {}
try { if (-not $Script:AppRoot -and $PSCommandPath) { $Script:AppRoot = Split-Path -Parent $PSCommandPath } } catch {}
try {
    if (-not $Script:AppRoot -and $MyInvocation -and $MyInvocation.MyCommand) {
        $cmd = $MyInvocation.MyCommand
        $pathProp = $cmd.PSObject.Properties['Path']
        if ($pathProp -and $pathProp.Value) { $Script:AppRoot = Split-Path -Parent ([string]$pathProp.Value) }
    }
} catch {}
try { if (-not $Script:AppRoot -and $global:NexusAppRoot) { $Script:AppRoot = [string]$global:NexusAppRoot } } catch {}
if (-not $Script:AppRoot) { $Script:AppRoot = (Get-Location).Path }
$Script:TweaksPath = Join-Path $Script:AppRoot 'tweaks.json'
$Script:ProfilesPath = Join-Path $Script:AppRoot 'profiles.json'
$Script:BackupsDir = Join-Path $Script:AppRoot 'backups'
$Script:HistoryPath = Join-Path $Script:BackupsDir 'history.json'
$Script:LogPath = Join-Path $Script:BackupsDir 'nexus.log'
$script:HistoryCache = $null
$global:NexusSuppressToggle = $false
$script:ToggleTemplate = $null
$script:PcCpu = $null
$script:PcDisk = $null
$script:GpuCache = $null
$script:MonitorTick = 0
$Script:SnowEnabled = $true
$script:Flakes = New-Object System.Collections.ArrayList
$script:SnowTimer = $null
$script:SnowRand = New-Object System.Random
$script:FlakeGeometry = $null
$script:CapBrush = $null
$script:SnowTick = 0
$script:CapShapes = @{}
$script:SnowLevels = @{}
$script:Window = $null
$script:LastWinX = $null
$script:ShakeReversals = 0
$script:ShakeDist = 0.0
$script:ShakeLastSign = 0
$script:ShakeStart = Get-Date
if (!(Test-Path $Script:BackupsDir)) { New-Item -ItemType Directory -Path $Script:BackupsDir | Out-Null }
if (!(Test-Path $Script:HistoryPath)) { @{ records = @() } | ConvertTo-Json -Depth 8 | Set-Content -Path $Script:HistoryPath -Encoding UTF8 }

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -Path $Script:LogPath -Value $line -Encoding UTF8
    try {
        $tb = $script:Ui.LogBox
        if ($null -ne $tb) {
            $tb.Dispatcher.Invoke([action]{
                $tb.AppendText($line + [Environment]::NewLine)
                $tb.ScrollToEnd()
            })
        }
    } catch {}
}

$script:BrushCache = @{}
function Get-Brush([string]$Color) {
    if (-not $script:BrushCache.ContainsKey($Color)) {
        $b = (New-Object System.Windows.Media.BrushConverter).ConvertFromString($Color)
        if ($b.CanFreeze) { $b.Freeze() }
        $script:BrushCache[$Color] = $b
    }
    return $script:BrushCache[$Color]
}
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Load-JsonFile {
    param([string]$Path)
    if (!(Test-Path $Path)) { return $null }
    return (Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Save-History {
    param($History)
    $script:HistoryCache = $History
    $History | ConvertTo-Json -Depth 10 | Set-Content -Path $Script:HistoryPath -Encoding UTF8
}

function Get-History {
    if ($null -ne $script:HistoryCache) { return $script:HistoryCache }
    $h = Load-JsonFile -Path $Script:HistoryPath
    if ($null -eq $h) { $h = [pscustomobject]@{ records = @() } }
    if ($null -eq $h.records) { $h | Add-Member -NotePropertyName records -NotePropertyValue @() -Force }
    $script:HistoryCache = $h
    return $h
}

function Add-HistoryRecord {
    param($Record)
    $h = Get-History
    $records = @($h.records)
    $records += $Record
    $h.records = $records
    Save-History -History $h
}

function Invoke-NexusCommand {
    param(
        [string]$Command,
        [string]$Engine = 'PowerShell', # PowerShell or CMD
        [int]$TimeoutSec = 120
    )
    Write-Log "Engine=$Engine Command=$Command"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($Engine -eq 'CMD') {
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = "/c $Command"
    } else {
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command $Command"
    }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Output = (($out + $err).Trim())
    }
}

function Get-TweakById([string]$Id) {
    return $Script:Tweaks | Where-Object { $_.id -eq $Id } | Select-Object -First 1
}

function Get-TweakStatus {
    param($Tweak)
    $h = Get-History
    $rec = @($h.records | Where-Object { $_.tweakId -eq $Tweak.id -and $_.action -eq 'apply' -and $_.rolledBack -ne $true })
    if ($rec.Count -gt 0) { return 'Applied' }
    return 'Ready'
}

function New-BackupRecord {
    param($Tweak, $ApplyResult)
    $record = [ordered]@{
        timestamp = (Get-Date -Format 'o')
        tweakId = $Tweak.id
        name = $Tweak.name
        category = $Tweak.category
        action = 'apply'
        applyCommand = $Tweak.apply
        rollbackCommand = $Tweak.rollback
        checkCommand = $Tweak.check
        result = $ApplyResult.Output
        exitCode = $ApplyResult.ExitCode
        rolledBack = $false
    }
    Add-HistoryRecord -Record $record
    $record | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $Script:BackupsDir ("backup_{0}_{1}.json" -f $Tweak.id, (Get-Date -Format 'yyyyMMdd_HHmmss'))) -Encoding UTF8
}

function Mark-RolledBack {
    param([string]$TweakId)
    $h = Get-History
    foreach ($r in @($h.records)) {
        if ($r.tweakId -eq $TweakId -and $r.action -eq 'apply') { $r.rolledBack = $true }
    }
    Save-History -History $h
}

function Confirm-Action {
    param([string]$Title, [string]$Message)
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="NexusOptimizer" Width="440" SizeToContent="Height" WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize" WindowStartupLocation="CenterOwner">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Background" Value="#A0101010"/>
      <Setter Property="BorderBrush" Value="#20CC78"/>
      <Setter Property="FontWeight" Value="Bold"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" CornerRadius="16" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#6620CC78"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Border CornerRadius="14" BorderBrush="#20CC78" BorderThickness="1" Padding="22">
    <Border.Background>
      <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
        <GradientStop Color="#14251A" Offset="0"/>
        <GradientStop Color="#101713" Offset="0.55"/>
        <GradientStop Color="#090B0A" Offset="1"/>
      </LinearGradientBrush>
    </Border.Background>
    <StackPanel>
      <TextBlock x:Name="Ttl" Foreground="#20CC78" FontSize="16" FontWeight="Bold" Margin="0,0,0,12"/>
      <TextBlock x:Name="Msg" Foreground="#F0F0F0" FontSize="14" TextWrapping="Wrap" Margin="0,0,0,20"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
        <Button x:Name="BtnYes" Content="Да" Width="110" Height="36" Margin="0,0,10,0"/>
        <Button x:Name="BtnNo" Content="Нет" Width="110" Height="36"/>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
'@
    $win = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $win.FindName('Ttl').Text = $Title
    $win.FindName('Msg').Text = $Message
    $win.FindName('BtnYes').Add_Click({ $win.Tag = 'Yes'; $win.Close() })
    $win.FindName('BtnNo').Add_Click({ $win.Close() })
    $win.Add_KeyDown({ if ($_.Key -eq 'Escape') { $win.Close() } })
    if ($null -ne $script:Window) { $win.Owner = $script:Window }
    [void]$win.ShowDialog()
    return $win.Tag -eq 'Yes'
}

function Apply-Tweak {
    param($Tweak, [string]$Engine = 'PowerShell')
    if ($null -eq $Tweak) { return }
    $isAdmin = Test-IsAdmin
    $needsAdmin = @('registry','service','powercfg','command') -contains $Tweak.type
    $msg = "Применить твик?`n`n$($Tweak.name)"
    if ($needsAdmin -and -not $isAdmin) { $msg += "`n`nВНИМАНИЕ: Приложение запущено не от имени администратора. Твик может не примениться." }
    if (-not (Confirm-Action -Title 'NexusOptimizer' -Message $msg)) { return }
    try {
        if ($Tweak.type -eq 'note') {
            $result = Invoke-NexusCommand -Command $Tweak.apply -Engine $Engine
        } elseif ($Engine -eq 'CMD' -and $Tweak.type -ne 'registry' -and $Tweak.type -ne 'service') {
            # CMD engine for plain commands; registry/service use PowerShell for reliability
            $result = Invoke-NexusCommand -Command $Tweak.apply -Engine 'CMD'
        } else {
            $result = Invoke-NexusCommand -Command $Tweak.apply -Engine 'PowerShell'
        }
        New-BackupRecord -Tweak $Tweak -ApplyResult $result
        Write-Log "APPLIED [$($Tweak.id)] exit=$($result.ExitCode) $($result.Output)"
        [System.Windows.MessageBox]::Show("Результат:`n$($result.Output)", 'NexusOptimizer', 'OK', 'Information') | Out-Null
    } catch {
        Write-Log "APPLY ERROR [$($Tweak.id)] $($_.Exception.Message)" 'ERROR'
        [System.Windows.MessageBox]::Show("Ошибка: $($_.Exception.Message)", 'NexusOptimizer', 'OK', 'Error') | Out-Null
    }
    Refresh-TweaksGrid
    Refresh-BackupsGrid
}

function Rollback-Tweak {
    param($Tweak, [string]$Engine = 'PowerShell')
    if ($null -eq $Tweak) { return }
    $msg = "Откатить твик?`n`n$($Tweak.name)`n`nКоманда отката:`n$($Tweak.rollback)"
    if (-not (Confirm-Action -Title 'NexusOptimizer - Confirm Rollback' -Message $msg)) { return }
    try {
        $result = Invoke-NexusCommand -Command $Tweak.rollback -Engine 'PowerShell'
        Mark-RolledBack -TweakId $Tweak.id
        Add-HistoryRecord -Record ([ordered]@{ timestamp=(Get-Date -Format 'o'); tweakId=$Tweak.id; name=$Tweak.name; category=$Tweak.category; action='rollback'; applyCommand=$Tweak.apply; rollbackCommand=$Tweak.rollback; result=$result.Output; exitCode=$result.ExitCode; rolledBack=$false })
        Write-Log "ROLLBACK [$($Tweak.id)] exit=$($result.ExitCode) $($result.Output)"
        [System.Windows.MessageBox]::Show("Откат выполнен:`n$($result.Output)", 'NexusOptimizer', 'OK', 'Information') | Out-Null
    } catch {
        Write-Log "ROLLBACK ERROR [$($Tweak.id)] $($_.Exception.Message)" 'ERROR'
        [System.Windows.MessageBox]::Show("Ошибка отката: $($_.Exception.Message)", 'NexusOptimizer', 'OK', 'Error') | Out-Null
    }
    Refresh-TweaksGrid
    Refresh-BackupsGrid
}

function Get-SelectedTweak {
    $row = $script:Ui.TweaksGrid.SelectedItem
    if ($null -eq $row) { return $null }
    return Get-TweakById -Id $row.ID
}

function Refresh-TweaksGrid {
    param([switch]$Silent)
    $filter = $script:Ui.SearchBox.Text
    $cat = $script:Ui.CategoryCombo.SelectedItem
    $script:Ui.TweaksPanel.Children.Clear()
    $shown = 0
    foreach ($t in $Script:Tweaks) {
        $matchText = [string]::IsNullOrWhiteSpace($filter) -or ($t.name -match [regex]::Escape($filter)) -or ($t.description -match [regex]::Escape($filter)) -or ($t.id -match [regex]::Escape($filter)) -or ($t.category -match [regex]::Escape($filter))
        $matchCat = ($null -eq $cat -or $cat -eq 'All' -or $t.category -eq $cat)
        if (-not ($matchText -and $matchCat)) { continue }
        $shown++

        $border = New-Object System.Windows.Controls.Border
        $border.Background = (Get-Brush '#70080808')
        $border.BorderBrush = (Get-Brush '#00000000')
        $border.BorderThickness = '1'; $border.CornerRadius = '12'; $border.Padding = '14'; $border.Margin = '4'

        $grid = New-Object System.Windows.Controls.Grid
        $col1 = New-Object System.Windows.Controls.ColumnDefinition; $col1.Width = '*'
        $col2 = New-Object System.Windows.Controls.ColumnDefinition; $col2.Width = 'Auto'
        [void]$grid.ColumnDefinitions.Add($col1); [void]$grid.ColumnDefinitions.Add($col2)

        $sp = New-Object System.Windows.Controls.StackPanel
        $header = New-Object System.Windows.Controls.StackPanel; $header.Orientation = 'Horizontal'
        $name = New-Object System.Windows.Controls.TextBlock; $name.Text = $t.name; $name.Foreground = '#FFFFFF'; $name.FontSize = 16; $name.FontWeight = 'SemiBold'
        $catBadge = New-Object System.Windows.Controls.Border; $catBadge.Background = '#1A1A1A'; $catBadge.CornerRadius='8'; $catBadge.Padding='8,2'; $catBadge.Margin='10,0,0,0'
        $catTxt = New-Object System.Windows.Controls.TextBlock; $catTxt.Text=$t.category; $catTxt.Foreground='#D4D4D4'; $catTxt.FontSize=11; $catBadge.Child=$catTxt
        $riskBadge = New-Object System.Windows.Controls.Border; $riskBadge.Background = '#1A1A1A'; $riskBadge.CornerRadius='8'; $riskBadge.Padding='8,2'; $riskBadge.Margin='6,0,0,0'
        $riskTxt = New-Object System.Windows.Controls.TextBlock; $riskTxt.Text="Risk: $($t.risk)"; $riskTxt.Foreground='#A3A3A3'; $riskTxt.FontSize=11; $riskBadge.Child=$riskTxt
        [void]$header.Children.Add($name); [void]$header.Children.Add($catBadge); [void]$header.Children.Add($riskBadge)
        $desc = New-Object System.Windows.Controls.TextBlock; $desc.Text=$t.description; $desc.Foreground='#A3A3A3'; $desc.Margin='0,6,0,0'; $desc.TextWrapping='Wrap'
        $idline = New-Object System.Windows.Controls.TextBlock; $idline.Text = "ID: $($t.id)  |  Type: $($t.type)"; $idline.Foreground='#666666'; $idline.Margin='0,4,0,0'; $idline.FontSize=11
        [void]$sp.Children.Add($header); [void]$sp.Children.Add($desc); [void]$sp.Children.Add($idline)

        $right = New-Object System.Windows.Controls.StackPanel; $right.VerticalAlignment='Center'; $right.Margin='16,0,0,0'
        $toggle = New-Object System.Windows.Controls.Primitives.ToggleButton
        $toggle.Width=64; $toggle.Height=34
        $toggle.IsChecked = ((Get-TweakStatus $t) -eq 'Applied')
        # template
        $templateXaml = @"
<ControlTemplate xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' TargetType='ToggleButton'>
  <Grid>
    <Border x:Name='Track' CornerRadius='17' Background='#2A2A2A' BorderBrush='#3A3A3A' BorderThickness='1'/>
    <Ellipse x:Name='Thumb' Width='24' Height='24' Fill='#BDBDBD' HorizontalAlignment='Left' Margin='5,0,0,0'/>
  </Grid>
  <ControlTemplate.Triggers>
    <Trigger Property='IsChecked' Value='True'>
      <Setter TargetName='Track' Property='Background' Value='#FFFFFF'/>
      <Setter TargetName='Track' Property='BorderBrush' Value='#FFFFFF'/>
      <Setter TargetName='Thumb' Property='Fill' Value='#70080808'/>
      <Setter TargetName='Thumb' Property='HorizontalAlignment' Value='Right'/>
      <Setter TargetName='Thumb' Property='Margin' Value='0,0,5,0'/>
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
"@
        if ($null -eq $script:ToggleTemplate) { $script:ToggleTemplate = [Windows.Markup.XamlReader]::Parse($templateXaml) }
        $toggle.Template = $script:ToggleTemplate
        $status = New-Object System.Windows.Controls.TextBlock
        $status.Text = if ($toggle.IsChecked) { 'ON' } else { 'OFF' }
        $status.Foreground = '#D4D4D4'; $status.HorizontalAlignment='Center'; $status.Margin='0,6,0,0'; $status.FontSize=11

        $toggle.Tag = [pscustomobject]@{ tweak = $t; status = $status }
        $toggle.Add_Checked({
            $ctx = $this.Tag
            if ($global:NexusSuppressToggle) { return }
            try {
                $ctx.status.Text = 'ON'
                Apply-Tweak -Tweak $ctx.tweak -Engine 'PowerShell'
            } catch {
                Write-Log "TOGGLE ERROR [$($ctx.tweak.id)] $($_.Exception.Message)" 'ERROR'
                [System.Windows.MessageBox]::Show("Ошибка переключателя: $($_.Exception.Message)", 'NexusOptimizer', 'OK', 'Error') | Out-Null
            }
            $global:NexusSuppressToggle = $true
            $this.IsChecked = ((Get-TweakStatus $ctx.tweak) -eq 'Applied')
            $ctx.status.Text = if ($this.IsChecked) { 'ON' } else { 'OFF' }
            $global:NexusSuppressToggle = $false
        })
        $toggle.Add_Unchecked({
            $ctx = $this.Tag
            if ($global:NexusSuppressToggle) { return }
            try {
                $ctx.status.Text = 'OFF'
                Rollback-Tweak -Tweak $ctx.tweak -Engine 'PowerShell'
            } catch {
                Write-Log "TOGGLE ERROR [$($ctx.tweak.id)] $($_.Exception.Message)" 'ERROR'
                [System.Windows.MessageBox]::Show("Ошибка переключателя: $($_.Exception.Message)", 'NexusOptimizer', 'OK', 'Error') | Out-Null
            }
            $global:NexusSuppressToggle = $true
            $this.IsChecked = ((Get-TweakStatus $ctx.tweak) -eq 'Applied')
            $ctx.status.Text = if ($this.IsChecked) { 'ON' } else { 'OFF' }
            $global:NexusSuppressToggle = $false
        })
        [void]$right.Children.Add($toggle); [void]$right.Children.Add($status)
        [void]$grid.Children.Add($sp)
        [void]$grid.Children.Add($right)
        [System.Windows.Controls.Grid]::SetColumn($right,1)
        $border.Child = $grid
        [void]$script:Ui.TweaksPanel.Children.Add($border)
    }
    $script:Ui.TweakCountText.Text = "Tweaks: $shown / $($Script:Tweaks.Count)"
}

function Render-Profiles {
    $script:Ui.ProfilesPanel.Children.Clear()
    foreach ($p in $Script:Profiles) {
        $border = New-Object System.Windows.Controls.Border
        $border.Background = '#00000000'; $border.BorderBrush = '#00000000'; $border.BorderThickness='1'; $border.CornerRadius='14'; $border.Padding='16'; $border.Margin='6'
        $grid = New-Object System.Windows.Controls.Grid
        $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width='*'
        $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width='Auto'
        [void]$grid.ColumnDefinitions.Add($c1); [void]$grid.ColumnDefinitions.Add($c2)
        $sp = New-Object System.Windows.Controls.StackPanel
        $title = New-Object System.Windows.Controls.TextBlock; $title.Text=$p.name; $title.Foreground='#FFFFFF'; $title.FontSize=20; $title.FontWeight='Bold'
        $desc = New-Object System.Windows.Controls.TextBlock; $desc.Text=$p.description; $desc.Foreground='#A3A3A3'; $desc.Margin='0,6,0,0'; $desc.TextWrapping='Wrap'
        $meta = New-Object System.Windows.Controls.TextBlock; $meta.Text = "Твиков в профиле: $(@($p.tweaks).Count)  |  1 клик = применить"; $meta.Foreground='#777777'; $meta.Margin='0,8,0,0'; $meta.FontSize=12
        [void]$sp.Children.Add($title); [void]$sp.Children.Add($desc); [void]$sp.Children.Add($meta)
        $btn = New-Object System.Windows.Controls.Button
        $btn.Content = 'Применить профиль'
        $btn.Padding='18,12'; $btn.MinWidth=180; $btn.Background='#A0101010'; $btn.Foreground='#F0F0F0'; $btn.BorderBrush='#E10600'; $btn.FontWeight='Bold'
        $localProfile = $p
        $btn.Tag = $p.id
        $btn.Add_Click({ Apply-Profile -ProfileId $this.Tag; Refresh-TweaksGrid })
        [void]$grid.Children.Add($sp)
        [void]$grid.Children.Add($btn)
        [System.Windows.Controls.Grid]::SetColumn($btn,1)
        $border.Child = $grid
        [void]$script:Ui.ProfilesPanel.Children.Add($border)
    }
}

function Refresh-BackupsGrid {
    $h = Get-History
    $lines = @()
    foreach ($r in @($h.records | Sort-Object timestamp -Descending | Select-Object -First 200)) {
        $lines += "[{0}] {1} | {2} | {3} | exit={4} | rolledBack={5}" -f $r.timestamp, $r.action, $r.tweakId, $r.name, $r.exitCode, $r.rolledBack
    }
    if ($script:Ui -and $script:Ui.BackupsText) { $script:Ui.BackupsText.Text = ($lines -join [Environment]::NewLine) }
}
function Get-SystemSnapshot {
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1 Name,NumberOfCores,NumberOfLogicalProcessors,MaxClockSpeed
    $ram = Get-CimInstance Win32_ComputerSystem | Select-Object TotalPhysicalMemory
    $gpu = Get-CimInstance Win32_VideoController | Select-Object Name,AdapterRAM,DriverVersion
    $os = Get-CimInstance Win32_OperatingSystem | Select-Object Caption,Version,BuildNumber,OSArchitecture
    $disks = Get-CimInstance Win32_DiskDrive | Select-Object Model,MediaType,Size,BusType
    return [pscustomobject]@{
        CPU = $cpu
        RAMBytes = $ram.TotalPhysicalMemory
        GPUs = @($gpu)
        OS = $os
        Disks = @($disks)
    }
}

function Format-Bytes([double]$Bytes) {
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes/1GB) }
    if ($Bytes -ge 1MB) { return "{0:N2} MB" -f ($Bytes/1MB) }
    if ($Bytes -ge 1KB) { return "{0:N2} KB" -f ($Bytes/1KB) }
    return "$Bytes B"
}

function Update-Monitor {
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $total = [double]$os.TotalVisibleMemorySize * 1KB
        $free = [double]$os.FreePhysicalMemory * 1KB
        $used = $total - $free
        $ramPct = if ($total -gt 0) { [math]::Round(($used/$total)*100,1) } else { 0 }

        $cpuPct = 0
        try {
            if ($null -eq $script:PcCpu) { $script:PcCpu = New-Object System.Diagnostics.PerformanceCounter('Processor','% Processor Time','_Total') }
            $cpuPct = [math]::Round([double]$script:PcCpu.NextValue(),1)
        } catch {
            $cpuPct = [math]::Round((Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average,1)
        }

        $script:MonitorTick = [int]$script:MonitorTick + 1
        if ($script:MonitorTick % 5 -eq 1) {
            $script:GpuCache = $null
            try {
                $gpuSamples = (Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction Stop).CounterSamples | Where-Object { $_.CookedValue -gt 0 }
                if ($gpuSamples) { $g = [math]::Round((($gpuSamples | Measure-Object -Property CookedValue -Sum).Sum),1); if ($g -gt 100) { $g = 100 }; $script:GpuCache = $g }
            } catch {}
        }
        $gpuPct = $script:GpuCache

        $diskPct = $null
        try {
            if ($null -eq $script:PcDisk) { $script:PcDisk = New-Object System.Diagnostics.PerformanceCounter('PhysicalDisk','% Disk Time','_Total') }
            $diskPct = [math]::Round([double]$script:PcDisk.NextValue(),1); if ($diskPct -gt 100) { $diskPct = 100 }
        } catch {}

        $script:Ui.CpuBar.Value = $cpuPct
        $script:Ui.CpuText.Text = "CPU: $cpuPct%"
        $script:Ui.RamBar.Value = $ramPct
        $script:Ui.RamText.Text = "RAM: $ramPct%  ($(Format-Bytes $used) / $(Format-Bytes $total))"
        if ($null -ne $gpuPct) { $script:Ui.GpuBar.Value = $gpuPct; $script:Ui.GpuText.Text = "GPU: $gpuPct%" } else { $script:Ui.GpuText.Text = "GPU: N/A (counter unavailable)"; $script:Ui.GpuBar.Value = 0 }
        if ($null -ne $diskPct) { $script:Ui.DiskBar.Value = $diskPct; $script:Ui.DiskText.Text = "Disk: $diskPct%" } else { $script:Ui.DiskText.Text = "Disk: N/A"; $script:Ui.DiskBar.Value = 0 }

        # chart history
        $script:CpuHistory.Add([double]$cpuPct)
        $script:RamHistory.Add([double]$ramPct)
        if ($script:CpuHistory.Count -gt 60) { $script:CpuHistory.RemoveAt(0) }
        if ($script:RamHistory.Count -gt 60) { $script:RamHistory.RemoveAt(0) }
        Draw-History
    } catch {
        Write-Log "Monitor update error: $($_.Exception.Message)" 'WARN'
    }
}

function Draw-History {
    $canvas = $script:Ui.ChartCanvas
    $canvas.Children.Clear()
    $w = [double]$canvas.ActualWidth; $h = [double]$canvas.ActualHeight
    if ($w -le 10 -or $h -le 10) { $w = 520; $h = 140 }
    function Add-Polyline([System.Collections.Generic.List[double]]$Values, [string]$Color) {
        if ($Values.Count -lt 2) { return }
        $poly = New-Object System.Windows.Shapes.Polyline
        $poly.Stroke = (Get-Brush $Color)
        $poly.StrokeThickness = 2
        $poly.Opacity = 0.95
        for ($i=0; $i -lt $Values.Count; $i++) {
            $x = ($w / [math]::Max(1,($Values.Count-1))) * $i
            $y = $h - (($Values[$i] / 100.0) * ($h-10)) - 5
            $pt = New-Object System.Windows.Point($x,$y)
            [void]$poly.Points.Add($pt)
        }
        [void]$canvas.Children.Add($poly)
    }
    # grid lines
    foreach ($pct in 25,50,75) {
        $line = New-Object System.Windows.Shapes.Line
        $line.X1 = 0; $line.X2 = $w
        $y = $h - (($pct/100.0) * ($h-10)) - 5
        $line.Y1 = $y; $line.Y2 = $y
        $line.Stroke = (Get-Brush '#2A2A2A')
        $line.StrokeThickness = 1
        [void]$canvas.Children.Add($line)
    }
    Add-Polyline -Values $script:CpuHistory -Color '#F5F7FA'
    Add-Polyline -Values $script:RamHistory -Color '#F2F2F2'
}

function Refresh-SystemInfo {
    $snap = Get-SystemSnapshot
    $cpu = $snap.CPU
    $ramGb = [math]::Round($snap.RAMBytes/1GB,2)
    $gpuNames = ($snap.GPUs | ForEach-Object { $_.Name }) -join " | "
    $disks = ($snap.Disks | ForEach-Object { "{0} ({1})" -f $_.Model, (Format-Bytes $_.Size) }) -join "`n"
    $script:Ui.SysCpuText.Text = "CPU: $($cpu.Name)  |  Cores: $($cpu.NumberOfCores)  |  Threads: $($cpu.NumberOfLogicalProcessors)  |  Max: $($cpu.MaxClockSpeed) MHz"
    $script:Ui.SysRamText.Text = "RAM: $ramGb GB"
    $script:Ui.SysGpuText.Text = "GPU: $gpuNames"
    $script:Ui.SysOsText.Text = "OS: $($snap.OS.Caption) $($snap.OS.Version) ($($snap.OS.OSArchitecture))"
    $script:Ui.SysDiskText.Text = "Disks:`n$disks"
    $script:Ui.AdminText.Text = if (Test-IsAdmin) { 'Admin: YES' } else { 'Admin: NO (some tweaks need elevation)' }
    $script:Ui.AdminText.Foreground = if (Test-IsAdmin) { '#4ADE80' } else { '#FBBF24' }
}

function Get-NvidiaInfo {
    $info = [ordered]@{ Present=$false; Name=''; Driver=''; PowerMinW=$null; PowerMaxW=$null; PowerCurrentW=$null; TempC=$null; Util=$null; MemUsed=$null; MemTotal=$null }
    try {
        $q = & nvidia-smi --query-gpu=name,driver_version,power.min_limit,power.max_limit,power.draw,temperature.gpu,utilization.gpu,memory.used,memory.total --format=csv,noheader,nounits 2>$null
        if ($LASTEXITCODE -eq 0 -and $q) {
            $parts = $q.Split(',') | ForEach-Object { $_.Trim() }
            if ($parts.Count -ge 9) {
                $info.Present = $true
                $info.Name = $parts[0]; $info.Driver = $parts[1]
                $info.PowerMinW = [double]$parts[2]; $info.PowerMaxW = [double]$parts[3]; $info.PowerCurrentW = [double]$parts[4]
                $info.TempC = $parts[5]; $info.Util = $parts[6]; $info.MemUsed=$parts[7]; $info.MemTotal=$parts[8]
            }
        }
    } catch {}
    return [pscustomobject]$info
}

function Apply-NvidiaPowerLimit {
    param([int]$Watts)
    $nv = Get-NvidiaInfo
    if (-not $nv.Present) { [System.Windows.MessageBox]::Show('NVIDIA GPU не обнаружена или nvidia-smi недоступен.','NexusOptimizer','OK','Warning') | Out-Null; return }
    if ($Watts -lt [int]$nv.PowerMinW -or $Watts -gt [int]$nv.PowerMaxW) {
        [System.Windows.MessageBox]::Show("Лимит вне диапазона. Допустимо: $([int]$nv.PowerMinW)W - $([int]$nv.PowerMaxW)W",'NexusOptimizer','OK','Warning') | Out-Null; return
    }
    $cmd = "nvidia-smi -pl $Watts"
    if (-not (Confirm-Action -Title 'NVIDIA Power Limit' -Message "Применить лимит мощности GPU?`n`n$($nv.Name)`nНовый лимит: ${Watts}W`nДиапазон: $([int]$nv.PowerMinW)W-$([int]$nv.PowerMaxW)W`n`nКоманда:`n$cmd")) { return }
    $r = Invoke-NexusCommand -Command $cmd -Engine 'PowerShell'
    Add-HistoryRecord -Record ([ordered]@{timestamp=(Get-Date -Format 'o');tweakId='nvidia_power_limit_manual';name="NVIDIA Power Limit ${Watts}W";category='Overclock';action='apply';applyCommand=$cmd;rollbackCommand='nvidia-smi -pl <previous>';checkCommand='nvidia-smi -q -d POWER';result=$r.Output;exitCode=$r.ExitCode;rolledBack=$false})
    Write-Log "NVIDIA power limit set: $Watts W. $($r.Output)"
    [System.Windows.MessageBox]::Show($r.Output,'NexusOptimizer','OK','Information') | Out-Null
    Refresh-BackupsGrid
}

function Apply-Profile {
    param([string]$ProfileId)
    $profile = $Script:Profiles | Where-Object { $_.id -eq $ProfileId } | Select-Object -First 1
    if ($null -eq $profile) { return }
    $names = @()
    foreach ($tid in @($profile.tweaks)) { $t = Get-TweakById $tid; if ($t) { $names += "- $($t.name) [$($t.risk)]" } }
    $msg = "Применить профиль?`n`n$($profile.name)`n$($profile.description)`n`nТвиков: $($names.Count)`n`n$($names -join "`n")`n`nБудут созданы backup-записи для каждого твика."
    if (-not (Confirm-Action -Title 'NexusOptimizer - Apply Profile' -Message $msg)) { return }
    foreach ($tid in @($profile.tweaks)) {
        $t = Get-TweakById $tid
        if ($null -eq $t) { continue }
        try {
            $result = Invoke-NexusCommand -Command $t.apply -Engine 'PowerShell'
            New-BackupRecord -Tweak $t -ApplyResult $result
            Write-Log "PROFILE [$($profile.id)] applied $($t.id) exit=$($result.ExitCode)"
        } catch {
            Write-Log "PROFILE [$($profile.id)] error $($t.id): $($_.Exception.Message)" 'ERROR'
        }
    }
    Refresh-TweaksGrid
    Refresh-BackupsGrid
    [System.Windows.MessageBox]::Show("Профиль '$($profile.name)' применён. Проверь лог и резервные записи.", 'NexusOptimizer', 'OK', 'Information') | Out-Null
}

function Parse-FrameTimesFromCsv {
    param([string]$Path)
    $lines = Get-Content -Path $Path -Encoding UTF8
    $values = New-Object System.Collections.Generic.List[double]
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        # skip header-ish lines
        if ($line -match '^[a-zA-Z]') { 
            # try to find column with ms/frame time
            continue 
        }
        $parts = $line -split '[,;\t]'
        foreach ($p in $parts) {
            $s = $p.Trim().Replace('"','')
            $d = 0.0
            if ([double]::TryParse($s, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
                # Heuristic: frame times usually 1-100ms; FPS usually 20-500
                if ($d -gt 0 -and $d -lt 1000) { $values.Add($d); break }
            }
        }
    }
    return $values
}

function Analyze-FrameTimes {
    param([System.Collections.Generic.List[double]]$FrameTimesMs)
    if ($FrameTimesMs.Count -lt 10) { return $null }
    $sorted = @($FrameTimesMs | Sort-Object)
    $avgMs = ($FrameTimesMs | Measure-Object -Average).Average
    $fpsAvg = 1000.0 / $avgMs
    # 1% low = average FPS of worst 1% frame times (largest ms)
    $onePctCount = [math]::Max(1, [int][math]::Floor($FrameTimesMs.Count * 0.01))
    $point1PctCount = [math]::Max(1, [int][math]::Floor($FrameTimesMs.Count * 0.001))
    $worst1 = @($sorted | Sort-Object -Descending | Select-Object -First $onePctCount)
    $worst01 = @($sorted | Sort-Object -Descending | Select-Object -First $point1PctCount)
    $avgWorst1Ms = ($worst1 | Measure-Object -Average).Average
    $avgWorst01Ms = ($worst01 | Measure-Object -Average).Average
    $fps1Low = 1000.0 / $avgWorst1Ms
    $fps01Low = 1000.0 / $avgWorst01Ms
    $minMs = $sorted[0]
    $maxMs = $sorted[$sorted.Count-1]
    $p95 = $sorted[[int]([math]::Floor(($sorted.Count-1)*0.95))]
    $p99 = $sorted[[int]([math]::Floor(($sorted.Count-1)*0.99))]
    return [pscustomobject]@{
        Samples = $FrameTimesMs.Count
        AvgMs = [math]::Round($avgMs,3)
        AvgFps = [math]::Round($fpsAvg,2)
        Fps1Low = [math]::Round($fps1Low,2)
        Fps01Low = [math]::Round($fps01Low,2)
        MinMs = [math]::Round($minMs,3)
        MaxMs = [math]::Round($maxMs,3)
        P95Ms = [math]::Round($p95,3)
        P99Ms = [math]::Round($p99,3)
        MaxFps = [math]::Round((1000.0/$minMs),2)
        MinFps = [math]::Round((1000.0/$maxMs),2)
    }
}

function Draw-FrameChart {
    param([System.Collections.Generic.List[double]]$FrameTimesMs)
    $canvas = $script:Ui.FpsChartCanvas
    $canvas.Children.Clear()
    $w = [double]$canvas.ActualWidth; $h = [double]$canvas.ActualHeight
    if ($w -le 10 -or $h -le 10) { $w = 760; $h = 220 }
    $maxMs = [math]::Max(20, (($FrameTimesMs | Measure-Object -Maximum).Maximum * 1.1))
    $n = $FrameTimesMs.Count
    # grid
    foreach ($ms in @(8.3,16.7,33.3)) {
        if ($ms -gt $maxMs) { continue }
        $y = $h - (($ms/$maxMs)*($h-10)) - 5
        $line = New-Object System.Windows.Shapes.Line
        $line.X1=0;$line.X2=$w;$line.Y1=$y;$line.Y2=$y
        $line.Stroke = (Get-Brush '#2F2F2F')
        $line.StrokeThickness = 1
        $line.StrokeDashArray = [System.Windows.Media.DoubleCollection]::new()
        $line.StrokeDashArray.Add(4); $line.StrokeDashArray.Add(4)
        [void]$canvas.Children.Add($line)
        $lbl = New-Object System.Windows.Controls.TextBlock
        $lbl.Text = "{0:N1}ms" -f $ms
        $lbl.Foreground = '#B3B3B3'; $lbl.FontSize = 10
        [System.Windows.Controls.Canvas]::SetLeft($lbl, 4)
        [System.Windows.Controls.Canvas]::SetTop($lbl, ($y-12))
        [void]$canvas.Children.Add($lbl)
    }
    $poly = New-Object System.Windows.Shapes.Polyline
    $poly.Stroke = (Get-Brush '#FFFFFF')
    $poly.StrokeThickness = 1.4
    $step = [math]::Max(1, [int][math]::Floor($n / $w))
    for ($i=0; $i -lt $n; $i+=$step) {
        $x = ($w / [math]::Max(1,$n-1)) * $i
        $v = $FrameTimesMs[$i]
        $y = $h - (($v/$maxMs)*($h-10)) - 5
        [void]$poly.Points.Add((New-Object System.Windows.Point($x,$y)))
    }
    [void]$canvas.Children.Add($poly)
}
function Build-Ui {
$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="NexusOptimizer" Height="860" Width="1480" WindowStartupLocation="CenterScreen"
        Background="#00000000" Foreground="#F1F5F2" FontFamily="Segoe UI" WindowStyle="None" AllowsTransparency="True" ResizeMode="CanResizeWithGrip" MinWidth="980" MinHeight="650">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Background" Value="#101512"/>
      <Setter Property="Foreground" Value="#F2F5F3"/>
      <Setter Property="BorderBrush" Value="#294134"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="12,8"/>
      <Setter Property="Margin" Value="4"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button"><Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="16" Padding="{TemplateBinding Padding}"><ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border></ControlTemplate></Setter.Value></Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#123824"/>
          <Setter Property="BorderBrush" Value="#20CC78"/>
          <Setter Property="Foreground" Value="#FFFFFF"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True">
          <Setter Property="Background" Value="#20CC78"/>
          <Setter Property="Foreground" Value="#06130B"/>
        </Trigger>
        <Trigger Property="IsEnabled" Value="False">
          <Setter Property="Opacity" Value="0.4"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#101512"/>
      <Setter Property="Foreground" Value="#F1F5F2"/>
      <Setter Property="CaretBrush" Value="#F1F5F2"/>
      <Setter Property="BorderBrush" Value="#34443B"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Margin" Value="4"/>
      <Setter Property="Padding" Value="8,6"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="Bd" CornerRadius="12" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="Bd" Property="BorderBrush" Value="#20CC78"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="Slider">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Slider">
            <Track x:Name="PART_Track" VerticalAlignment="Center">
              <Track.DecreaseRepeatButton>
                <RepeatButton Command="{x:Static Slider.DecreaseLarge}" Height="6" Focusable="False">
                  <RepeatButton.Template>
                    <ControlTemplate TargetType="RepeatButton"><Border Background="#20CC78" CornerRadius="3"/></ControlTemplate>
                  </RepeatButton.Template>
                </RepeatButton>
              </Track.DecreaseRepeatButton>
              <Track.IncreaseRepeatButton>
                <RepeatButton Command="{x:Static Slider.IncreaseLarge}" Height="6" Focusable="False">
                  <RepeatButton.Template>
                    <ControlTemplate TargetType="RepeatButton"><Border Background="#25332A" CornerRadius="3"/></ControlTemplate>
                  </RepeatButton.Template>
                </RepeatButton>
              </Track.IncreaseRepeatButton>
              <Track.Thumb>
                <Thumb Width="18" Height="18">
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb"><Ellipse Fill="#FFFFFF" Stroke="#20CC78" StrokeThickness="3"/></ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ComboBoxItem"><Setter Property="Foreground" Value="#F0F0F0"/><Setter Property="Padding" Value="10,5"/><Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBoxItem"><Border x:Name="Bd" Background="#00000000" Padding="{TemplateBinding Padding}"><ContentPresenter/></Border><ControlTemplate.Triggers><Trigger Property="IsHighlighted" Value="True"><Setter TargetName="Bd" Property="Background" Value="#66309B62"/></Trigger><Trigger Property="IsSelected" Value="True"><Setter TargetName="Bd" Property="Background" Value="#443D9E65"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style><Style TargetType="ComboBox"><Setter Property="Margin" Value="4"/><Setter Property="Padding" Value="10,4,30,4"/><Setter Property="MinWidth" Value="140"/><Setter Property="Foreground" Value="#F0F0F0"/><Setter Property="FontSize" Value="13"/><Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBox"><Grid><ToggleButton x:Name="Tgl" Focusable="False" ClickMode="Press" IsChecked="{Binding Path=IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"><ToggleButton.Template><ControlTemplate TargetType="ToggleButton"><Border x:Name="Bd" CornerRadius="12" Background="#141A16" BorderBrush="#34443B" BorderThickness="1"><Grid><Path x:Name="Arrow" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0" Data="M 0,0 L 4,4 L 8,0" Stroke="#24CC7B" StrokeThickness="2"/></Grid></Border><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#20CC78"/></Trigger><Trigger Property="IsChecked" Value="True"><Setter TargetName="Bd" Property="Background" Value="#16221A"/></Trigger></ControlTemplate.Triggers></ControlTemplate></ToggleButton.Template></ToggleButton><ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}" ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}" Margin="{TemplateBinding Padding}" VerticalAlignment="Center" HorizontalAlignment="Left" TextElement.Foreground="{TemplateBinding Foreground}"/><Popup x:Name="PART_Popup" Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade"><Border Background="#F0101512" BorderBrush="#294134" BorderThickness="1" CornerRadius="10" MinWidth="{TemplateBinding ActualWidth}" MaxHeight="320" Margin="0,4,0,0"><ScrollViewer SnapsToDevicePixels="True"><StackPanel IsItemsHost="True" KeyboardNavigation.DirectionalNavigation="Contained"/></ScrollViewer></Border></Popup></Grid></ControlTemplate></Setter.Value></Setter></Style>
    <Style TargetType="ProgressBar"><Setter Property="Foreground" Value="#21CD7A"/><Setter Property="Background" Value="#17211B"/><Setter Property="BorderBrush" Value="#00000000"/><Setter Property="Height" Value="5"/></Style>
    <Style x:Key="NavBtn" TargetType="Button">
      <Setter Property="Background" Value="#00000000"/><Setter Property="Foreground" Value="#A9B8AF"/><Setter Property="BorderBrush" Value="#00000000"/>
       <Setter Property="BorderThickness" Value="1"/><Setter Property="Padding" Value="13,9"/><Setter Property="Margin" Value="0,0,0,3"/><Setter Property="MinHeight" Value="40"/>
       <Setter Property="HorizontalContentAlignment" Value="Left"/><Setter Property="FontSize" Value="14"/><Setter Property="FontWeight" Value="SemiBold"/> <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button"><Grid><Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="10" Padding="{TemplateBinding Padding}" Margin="0,0,0,0"><ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border><Border x:Name="ActiveMark" Width="3" HorizontalAlignment="Right" Background="#20CC78" CornerRadius="2" Margin="0,5,0,5" Visibility="Collapsed"/></Grid><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="ActiveMark" Property="Visibility" Value="Visible"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
  </Window.Resources>
    <Grid x:Name="RootGrid" Opacity="0" Margin="2" ClipToBounds="True">
      <Grid.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#070E0A" Offset="0"/><GradientStop Color="#0A120D" Offset="0.6"/><GradientStop Color="#060907" Offset="1"/></LinearGradientBrush></Grid.Background>
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
    <Image x:Name="BgImage" Grid.RowSpan="3" Stretch="UniformToFill" IsHitTestVisible="False"/>

    <Border x:Name="TopBar" Grid.Row="0" Margin="8,2,10,1" Padding="10,3" Background="#D0080C0A" BorderBrush="#1B2821" BorderThickness="1" CornerRadius="10">
      <Grid>
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center" Grid.Column="0">
          <Border Width="38" Height="38" CornerRadius="12" Background="#101713" BorderBrush="#294535" BorderThickness="1" Margin="0,0,10,0">
            <Grid>
              <Ellipse Width="27" Height="27" Stroke="#21D17D" StrokeThickness="1.5" Opacity="0.9"/>
              <TextBlock Text="N" Foreground="#21D17D" FontSize="18" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
          </Border>
          <StackPanel>
            <TextBlock x:Name="TitleText" FontSize="18" FontWeight="Black" Foreground="#FFFFFF"><Run Text="Nexus"/><Run Text="Optimizer" Foreground="#20CC78"/>
              <TextBlock.Effect><DropShadowEffect x:Name="TitleGlow" Color="#13B86B" BlurRadius="19" ShadowDepth="0" Opacity="0.72"/></TextBlock.Effect>
            </TextBlock>
            <TextBlock Text="PERFORMANCE SUITE" Foreground="#788780" Margin="2,1,0,0" FontSize="9"/>
          </StackPanel>
        </StackPanel>
        <Border Grid.Column="1" Margin="0,0,12,0" VerticalAlignment="Center" Background="#0E1511" BorderBrush="#26352C" BorderThickness="1" CornerRadius="8" Padding="8,4">
          <StackPanel Orientation="Horizontal"><TextBlock Text="◉" Foreground="#20CC78" Margin="0,0,7,0"/><TextBlock Text="NEXUSOPTIMIZER" Foreground="#AAB9B0" FontSize="10" FontWeight="Bold"/></StackPanel>
        </Border>
        <Border Grid.Column="2" Background="#00000000" CornerRadius="10" Padding="12,8" BorderBrush="#00000000" BorderThickness="1" Margin="0,0,8,0">
          <StackPanel>
            <TextBlock x:Name="AdminText" Text="Admin: ..." FontWeight="SemiBold" HorizontalAlignment="Right"/>
            <TextBlock x:Name="StatusText" Text="Ready" Foreground="#FFFFFF" HorizontalAlignment="Right" Margin="0,6,0,0"/>
          </StackPanel>
        </Border>
        <StackPanel Grid.Column="3" Orientation="Horizontal" VerticalAlignment="Top" Margin="0,1,0,0">
          <Button x:Name="WindowMinimize" Content="—" Width="34" Height="32" Padding="0" Margin="1" FontSize="16" FontWeight="Normal" Background="#111713" BorderBrush="#294134" ToolTip="Свернуть"/>
          <Button x:Name="WindowMaximize" Content="□" Width="34" Height="32" Padding="0" Margin="1" FontSize="13" FontWeight="Normal" Background="#111713" BorderBrush="#294134" ToolTip="На весь экран"/>
          <Button x:Name="WindowClose" Content="×" Width="34" Height="32" Padding="0" Margin="1" FontSize="18" FontWeight="Normal" Background="#111713" BorderBrush="#294134" ToolTip="Свернуть в трей"/>
        </StackPanel>
      </Grid>
    </Border>

    <Grid Grid.Row="1" Margin="8,0,10,7">
      <Grid.ColumnDefinitions><ColumnDefinition Width="222"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <Border Grid.Column="0" Background="#E0070A08" BorderBrush="#17231C" BorderThickness="1" CornerRadius="10" Padding="7" Margin="0,0,9,0">
        <Grid><Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
         <ScrollViewer VerticalScrollBarVisibility="Hidden" HorizontalScrollBarVisibility="Disabled"><StackPanel>
          <TextBlock Text="ГЛАВНОЕ" Foreground="#65736B" FontSize="9" Margin="9,5,0,5" FontWeight="Bold"/>
          <Button x:Name="NavMonitor" Style="{StaticResource NavBtn}" Content="⌂   Главная"/>
          <TextBlock Text="ОПТИМИЗАЦИЯ" Foreground="#65736B" FontSize="9" Margin="9,12,0,5" FontWeight="Bold"/>
          <Button x:Name="NavTweaks" Style="{StaticResource NavBtn}" Content="ϟ   Твики"/>
          <Button x:Name="NavProfiles" Style="{StaticResource NavBtn}" Content="▦   Профили"/>
          <Button x:Name="NavRust" Style="{StaticResource NavBtn}" Content="◉   Rust"/>
          <Button x:Name="NavColor" Style="{StaticResource NavBtn}" Content="◐   Цвет в играх"/>
          <Button x:Name="NavCrosshair" Style="{StaticResource NavBtn}" Content="⊙   Прицел"/>
          <TextBlock Text="ПРОЧЕЕ" Foreground="#65736B" FontSize="9" Margin="9,12,0,5" FontWeight="Bold"/>
          <Button x:Name="BtnRestorePoint" Style="{StaticResource NavBtn}" Content="↶   Восстановление"/>
          <Button x:Name="BtnRefresh" Style="{StaticResource NavBtn}" Content="↻   Обновить"/>
         </StackPanel></ScrollViewer>
         <Popup x:Name="AccountPopup" Placement="Top" PlacementTarget="{Binding ElementName=AccountButton}" StaysOpen="False" AllowsTransparency="True" PopupAnimation="Fade">
          <Border Background="#111713" BorderBrush="#28603E" BorderThickness="1" CornerRadius="12" Padding="7" MinWidth="194">
           <StackPanel>
            <TextBlock Text="АККАУНТ" Foreground="#708078" FontSize="9" FontWeight="Bold" Margin="9,4,0,7"/>
            <Button x:Name="AccountRename" Content="Изменить ник" HorizontalContentAlignment="Left" Background="Transparent" BorderBrush="Transparent"/>
            <Button x:Name="AccountAvatar" Content="Изменить аватар" HorizontalContentAlignment="Left" Background="Transparent" BorderBrush="Transparent"/>
            <Border Height="1" Background="#26352C" Margin="6,5"/>
            <Button x:Name="AccountLogout" Content="Выйти из аккаунта" HorizontalContentAlignment="Left" Foreground="#F18A80" Background="Transparent" BorderBrush="Transparent"/>
           </StackPanel>
          </Border>
         </Popup>
         <Button x:Name="AccountButton" Grid.Row="1" Background="#111512" BorderBrush="#27372D" Padding="8,7" Margin="1,8,1,1" HorizontalContentAlignment="Stretch">
          <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="34"/><ColumnDefinition Width="*"/><ColumnDefinition Width="18"/></Grid.ColumnDefinitions>
           <Border Width="29" Height="29" CornerRadius="15" Background="#19231D" BorderBrush="#31754C" BorderThickness="1" VerticalAlignment="Center">
            <Grid><Ellipse x:Name="AccountAvatarFallback" Width="20" Height="20" Stroke="#20CC78" StrokeThickness="1"/><Image x:Name="AccountAvatarImage" Width="27" Height="27" Stretch="UniformToFill" Visibility="Collapsed"/></Grid>
           </Border>
           <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="4,0,0,0"><TextBlock x:Name="AccountNameText" Text="user" Foreground="#F0F4F1" FontSize="12" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/><TextBlock x:Name="AccountLicenseText" Text="Лицензия: проверка" Foreground="#7F9186" FontSize="10" Margin="0,2,0,0"/></StackPanel>
           <TextBlock x:Name="AccountChevron" Grid.Column="2" Text="⌄" Foreground="#20CC78" FontSize="17" VerticalAlignment="Center" HorizontalAlignment="Center"/>
          </Grid>
         </Button>
         <Border Grid.Row="2" Background="#101512" BorderBrush="#202C25" BorderThickness="1" CornerRadius="8" Padding="8,6" Margin="1,5,1,1"><TextBlock Text="NEXUSOPTIMIZER  •  PRO" Foreground="#829188" FontSize="9" FontWeight="Bold"/></Border>
        </Grid>
      </Border>

      <Grid Grid.Column="1">
        <!-- MONITOR (Главная) -->
        <Grid x:Name="PageMonitor" Visibility="Visible">
          <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
          <Grid Grid.Row="0">
            <Grid.ColumnDefinitions><ColumnDefinition Width="2*"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
            <Border Grid.Column="0" Background="#B8101512" BorderBrush="#223B2D" BorderThickness="1" CornerRadius="18" Padding="26" Margin="6">
              <StackPanel>
                <TextBlock Text="Повышение FPS" Foreground="#D8E2DB" FontSize="22" FontWeight="SemiBold"/>
                <TextBlock Text="Быстрее. Плавнее. Стабильнее." Foreground="#77847C" FontSize="13" Margin="0,4,0,18"/>
                <TextBlock Text="✔  Оптимизация системы" Foreground="#D8E2DB" Margin="0,4,0,4"/>
                <TextBlock Text="✔  Твики для Rust" Foreground="#D8E2DB" Margin="0,4,0,4"/>
                <TextBlock Text="✔  Улучшение FPS" Foreground="#D8E2DB" Margin="0,4,0,4"/>
                <TextBlock Text="✔  Снижение лагов" Foreground="#D8E2DB" Margin="0,4,0,4"/>
              </StackPanel>
            </Border>
            <Border Grid.Column="1" Background="#B8101512" BorderBrush="#25332A" BorderThickness="1" CornerRadius="18" Padding="22" Margin="6">
              <StackPanel>
                <TextBlock Text="Информация" Foreground="#FFFFFF" FontSize="18" FontWeight="Bold" Margin="0,0,0,12"/>
                <TextBlock x:Name="SysOsText" Text="ОС:" Foreground="#A9B8AF" TextWrapping="Wrap" Margin="0,3,0,3"/>
                <TextBlock x:Name="SysCpuText" Text="CPU:" Foreground="#A9B8AF" TextWrapping="Wrap" Margin="0,3,0,3"/>
                <TextBlock x:Name="SysGpuText" Text="GPU:" Foreground="#A9B8AF" TextWrapping="Wrap" Margin="0,3,0,3"/>
                <TextBlock x:Name="SysRamText" Text="RAM:" Foreground="#A9B8AF" TextWrapping="Wrap" Margin="0,3,0,3"/>
                <TextBlock Text="❄ С Новым Годом! ❄" Foreground="#20CC78" FontFamily="Segoe Script" FontSize="28" FontWeight="Bold" Margin="0,22,0,0" HorizontalAlignment="Left"><TextBlock.RenderTransform><RotateTransform Angle="-5"/></TextBlock.RenderTransform><TextBlock.Effect><DropShadowEffect Color="#20CC78" BlurRadius="16" ShadowDepth="0" Opacity="0.95"/></TextBlock.Effect></TextBlock>
              </StackPanel>
            </Border>
          </Grid>
          <Button x:Name="BtnStartOptimize" Grid.Row="1" Content="Начать оптимизацию" FontSize="18" FontWeight="Bold" Padding="48,16" Margin="6,14,6,14" HorizontalAlignment="Center" BorderBrush="#20CC78" BorderThickness="2"><Button.Effect><DropShadowEffect Color="#20CC78" BlurRadius="28" ShadowDepth="0" Opacity="0.9"/></Button.Effect></Button>
          <UniformGrid Grid.Row="2" Columns="4">
            <Border Background="#B8101512" BorderBrush="#25332A" BorderThickness="1" CornerRadius="16" Padding="16" Margin="6"><StackPanel><TextBlock Text="FPS" Foreground="#77847C" FontSize="12" FontWeight="SemiBold"/><TextBlock x:Name="TileFpsText" Text="—" FontSize="24" FontWeight="Bold" Foreground="#FFFFFF" Margin="0,6,0,0"/></StackPanel></Border>
            <Border Background="#B8101512" BorderBrush="#25332A" BorderThickness="1" CornerRadius="16" Padding="16" Margin="6"><StackPanel><TextBlock Text="Процессор" Foreground="#77847C" FontSize="12" FontWeight="SemiBold"/><TextBlock x:Name="CpuText" Text="CPU: --" FontSize="22" FontWeight="Bold" Foreground="#FFFFFF" Margin="0,6,0,0"/><ProgressBar x:Name="CpuBar" Minimum="0" Maximum="100" Margin="0,10,0,0"/></StackPanel></Border>
            <Border Background="#B8101512" BorderBrush="#25332A" BorderThickness="1" CornerRadius="16" Padding="16" Margin="6"><StackPanel><TextBlock Text="Видеокарта" Foreground="#77847C" FontSize="12" FontWeight="SemiBold"/><TextBlock x:Name="GpuText" Text="GPU: --" FontSize="22" FontWeight="Bold" Foreground="#FFFFFF" Margin="0,6,0,0"/><ProgressBar x:Name="GpuBar" Minimum="0" Maximum="100" Margin="0,10,0,0"/></StackPanel></Border>
            <Border Background="#B8101512" BorderBrush="#25332A" BorderThickness="1" CornerRadius="16" Padding="16" Margin="6"><StackPanel><TextBlock Text="ОЗУ" Foreground="#77847C" FontSize="12" FontWeight="SemiBold"/><TextBlock x:Name="RamText" Text="RAM: --" FontSize="14" FontWeight="Bold" Foreground="#E2EBE5" Margin="0,6,0,0"/><ProgressBar x:Name="RamBar" Minimum="0" Maximum="100" Margin="0,10,0,0"/></StackPanel></Border>
          </UniformGrid>
          <StackPanel Grid.Row="2" Visibility="Collapsed">
            <TextBlock x:Name="SysDiskText" Text="Disks:"/>
            <ProgressBar x:Name="DiskBar" Minimum="0" Maximum="100"/>
            <TextBlock x:Name="DiskText" Text="Disk: --"/>
            <Border x:Name="ChartHost"><Canvas x:Name="ChartCanvas"/></Border>
            <Button x:Name="BtnApplyRustProfile"/>
            <Button x:Name="BtnOpenGraphics"/>
            <Button x:Name="BtnOpenPower"/>
          </StackPanel>
        </Grid>
        <!-- TWEAKS -->
        <Grid x:Name="PageTweaks" Visibility="Collapsed">
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
          <Border Grid.Row="0" Background="#00000000" BorderBrush="#00000000" BorderThickness="1" CornerRadius="14" Padding="10" Margin="0,0,0,10">
            <DockPanel>
              <TextBlock Text="Твики" Foreground="#FFFFFF" FontSize="24" FontWeight="Bold" VerticalAlignment="Center" Margin="6,0,16,0"/>
              <TextBlock Text="Поиск:" VerticalAlignment="Center" Margin="8,0,4,0" Foreground="#7C8A81"/>
              <TextBox x:Name="SearchBox" Width="260"/>
              <TextBlock Text="Категория:" VerticalAlignment="Center" Margin="10,0,4,0" Foreground="#7C8A81"/>
              <ComboBox x:Name="CategoryCombo" Width="200"/>
              <TextBlock x:Name="TweakCountText" Text="Tweaks: 0" VerticalAlignment="Center" Foreground="#FFFFFF" Margin="16,0,0,0"/>
            </DockPanel>
          </Border>
          <Border Grid.Row="1" Background="#00000000" BorderBrush="#00000000" BorderThickness="1" CornerRadius="14" Padding="8">
            <ScrollViewer VerticalScrollBarVisibility="Auto">
              <StackPanel x:Name="TweaksPanel"/>
            </ScrollViewer>
          </Border>
        </Grid>

        <!-- PROFILES -->
        <Grid x:Name="PageProfiles" Visibility="Collapsed">
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
          <Border Grid.Row="0" Background="#00000000" BorderBrush="#00000000" BorderThickness="1" CornerRadius="14" Padding="12" Margin="0,0,0,10">
            <StackPanel>
              <TextBlock Text="Профили" Foreground="#FFFFFF" FontSize="24" FontWeight="Bold"/>
              <TextBlock Text="Один клик — профиль применяется. Перед применением будет подтверждение." Foreground="#7C8A81" Margin="0,4,0,0"/>
            </StackPanel>
          </Border>
          <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto">
            <StackPanel x:Name="ProfilesPanel"/>
          </ScrollViewer>
        </Grid>

        <!-- RUST / FPS -->
        <Grid x:Name="PageRust" Visibility="Collapsed">
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
          <Border Grid.Column="0" Background="#00000000" BorderBrush="#00000000" BorderThickness="1" CornerRadius="14" Margin="0,0,8,0" Padding="14">
            <StackPanel>
              <TextBlock Text="Rust оптимизация" Foreground="#FFFFFF" FontSize="22" FontWeight="Bold"/>
              <TextBlock Text="Быстрые действия для Rust" Foreground="#7C8A81" Margin="0,4,0,12"/>
              <Button x:Name="BtnRustPriority" Content="High priority для Rust (если запущен)"/>
              <Button x:Name="BtnRustLaunch" Content="Показать Steam launch options"/>
              <Button x:Name="BtnRustVerify" Content="Открыть Steam Verify"/>
              <Button x:Name="BtnRustConfig" Content="Открыть client.cfg"/>
              <Button x:Name="BtnRustClean" Content="Очистить Rust логи/кэш (safe)"/>
              <Separator Margin="0,10,0,10" Background="#25332A"/>
              <TextBlock Text="Ручная команда (PowerShell/CMD)" Foreground="#FFFFFF" FontWeight="Bold" Margin="0,0,0,8"/>
              <ComboBox x:Name="ManualEngineCombo" Width="160" HorizontalAlignment="Left"/>
              <TextBox x:Name="ManualCommandBox" Height="70" TextWrapping="Wrap" AcceptsReturn="True" VerticalScrollBarVisibility="Auto" Text="powercfg /getactivescheme"/>
              <Button x:Name="BtnRunManual" Content="Выполнить команду (с подтверждением)"/>
              <TextBox x:Name="ManualOutputBox" Height="140" TextWrapping="Wrap" AcceptsReturn="True" VerticalScrollBarVisibility="Auto" IsReadOnly="True"/>
            </StackPanel>
          </Border>
          <Border Grid.Column="1" Background="#00000000" BorderBrush="#00000000" BorderThickness="1" CornerRadius="14" Margin="8,0,0,0" Padding="14">
            <StackPanel>
              <TextBlock Text="FPS / Frametime анализ" Foreground="#FFFFFF" FontSize="22" FontWeight="Bold"/>
              <StackPanel Orientation="Horizontal" Margin="0,10,0,10">
                <Button x:Name="BtnLoadCsv" Content="Загрузить CSV лог"/>
                <Button x:Name="BtnAnalyzeDemo" Content="Demo"/>
              </StackPanel>
              <WrapPanel>
                <TextBlock x:Name="FpsAvgText" Text="Avg FPS: -" Margin="6" FontSize="15" Foreground="#FFFFFF" FontWeight="Bold"/>
                <TextBlock x:Name="Fps1LowText" Text="1% Low: -" Margin="6" FontSize="15" Foreground="#FFFFFF" FontWeight="Bold"/>
                <TextBlock x:Name="Fps01LowText" Text="0.1% Low: -" Margin="6" FontSize="15" Foreground="#A9B8AF" FontWeight="Bold"/>
                <TextBlock x:Name="FrameP95Text" Text="P95: -" Margin="6" FontSize="15" Foreground="#A9B8AF"/>
                <TextBlock x:Name="FrameP99Text" Text="P99: -" Margin="6" FontSize="15" Foreground="#A9B8AF"/>
                <TextBlock x:Name="SamplesText" Text="Samples: -" Margin="6" FontSize="15" Foreground="#7C8A81"/>
              </WrapPanel>
              <Border Background="#00000000" BorderBrush="#00000000" BorderThickness="1" CornerRadius="10" Height="260" Margin="0,8,0,8"><Canvas x:Name="FpsChartCanvas"/></Border>
              <TextBlock x:Name="FpsAnalysisDetails" Text="Загрузите лог для анализа." Foreground="#7C8A81" TextWrapping="Wrap"/>
              <Separator Margin="0,10,0,10" Background="#25332A"/>
              <TextBlock Text="NVIDIA (безопасно)" Foreground="#FFFFFF" FontWeight="Bold"/>
              <TextBlock x:Name="NvStatusText" Text="NVIDIA: проверка..." Foreground="#A9B8AF" Margin="0,6,0,6" TextWrapping="Wrap"/>
              <StackPanel Orientation="Horizontal">
                <TextBox x:Name="NvPowerBox" Width="90" Text="0"/>
                <Button x:Name="BtnApplyNvPower" Content="Применить Power Limit"/>
                <Button x:Name="BtnNvRefresh" Content="Обновить"/>
              </StackPanel>
              <TextBlock x:Name="NvRangeText" Text="Диапазон: -" Foreground="#7C8A81" Margin="0,4,0,0"/>
            </StackPanel>
          </Border>
        </Grid>

        <!-- BACKUPS -->
        <Grid x:Name="PageColor" Visibility="Collapsed">
          <Border Background="#00000000" CornerRadius="14" Padding="14">
            <StackPanel>
              <TextBlock Text="Цветокоррекция" Foreground="#FFFFFF" FontSize="22" FontWeight="Bold"/>
              <TextBlock Text="Меняет цвета всего экрана, пока программа открыта" Foreground="#7C8A81" Margin="0,4,0,14"/>
              <WrapPanel>
                <Button x:Name="BtnColorMild" Content="Умеренный" Margin="0,0,8,8"/>
                <Button x:Name="BtnColorSat" Content="Насыщенный" Margin="0,0,8,8"/>
                <Button x:Name="BtnColorIntense" Content="Интенсивный" Margin="0,0,8,8"/>
                <Button x:Name="BtnColorMax" Content="Максимальный" Margin="0,0,8,8"/>
                <Button x:Name="BtnColorCustom" Content="Свой профиль" Margin="0,0,8,8"/>
              </WrapPanel>
              <Grid Margin="0,14,0,0">
                <Grid.ColumnDefinitions><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="70"/></Grid.ColumnDefinitions>
                <TextBlock Text="Насыщенность" Foreground="#D8E2DB" VerticalAlignment="Center"/>
                <Slider x:Name="SatSlider" Grid.Column="1" Minimum="0" Maximum="200" Value="100" VerticalAlignment="Center"/>
                <TextBlock x:Name="SatText" Grid.Column="2" Foreground="#D8E2DB" VerticalAlignment="Center" HorizontalAlignment="Right"/>
              </Grid>
              <Grid Margin="0,14,0,0">
                <Grid.ColumnDefinitions><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="70"/></Grid.ColumnDefinitions>
                <TextBlock Text="Контраст" Foreground="#D8E2DB" VerticalAlignment="Center"/>
                <Slider x:Name="ContrastSlider" Grid.Column="1" Minimum="0" Maximum="200" Value="100" VerticalAlignment="Center"/>
                <TextBlock x:Name="ContrastText" Grid.Column="2" Foreground="#D8E2DB" VerticalAlignment="Center" HorizontalAlignment="Right"/>
              </Grid>
              <Grid Margin="0,14,0,0">
                <Grid.ColumnDefinitions><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="70"/></Grid.ColumnDefinitions>
                <TextBlock Text="Яркость" Foreground="#D8E2DB" VerticalAlignment="Center"/>
                <Slider x:Name="BrightSlider" Grid.Column="1" Minimum="-100" Maximum="100" Value="0" VerticalAlignment="Center"/>
                <TextBlock x:Name="BrightText" Grid.Column="2" Foreground="#D8E2DB" VerticalAlignment="Center" HorizontalAlignment="Right"/>
              </Grid>
              <Button x:Name="BtnColorReset" Content="Сбросить" Margin="0,18,0,0" HorizontalAlignment="Left"/>
            </StackPanel>
          </Border>
        </Grid>
        <Grid x:Name="PageCrosshair" Visibility="Collapsed">
          <Border Background="#00000000" CornerRadius="14" Padding="14">
            <StackPanel>
              <TextBlock Text="Прицелы" Foreground="#FFFFFF" FontSize="22" FontWeight="Bold"/>
              <TextBlock Text="Прицел показывается поверх экрана. В Rust включите режим «Без рамки» (borderless): в полноэкранном режиме прицел не виден." Foreground="#7C8A81" TextWrapping="Wrap" Margin="0,4,0,14"/>
              <TextBlock Text="Тип" Foreground="#D8E2DB"/>
              <WrapPanel Margin="0,6,0,12">
                <Button x:Name="BtnXhCross" Margin="0,0,8,8" Padding="6"/>
                <Button x:Name="BtnXhDot" Margin="0,0,8,8" Padding="6"/>
                <Button x:Name="BtnXhCircle" Margin="0,0,8,8" Padding="6"/>
                <Button x:Name="BtnXhBoth" Margin="0,0,8,8" Padding="6"/>
              </WrapPanel>
              <TextBlock Text="Цвет" Foreground="#D8E2DB"/>
              <WrapPanel Margin="0,6,0,12">
                <Button x:Name="BtnXhRed" Content="Красный" Margin="0,0,8,8"/>
                <Button x:Name="BtnXhWhite" Content="Белый" Margin="0,0,8,8"/>
                <Button x:Name="BtnXhGreen" Content="Зелёный" Margin="0,0,8,8"/>
                <Button x:Name="BtnXhCyan" Content="Голубой" Margin="0,0,8,8"/>
              </WrapPanel>
              <Grid Margin="0,8,0,0">
                <Grid.ColumnDefinitions><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="70"/></Grid.ColumnDefinitions>
                <TextBlock Text="Размер" Foreground="#D8E2DB" VerticalAlignment="Center"/>
                <Slider x:Name="XhSizeSlider" Grid.Column="1" Minimum="2" Maximum="40" Value="12" VerticalAlignment="Center"/>
                <TextBlock x:Name="XhSizeText" Grid.Column="2" Foreground="#D8E2DB" VerticalAlignment="Center" HorizontalAlignment="Right"/>
              </Grid>
              <Grid Margin="0,14,0,0">
                <Grid.ColumnDefinitions><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="70"/></Grid.ColumnDefinitions>
                <TextBlock Text="Зазор от центра" Foreground="#D8E2DB" VerticalAlignment="Center"/>
                <Slider x:Name="XhGapSlider" Grid.Column="1" Minimum="0" Maximum="20" Value="4" VerticalAlignment="Center"/>
                <TextBlock x:Name="XhGapText" Grid.Column="2" Foreground="#D8E2DB" VerticalAlignment="Center" HorizontalAlignment="Right"/>
              </Grid>
              <Grid Margin="0,14,0,0">
                <Grid.ColumnDefinitions><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="70"/></Grid.ColumnDefinitions>
                <TextBlock Text="Толщина" Foreground="#D8E2DB" VerticalAlignment="Center"/>
                <Slider x:Name="XhThickSlider" Grid.Column="1" Minimum="1" Maximum="6" Value="2" VerticalAlignment="Center"/>
                <TextBlock x:Name="XhThickText" Grid.Column="2" Foreground="#D8E2DB" VerticalAlignment="Center" HorizontalAlignment="Right"/>
              </Grid>
              <Button x:Name="BtnXhToggle" Content="Включить прицел" Margin="0,18,0,0" HorizontalAlignment="Left"/>
            </StackPanel>
          </Border>
        </Grid>
      </Grid>
    </Grid>

    <Border Grid.Row="2" Margin="10,0,12,8" Padding="7" Background="#A80A0E0B" BorderBrush="#202C25" BorderThickness="1" CornerRadius="9">
      <DockPanel>
        <TextBlock Text="NexusOptimizer  •  Performance Suite" Foreground="#7E9085" FontSize="11"/>
        <TextBlock x:Name="ClockText" DockPanel.Dock="Right" Foreground="#FFFFFF" HorizontalAlignment="Right"/>
      </DockPanel>
    </Border>
    <Canvas x:Name="SnowCanvas" Grid.RowSpan="3" IsHitTestVisible="False"/>
  </Grid>
</Window>
"@
    return $xaml
}
function Show-CommandPreview {
    $t = Get-SelectedTweak
    if ($null -eq $t) { [System.Windows.MessageBox]::Show('Выберите твик.','NexusOptimizer','OK','Information') | Out-Null; return }
    $msg = "ID: $($t.id)`nName: $($t.name)`nCategory: $($t.category)`nRisk: $($t.risk)`nType: $($t.type)`n`nAPPLY:`n$($t.apply)`n`nROLLBACK:`n$($t.rollback)`n`nCHECK:`n$($t.check)"
    [System.Windows.MessageBox]::Show($msg, 'NexusOptimizer - Command Preview', 'OK', 'Information') | Out-Null
}

function Export-TweaksCsv {
    $path = Join-Path $Script:AppRoot 'tweaks_export.csv'
    $rows = $Script:Tweaks | Select-Object id,category,name,risk,type,description,apply,rollback
    $rows | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    [System.Windows.MessageBox]::Show("Экспортировано: $path",'NexusOptimizer','OK','Information') | Out-Null
}

function Load-FpsCsvDialog {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'CSV/LOG files (*.csv;*.txt;*.log)|*.csv;*.txt;*.log|All files (*.*)|*.*'
    $dlg.Title = 'Выберите лог frametime/FPS'
    if ($dlg.ShowDialog() -ne $true) { return }
    try {
        $values = Parse-FrameTimesFromCsv -Path $dlg.FileName
        if ($values.Count -lt 10) {
            [System.Windows.MessageBox]::Show('Не удалось распознать достаточно значений frametime/FPS. Нужен CSV с числовыми значениями.', 'NexusOptimizer', 'OK', 'Warning') | Out-Null
            return
        }
        # if values look like FPS (>120 common) convert to ms where needed by heuristic
        $avg = ($values | Measure-Object -Average).Average
        $frameTimes = New-Object System.Collections.Generic.List[double]
        if ($avg -gt 100) {
            # likely FPS values
            foreach ($v in $values) { if ($v -gt 0) { $frameTimes.Add(1000.0 / $v) } }
            $script:Ui.FpsAnalysisDetails.Text = "Обнаружены значения похожие на FPS (avg=$([math]::Round($avg,2))). Конвертировано в frametime ms для анализа."
        } else {
            foreach ($v in $values) { if ($v -gt 0 -and $v -lt 1000) { $frameTimes.Add($v) } }
            $script:Ui.FpsAnalysisDetails.Text = "Обнаружены значения frametime (ms)."
        }
        $script:CurrentFrameTimes = $frameTimes
        $r = Analyze-FrameTimes -FrameTimesMs $frameTimes
        if ($null -eq $r) { return }
        $script:Ui.FpsAvgText.Text = "Avg FPS: $($r.AvgFps)"
        $script:Ui.Fps1LowText.Text = "1% Low: $($r.Fps1Low)"
        $script:Ui.Fps01LowText.Text = "0.1% Low: $($r.Fps01Low)"
        $script:Ui.FrameP95Text.Text = "P95 Frametime: $($r.P95Ms) ms"
        $script:Ui.FrameP99Text.Text = "P99 Frametime: $($r.P99Ms) ms"
        $script:Ui.SamplesText.Text = "Samples: $($r.Samples)"
        $script:Ui.FpsAnalysisDetails.Text += " Avg frametime: $($r.AvgMs) ms | Min/Max FPS: $($r.MaxFps)/$($r.MinFps) | P95/P99: $($r.P95Ms)/$($r.P99Ms) ms."
        Draw-FrameChart -FrameTimesMs $frameTimes
        Write-Log "FPS analysis loaded: $($dlg.FileName) samples=$($r.Samples) avgFps=$($r.AvgFps) 1%low=$($r.Fps1Low)"
    } catch {
        [System.Windows.MessageBox]::Show("Ошибка анализа: $($_.Exception.Message)", 'NexusOptimizer', 'OK', 'Error') | Out-Null
    }
}

function Load-DemoFrameTimes {
    $rnd = New-Object System.Random
    $list = New-Object System.Collections.Generic.List[double]
    for ($i=0; $i -lt 1200; $i++) {
        $base = 9.5 + ($rnd.NextDouble() * 4.0)
        if ($i % 120 -eq 0) { $base += 18 + ($rnd.NextDouble()*20) }
        if ($i % 300 -eq 0) { $base += 30 + ($rnd.NextDouble()*20) }
        $list.Add([math]::Round($base,3))
    }
    $script:CurrentFrameTimes = $list
    $r = Analyze-FrameTimes -FrameTimesMs $list
    $script:Ui.FpsAvgText.Text = "Avg FPS: $($r.AvgFps)"
    $script:Ui.Fps1LowText.Text = "1% Low: $($r.Fps1Low)"
    $script:Ui.Fps01LowText.Text = "0.1% Low: $($r.Fps01Low)"
    $script:Ui.FrameP95Text.Text = "P95 Frametime: $($r.P95Ms) ms"
    $script:Ui.FrameP99Text.Text = "P99 Frametime: $($r.P99Ms) ms"
    $script:Ui.SamplesText.Text = "Samples: $($r.Samples)"
    $script:Ui.FpsAnalysisDetails.Text = "Demo: синтетический лог с редкими просадками кадров."
    Draw-FrameChart -FrameTimesMs $list
}


function Invoke-ConfirmedQuick {
    param([string]$Name,[string]$Command)
    if (-not (Confirm-Action -Title 'NexusOptimizer' -Message "Выполнить действие?`n`n$Name`n`n$Command")) { return }
    $r = Invoke-NexusCommand -Command $Command -Engine 'PowerShell'
    Add-HistoryRecord -Record ([ordered]@{timestamp=(Get-Date -Format 'o');tweakId='quick_action';name=$Name;category='Quick';action='apply';applyCommand=$Command;rollbackCommand='';checkCommand='';result=$r.Output;exitCode=$r.ExitCode;rolledBack=$false})
    Write-Log "Quick action: $Name => $($r.Output)"
    [System.Windows.MessageBox]::Show($r.Output,'NexusOptimizer','OK','Information') | Out-Null
    Refresh-BackupsGrid
}

function Refresh-NvidiaUi {
    $nv = Get-NvidiaInfo
    if ($nv.Present) {
        $script:Ui.NvStatusText.Text = "NVIDIA: $($nv.Name) | Driver: $($nv.Driver) | Temp: $($nv.TempC)C | Util: $($nv.Util)% | Power: $($nv.PowerCurrentW)W | VRAM: $($nv.MemUsed)/$($nv.MemTotal) MB"
        $script:Ui.NvRangeText.Text = "Диапазон: $([int]$nv.PowerMinW)W - $([int]$nv.PowerMaxW)W (текущий: $([int]$nv.PowerCurrentW)W)"
        if ($script:Ui.NvPowerBox.Text -eq '0') { $script:Ui.NvPowerBox.Text = [string][int]$nv.PowerCurrentW }
    } else {
        $script:Ui.NvStatusText.Text = 'NVIDIA: не обнаружена или nvidia-smi недоступен. Power limit недоступен.'
        $script:Ui.NvRangeText.Text = 'Диапазон: недоступен'
        $script:Ui.BtnApplyNvPower.IsEnabled = $false
        $script:Ui.NvPowerBox.IsEnabled = $false
    }
}

$script:FlakeBrush = $null
$script:WindTime = 0.0

function Get-FlakeBrush {
    if ($null -eq $script:FlakeBrush) {
        $rg = New-Object System.Windows.Media.RadialGradientBrush
        $rg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(255,255,255,255)), 0.0))
        $rg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(170,235,245,255)), 0.45))
        $rg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(0,235,245,255)), 1.0))
        $rg.Freeze()
        $script:FlakeBrush = $rg
    }
    return $script:FlakeBrush
}

function Get-FlakeGeometry {
    if ($null -eq $script:FlakeGeometry) {
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $s = ''
        for ($k = 0; $k -lt 6; $k++) {
            $a = $k * [math]::PI / 3
            $ex = 5 * [math]::Cos($a); $ey = 5 * [math]::Sin($a)
            $s += ('M 0,0 L {0},{1} ' -f $ex.ToString('0.###',$inv), $ey.ToString('0.###',$inv))
            $bx = 0.55 * $ex; $by = 0.55 * $ey
            foreach ($d in @(0.8, -0.8)) {
                $ba = $a + $d
                $tx = $bx + 2.0 * [math]::Cos($ba); $ty = $by + 2.0 * [math]::Sin($ba)
                $s += ('M {0},{1} L {2},{3} ' -f $bx.ToString('0.###',$inv), $by.ToString('0.###',$inv), $tx.ToString('0.###',$inv), $ty.ToString('0.###',$inv))
            }
        }
        $script:FlakeGeometry = [System.Windows.Media.Geometry]::Parse($s)
        $script:FlakeGeometry.Freeze()
    }
    return $script:FlakeGeometry
}

function New-Flake([double]$x, [double]$y, [int]$ttl) {
    $depth = $script:SnowRand.NextDouble()
    $size = 6 + 9 * $depth * $depth
    $p = New-Object System.Windows.Shapes.Path
    $p.Data = (Get-FlakeGeometry)
    $p.Stretch = 'Uniform'
    $p.Width = $size; $p.Height = $size
    $p.Stroke = (Get-Brush '#FFFFFF')
    $p.StrokeThickness = 0.7
    $p.Opacity = 0.35 + 0.6 * $depth
    $p.IsHitTestVisible = $false
    $p.RenderTransformOrigin = (New-Object System.Windows.Point 0.5,0.5)
    $tg = New-Object System.Windows.Media.TransformGroup
    $rot = New-Object System.Windows.Media.RotateTransform
    $tr = New-Object System.Windows.Media.TranslateTransform
    $tr.X = $x; $tr.Y = $y
    [void]$tg.Children.Add($rot); [void]$tg.Children.Add($tr)
    $p.RenderTransform = $tg
    [void]$script:Ui.SnowCanvas.Children.Add($p)
    [pscustomobject]@{ shape = $p; tf = $tr; rot = $rot; spin = ($script:SnowRand.NextDouble() - 0.5) * (1.5 + 2 * $depth); x = $x; y = $y; size = $size; depth = $depth; vy = 0.6 + 1.8 * $depth; swayAmp = 0.25 + 0.7 * (1 - $depth); phase = $script:SnowRand.NextDouble() * 6.28; ttl = $ttl }
}
function Start-Snow {
    if (-not $Script:SnowEnabled) { return }
    $w = [double]$script:Ui.RootGrid.ActualWidth; $h = [double]$script:Ui.RootGrid.ActualHeight
    if ($w -le 0 -or $h -le 0) { $w = 1480; $h = 860 }
    for ($i = 0; $i -lt 60; $i++) {
        [void]$script:Flakes.Add((New-Flake ($script:SnowRand.NextDouble() * $w) ($script:SnowRand.NextDouble() * $h) 0))
    }
    $script:SnowTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:SnowTimer.Interval = [TimeSpan]::FromMilliseconds(33)
    $script:SnowTimer.Add_Tick({ Step-Snow })
    $script:SnowTimer.Start()
}

function Step-Snow {
    if ($null -ne $script:Window -and $script:Window.WindowState -eq 'Minimized') { return }
    $w = [double]$script:Ui.RootGrid.ActualWidth; $h = [double]$script:Ui.RootGrid.ActualHeight
    if ($w -le 0 -or $h -le 0) { return }
    $script:WindTime += 0.02
    $gust = [math]::Sin($script:WindTime * 0.31) * 0.45 + [math]::Sin($script:WindTime * 0.87) * 0.18
    $dead = New-Object System.Collections.ArrayList
    foreach ($f in $script:Flakes) {
        $f.phase += 0.025 + 0.015 * $f.depth
        $f.y += $f.vy
        $f.x += $gust * (0.4 + 0.8 * $f.depth) + [math]::Sin($f.phase) * $f.swayAmp * 0.5
        if ($f.ttl -gt 0) { $f.ttl--; if ($f.ttl -le 0) { [void]$dead.Add($f); continue } }
        if ($f.y -gt $h + 10) {
            if ($f.ttl -gt 0) { [void]$dead.Add($f); continue }
            $f.y = -$f.size; $f.x = $script:SnowRand.NextDouble() * $w
        }
        if ($f.x -gt $w + 10) { $f.x = -10 } elseif ($f.x -lt -10) { $f.x = $w + 10 }
        $f.rot.Angle += $f.spin; $f.tf.X = $f.x; $f.tf.Y = $f.y
    }
    foreach ($f in $dead) { [void]$script:Ui.SnowCanvas.Children.Remove($f.shape); [void]$script:Flakes.Remove($f) }
    $script:SnowTick++
}
function Get-CapBrush {
    if ($null -eq $script:CapBrush) {
        $lg = New-Object System.Windows.Media.LinearGradientBrush
        $lg.StartPoint = New-Object System.Windows.Point 0,0
        $lg.EndPoint = New-Object System.Windows.Point 0,1
        $lg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromRgb(255,255,255)), 0.0))
        $lg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromRgb(214,228,242)), 1.0))
        $lg.Freeze()
        $script:CapBrush = $lg
    }
    return $script:CapBrush
}
function Get-CapGeometry([double]$W, [double]$H) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $n = [math]::Max(3, [int][math]::Floor($W / 90))
    $step = $W / $n
    $d = $step / 2
    $xs = @(); $ys = @()
    for ($i = 0; $i -le $n; $i++) {
        $t = $i / $n
        $h = $H * (0.5 + 0.35 * [math]::Sin([math]::PI * $t) + 0.06 * [math]::Sin($i * 1.7))
        $h = [math]::Min($H, [math]::Max(0.6, $h))
        $xs += ($i * $step); $ys += ($H - $h)
    }
    $fmt = { param($v) $v.ToString('0.##', $inv) }
    $s = 'M 0,{0} ' -f (& $fmt $ys[0])
    for ($i = 0; $i -lt $n; $i++) {
        $s += ('C {0},{1} {2},{3} {4},{5} ' -f (& $fmt ($xs[$i] + $d)), (& $fmt $ys[$i]), (& $fmt ($xs[$i+1] - $d)), (& $fmt $ys[$i+1]), (& $fmt $xs[$i+1]), (& $fmt $ys[$i+1]))
    }
    $bottom = $H + 1.5
    $s += ('L {0},{1} ' -f (& $fmt $W), (& $fmt $bottom))
    foreach ($f in @(0.72, 0.3)) {
        $xd = $W * $f
        $s += ('L {0},{1} Q {2},{3} {4},{1} ' -f (& $fmt ($xd + 2)), (& $fmt $bottom), (& $fmt $xd), (& $fmt ($bottom + 2.5)), (& $fmt ($xd - 2)))
    }
    $s += ('L 0,{0} Z' -f (& $fmt $bottom))
    return [System.Windows.Media.Geometry]::Parse($s)
}
function Update-SnowCaps {
    foreach ($n in @('BtnStartOptimize','BtnRestorePoint','BtnRefresh','NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair','BtnApplyRustProfile','BtnOpenGraphics','BtnOpenPower')) {
        if (-not $script:Ui.ContainsKey($n)) { continue }
        $b = $script:Ui[$n]
        if ($n -like 'Nav*') { continue }
        if ($b.ActualWidth -le 0 -or -not $b.IsVisible) {
            if ($script:CapShapes.ContainsKey($n)) { $script:CapShapes[$n].Visibility = 'Collapsed' }
            continue
        }
        $level = [double]$script:SnowLevels[$n] + 0.0067
        if ($level -gt 1) { $level = 1 }
        $script:SnowLevels[$n] = $level
        if (-not $script:CapShapes.ContainsKey($n)) {
            $cap = New-Object System.Windows.Shapes.Path
            $cap.Fill = (Get-CapBrush)
            $cap.Opacity = 1; $cap.IsHitTestVisible = $false
            [void]$script:Ui.SnowCanvas.Children.Add($cap)
            $script:CapShapes[$n] = $cap
        }
        $H = 15 * $level
        $W = [math]::Max(4, $b.ActualWidth - 14)
        $pt = $b.TransformToAncestor($script:Ui.RootGrid).Transform((New-Object System.Windows.Point 0,0))
        $cap = $script:CapShapes[$n]
        $cap.Data = (Get-CapGeometry $W $H)
        [System.Windows.Controls.Canvas]::SetLeft($cap, $pt.X + 7)
        [System.Windows.Controls.Canvas]::SetTop($cap, $pt.Y - $H)
        $cap.Visibility = if ($H -ge 1.5) { 'Visible' } else { 'Collapsed' }
    }
}
function Clear-SnowCaps([string[]]$Only = $null) {
    foreach ($n in @($script:CapShapes.Keys)) {
        if ($null -ne $Only -and $Only -notcontains $n) { continue }
        $cap = $script:CapShapes[$n]
        if ($cap.Visibility -ne 'Visible') { continue }
        $b = $script:Ui[$n]
        $pt = $b.TransformToAncestor($script:Ui.RootGrid).Transform((New-Object System.Windows.Point 0,0))
        if ($script:Flakes.Count -lt 220) {
            for ($i = 0; $i -lt 14; $i++) {
                $f = New-Flake ($pt.X + $script:SnowRand.NextDouble() * [math]::Max(1,$b.ActualWidth)) $pt.Y 260
                $f.vy = 1.8 + $script:SnowRand.NextDouble() * 2.2
                [void]$script:Flakes.Add($f)
            }
        }
        $cap.Visibility = 'Collapsed'
        $script:SnowLevels[$n] = 0
    }
}
function Register-WindowMove {
    if ($null -eq $script:Window) { return }
    $x = [double]$script:Window.Left
    if ($null -eq $script:LastWinX) { $script:LastWinX = $x; return }
    $dx = $x - $script:LastWinX
    $script:LastWinX = $x
    if ([math]::Abs($dx) -lt 0.5) { return }
    if (((Get-Date) - $script:ShakeStart).TotalMilliseconds -gt 1200) { $script:ShakeReversals = 0; $script:ShakeDist = 0.0; $script:ShakeStart = Get-Date }
    $sign = [math]::Sign($dx)
    if ($script:ShakeLastSign -ne 0 -and $sign -ne $script:ShakeLastSign) { $script:ShakeReversals++ }
    $script:ShakeLastSign = $sign
    $script:ShakeDist += [math]::Abs($dx)
    if ($script:ShakeReversals -ge 4 -and $script:ShakeDist -ge 120) {
        Clear-SnowCaps
        $script:ShakeReversals = 0; $script:ShakeDist = 0.0; $script:ShakeStart = Get-Date
    }
}
function Show-Page([string]$Name) {
    foreach ($p in @('PageMonitor','PageTweaks','PageProfiles','PageRust','PageColor','PageCrosshair')) {
        $script:Ui[$p].Visibility = if ($p -eq $Name) { 'Visible' } else { 'Collapsed' }
    }
    foreach ($b in @('NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair')) {
        $script:Ui[$b].Background = '#00000000'
        $script:Ui[$b].BorderBrush = '#00000000'
        $script:Ui[$b].Foreground = '#A9B8AF'
    }
    $map = @{PageMonitor='NavMonitor'; PageTweaks='NavTweaks'; PageProfiles='NavProfiles'; PageRust='NavRust'; PageColor='NavColor'; PageCrosshair='NavCrosshair'}
    $btn = $map[$Name]
    if ($btn) { $script:Ui[$btn].Background = '#14251B'; $script:Ui[$btn].BorderBrush = '#00000000'; $script:Ui[$btn].Foreground = '#FFFFFF' }
    if ($btn -and $script:CapShapes.ContainsKey($btn)) { Clear-SnowCaps -Only @($btn) }
    foreach ($n in @($script:CapShapes.Keys)) {
        if (-not $script:Ui[$n].IsVisible) { $script:CapShapes[$n].Visibility = 'Collapsed' }
    }
}

$Script:AppVersion = '1.0.14'
$Script:UpdateConfigPath = Join-Path $Script:AppRoot 'updater.json'

function Get-UpdaterConfig {
    $default = [ordered]@{
        enabled = $true
        updateUrl = ''   # URL или локальный путь к update.json / папке обновления
        channel = 'stable'
    }
    try {
        if (Test-Path $Script:UpdateConfigPath) {
            $cfg = Get-Content $Script:UpdateConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in @($default.Keys)) { if ($null -ne $cfg.$k) { $default[$k] = $cfg.$k } }
        } else {
            [pscustomobject]$default | ConvertTo-Json -Depth 5 | Set-Content -Path $Script:UpdateConfigPath -Encoding UTF8
        }
    } catch {}
    return [pscustomobject]$default
}

function Get-VersionValue([string]$v) {
    try { return [version]($v.Trim()) } catch { return [version]'0.0.0' }
}

function Read-UpdateManifest([string]$source) {
    if ([string]::IsNullOrWhiteSpace($source)) { return $null }
    # local file
    if (Test-Path $source) {
        $item = Get-Item $source
        if ($item.PSIsContainer) { $source = Join-Path $item.FullName 'update.json' }
        if (-not (Test-Path $source)) { return $null }
        $manifest = Get-Content $source -Raw -Encoding UTF8 | ConvertFrom-Json
        $base = Split-Path -Parent $source
        return @{ Manifest=$manifest; Base=$base; IsRemote=$false }
    }
    # remote url
    $manifest = Invoke-RestMethod -Uri $source -UseBasicParsing -TimeoutSec 10
    $base = $source
    if ($base -match '/update\.json(\?.*)?$') { $base = $base -replace '/update\.json(\?.*)?$','' }
    else { $base = Split-Path -Parent $source }
    return @{ Manifest=$manifest; Base=$base; IsRemote=$true }
}

function Get-UpdateFilePath([string]$name, [string]$base, [bool]$isRemote, [string]$stage) {
    $out = Join-Path $stage $name
    $outDir = Split-Path -Parent $out
    if ($outDir -and -not (Test-Path $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
    if ($isRemote) {
        $url = ($base.TrimEnd('/') + '/' + $name.TrimStart('/'))
        Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 30 -OutFile $out
    } else {
        $path = Join-Path $base $name
        Copy-Item -LiteralPath $path -Destination $out -Force
    }
    return $out
}

function Get-Sha256Hex([byte[]]$bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '' } finally { $sha.Dispose() }
}

function Show-NexusInfo {
    param([string]$Title, [string]$Message)
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="NexusOptimizer" Width="460" SizeToContent="Height" WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize" WindowStartupLocation="CenterScreen" Topmost="True">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Background" Value="#A0101010"/>
      <Setter Property="BorderBrush" Value="#20CC78"/>
      <Setter Property="FontWeight" Value="Bold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" CornerRadius="16" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#6620CC78"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Border x:Name="Root" CornerRadius="18" BorderBrush="#20CC78" BorderThickness="1" Padding="26">
    <Border.Background>
      <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
        <GradientStop Color="#14251A" Offset="0"/>
        <GradientStop Color="#101713" Offset="0.55"/>
        <GradientStop Color="#090B0A" Offset="1"/>
      </LinearGradientBrush>
    </Border.Background>
    <Border.Effect>
      <DropShadowEffect Color="#20CC78" BlurRadius="30" ShadowDepth="0" Opacity="0.45"/>
    </Border.Effect>
    <StackPanel>
      <TextBlock x:Name="Ttl" Foreground="#20CC78" FontSize="12" FontWeight="Bold"/>
      <TextBlock x:Name="Msg" Foreground="#F0F0F0" FontSize="15" TextWrapping="Wrap" Margin="0,10,0,0"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,22,0,0">
        <Button x:Name="BtnOk" Content="ОК" Width="140" Height="38" Background="#D9188750"/>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
'@
    $win = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $win.FindName('Ttl').Text = $Title.ToUpper()
    $win.FindName('Msg').Text = $Message
    $win.FindName('Root').Add_MouseLeftButtonDown({ $win.DragMove() })
    $win.FindName('BtnOk').Add_Click({ $win.Close() })
    $win.Add_KeyDown({ if ($_.Key -eq 'Escape' -or $_.Key -eq 'Enter') { $win.Close() } })
    [void]$win.ShowDialog()
}

function Show-UpdatePrompt {
    param([string]$CurrentVersion, [string]$NewVersion, [string]$Notes)
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="NexusOptimizer" Width="500" SizeToContent="Height" WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize" WindowStartupLocation="CenterScreen">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Background" Value="#A0101010"/>
      <Setter Property="BorderBrush" Value="#20CC78"/>
      <Setter Property="FontWeight" Value="Bold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" CornerRadius="16" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#6620CC78"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Border x:Name="Root" CornerRadius="18" BorderBrush="#20CC78" BorderThickness="1" Padding="26">
    <Border.Background>
      <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
        <GradientStop Color="#14251A" Offset="0"/>
        <GradientStop Color="#101713" Offset="0.55"/>
        <GradientStop Color="#090B0A" Offset="1"/>
      </LinearGradientBrush>
    </Border.Background>
    <Border.Effect>
      <DropShadowEffect Color="#20CC78" BlurRadius="30" ShadowDepth="0" Opacity="0.45"/>
    </Border.Effect>
    <StackPanel>
      <TextBlock Text="ОБНОВЛЕНИЕ" Foreground="#20CC78" FontSize="12" FontWeight="Bold"/>
      <TextBlock Text="Доступна новая версия" Foreground="#FFFFFF" FontSize="24" FontWeight="Bold" Margin="0,4,0,16"/>
      <Border Background="#88131C15" CornerRadius="12" Padding="16,12" BorderBrush="#4420CC78" BorderThickness="1">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <StackPanel>
            <TextBlock Text="Текущая" Foreground="#A3A3A3" FontSize="12"/>
            <TextBlock x:Name="CurVer" Foreground="#E0E0E0" FontSize="18" FontWeight="SemiBold"/>
          </StackPanel>
          <TextBlock Grid.Column="1" Text="→" Foreground="#20CC78" FontSize="22" VerticalAlignment="Center" Margin="12,0"/>
          <StackPanel Grid.Column="2">
            <TextBlock Text="Новая" Foreground="#A3A3A3" FontSize="12"/>
            <TextBlock x:Name="NewVer" Foreground="#FFFFFF" FontSize="18" FontWeight="Bold"/>
          </StackPanel>
        </Grid>
      </Border>
      <TextBlock Text="Что нового" Foreground="#E0E0E0" FontWeight="SemiBold" Margin="0,16,0,6"/>
      <Border Background="#55000000" CornerRadius="12" Padding="14" MaxHeight="160">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <TextBlock x:Name="Notes" Foreground="#F0F0F0" FontSize="13" TextWrapping="Wrap"/>
        </ScrollViewer>
      </Border>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,20,0,0">
        <Button x:Name="BtnLater" Content="Позже" Width="120" Height="38" Margin="0,0,10,0"/>
        <Button x:Name="BtnUpd" Content="Обновить" Width="160" Height="38" Background="#D9188750"/>
      </StackPanel>
      <TextBlock Text="Файлы проверяются по SHA256 перед установкой" Foreground="#6B6B6B" FontSize="11" Margin="0,14,0,0"/>
    </StackPanel>
  </Border>
</Window>
'@
    $win = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $win.FindName('CurVer').Text = $CurrentVersion
    $win.FindName('NewVer').Text = $NewVersion
    $win.FindName('Notes').Text = if ([string]::IsNullOrWhiteSpace($Notes)) { 'Новая версия готова к установке.' } else { $Notes }
    $win.FindName('Root').Add_MouseLeftButtonDown({ $win.DragMove() })
    $win.FindName('BtnUpd').Add_Click({ $win.Tag = 'Yes'; $win.Close() })
    $win.FindName('BtnLater').Add_Click({ $win.Close() })
    $win.Add_KeyDown({ if ($_.Key -eq 'Escape') { $win.Close() } })
    [void]$win.ShowDialog()
    return $win.Tag -eq 'Yes'
}

function Invoke-SelfUpdate {
    try {
        $cfg = Get-UpdaterConfig
        if (-not $cfg.enabled) { return }
        $source = [string]$cfg.updateUrl
        if ([string]::IsNullOrWhiteSpace($source)) { return }

        $info = Read-UpdateManifest -source $source
        if ($null -eq $info) { return }
        $manifest = $info.Manifest
        $remoteVersion = [string]$manifest.version
        if ([string]::IsNullOrWhiteSpace($remoteVersion)) { return }

        if ((Get-VersionValue $remoteVersion) -le (Get-VersionValue $Script:AppVersion)) { return }

        $notes = [string]$manifest.notes
        if (-not (Show-UpdatePrompt -CurrentVersion $Script:AppVersion -NewVersion $remoteVersion -Notes $notes)) { return }

        $files = @($manifest.files)
        if ($files.Count -eq 0) { $files = @('NexusOptimizer.ps1','tweaks.json','profiles.json') }

        $stage = Join-Path $env:TEMP ("NexusOptimizer_update_" + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $stage | Out-Null

        foreach ($f in $files) {
            $name = $null; $expected = $null
            if ($f -is [string]) { $name = $f } else { $name = [string]$f.name; $expected = [string]$f.sha256 }
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            $out = Get-UpdateFilePath -name $name -base $info.Base -isRemote $info.IsRemote -stage $stage
            if ($expected) {
                $bytes = [IO.File]::ReadAllBytes($out)
                $actual = Get-Sha256Hex $bytes
                if ($actual.ToLower() -ne $expected.ToLower()) { throw "Хэш не совпал для $name" }
            }
        }

        # apply update: copy files; if exe is included, use updater cmd
        $needsExeSwap = $false
        foreach ($f in $files) {
            $name = if ($f -is [string]) { $f } else { [string]$f.name }
            if ($name -ieq 'NexusOptimizer.exe') { $needsExeSwap = $true; continue }
            $src = Join-Path $stage $name
            $dst = Join-Path $Script:AppRoot $name
            $dstDir = Split-Path -Parent $dst
            if ($dstDir -and -not (Test-Path $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }
            Copy-Item -LiteralPath $src -Destination $dst -Force
        }

        if ($needsExeSwap) {
            $exeSrc = Join-Path $stage 'NexusOptimizer.exe'
            $exeDst = Join-Path $Script:AppRoot 'NexusOptimizer.exe'
            $cmd = Join-Path $env:TEMP 'NexusOptimizer_apply_update.cmd'
            @(
                '@echo off',
                'timeout /t 2 /nobreak >nul',
                "copy /y `"$exeSrc`" `"$exeDst`" >nul",
                "start `"`" `"$exeDst`"",
                'del "%~f0"'
            ) | Set-Content -Path $cmd -Encoding ASCII
            Start-Process -FilePath $cmd -WindowStyle Hidden
            Show-NexusInfo -Title 'Обновление' -Message 'Обновление скачано. Приложение перезапустится.'
            $window = $script:Ui.Window
            if ($window) { $window.Close() } else { [Environment]::Exit(0) }
            return
        }

        Show-NexusInfo -Title 'Обновление установлено' -Message "Версия v$remoteVersion. Приложение будет перезапущено."
        # Release the single-instance signal before handing off to the new copy.
        $script:ShowEvent.Dispose()
        $exePath = Join-Path $Script:AppRoot 'NexusOptimizer.exe'
        if (Test-Path $exePath) {
            Start-Process -FilePath $exePath -WorkingDirectory $Script:AppRoot
        } else {
            Start-Process -FilePath 'powershell.exe' -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -File `"$($Script:AppRoot)\NexusOptimizer.ps1`"" -WorkingDirectory $Script:AppRoot
        }
        [Environment]::Exit(0)
    } catch {
        Write-Log "Update error: $($_.Exception.Message)" 'WARN'
        # don't block app start
    }
}
function Initialize-ColorEngine {
    if (([System.Management.Automation.PSTypeName]'NexusMag').Type) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NexusMag {
    [StructLayout(LayoutKind.Sequential)]
    public struct MAGCOLOREFFECT { [MarshalAs(UnmanagedType.ByValArray, SizeConst = 25)] public float[] transform; }
    [DllImport("Magnification.dll")] public static extern bool MagInitialize();
    [DllImport("Magnification.dll")] public static extern bool MagUninitialize();
    [DllImport("Magnification.dll")] public static extern bool MagSetFullscreenColorEffect(ref MAGCOLOREFFECT effect);
}
'@
}

function Apply-ColorCorrection {
    param([double]$Sat, [double]$Contrast, [double]$Bright)
    try { Initialize-ColorEngine } catch { Write-Log "COLOR engine error: $($_.Exception.Message)"; return $false }
    if (-not $script:MagReady) { $script:MagReady = [NexusMag]::MagInitialize() }
    $s = $Sat / 100.0; $c = $Contrast / 100.0; $b = $Bright / 200.0
    $m = @(
        @((0.3086*(1-$s)+$s), (0.6094*(1-$s)), (0.0820*(1-$s))),
        @((0.3086*(1-$s)), (0.6094*(1-$s)+$s), (0.0820*(1-$s))),
        @((0.3086*(1-$s)), (0.6094*(1-$s)), (0.0820*(1-$s)+$s))
    )
    $off = 0.5 - 0.5 * $c + $b
    $t = [float[]]::new(25)
    for ($i = 0; $i -lt 3; $i++) {
        for ($j = 0; $j -lt 3; $j++) { $t[$j*5+$i] = [float]($c * $m[$i][$j]) }
        $t[20+$i] = [float]$off
    }
    $t[18] = 1; $t[24] = 1
    $eff = New-Object 'NexusMag+MAGCOLOREFFECT'
    $eff.transform = $t
    $ok = [NexusMag]::MagSetFullscreenColorEffect([ref]$eff)
    if (-not $ok) { Write-Log "COLOR effect not applied (magReady=$($script:MagReady))" }
    return $ok
}

function Stop-ColorCorrection {
    if ($script:MagReady) { try { [void][NexusMag]::MagUninitialize() } catch {}; $script:MagReady = $false }
}

function Update-ColorFromSliders {
    if ($script:ColorLoading) { return }
    $sat = [double]$script:Ui.SatSlider.Value
    $con = [double]$script:Ui.ContrastSlider.Value
    $bri = [double]$script:Ui.BrightSlider.Value
    $script:Ui.SatText.Text = "$([int][math]::Round($sat))%"
    $script:Ui.ContrastText.Text = "$([int][math]::Round($con))%"
    $script:Ui.BrightText.Text = "$([int][math]::Round($bri))%"
    [void](Apply-ColorCorrection -Sat $sat -Contrast $con -Bright $bri)
    $btnMap = @{ mild='BtnColorMild'; sat='BtnColorSat'; intense='BtnColorIntense'; max='BtnColorMax'; custom='BtnColorCustom' }
    foreach ($k in $btnMap.Keys) {
        $b = $script:Ui[$btnMap[$k]]
        if ($k -eq $script:ColorPreset) { $b.Background = '#E10600'; $b.Foreground = '#FFFFFF' } else { $b.Background = '#A0101010'; $b.Foreground = '#F0F0F0' }
    }
    Save-ColorSettings
}

function Set-ColorPreset([string]$Name) {
    $presets = @{ none=@(100,100,0); mild=@(120,105,0); sat=@(150,110,0); intense=@(180,115,0); max=@(200,120,0) }
    if ($presets.ContainsKey($Name)) {
        $v = $presets[$Name]
        $script:ColorLoading = $true
        $script:Ui.SatSlider.Value = $v[0]
        $script:Ui.ContrastSlider.Value = $v[1]
        $script:Ui.BrightSlider.Value = $v[2]
        $script:ColorLoading = $false
    }
    $script:ColorPreset = $Name
    Update-ColorFromSliders
}

function Save-ColorSettings {
    $data = [ordered]@{ preset = $script:ColorPreset; sat = [double]$script:Ui.SatSlider.Value; contrast = [double]$script:Ui.ContrastSlider.Value; bright = [double]$script:Ui.BrightSlider.Value }
    try { ($data | ConvertTo-Json) | Set-Content -Path (Join-Path $Script:BackupsDir 'color.json') -Encoding UTF8 } catch {}
}

function Load-ColorSettings {
    $script:ColorLoading = $true
    if (-not (Test-Path variable:script:MagReady)) { $script:MagReady = $false }
    $script:ColorPreset = 'none'
    $file = Join-Path $Script:BackupsDir 'color.json'
    if (Test-Path $file) {
        try {
            $d = Get-Content -Path $file -Raw -Encoding UTF8 | ConvertFrom-Json
            $script:Ui.SatSlider.Value = [double]$d.sat
            $script:Ui.ContrastSlider.Value = [double]$d.contrast
            $script:Ui.BrightSlider.Value = [double]$d.bright
            $script:ColorPreset = [string]$d.preset
        } catch {}
    }
    $script:ColorLoading = $false
    Update-ColorFromSliders
}

function Show-MainWindow {
    $script:Window.ShowInTaskbar = $true
    if ($script:Window.WindowState -eq 'Minimized') {
        $script:Window.WindowState = if ($script:WindowWasMaximized) { 'Maximized' } else { 'Normal' }
    }
    $script:Window.Show()
    $script:Window.Activate()
}

function Hide-ToTray {
    $script:WindowWasMaximized = ($script:Window.WindowState -eq 'Maximized')
    $script:Window.ShowInTaskbar = $false
    $script:Window.Hide()
}

function Exit-App {
    $script:ExitRequested = $true
    $script:Window.Close()
}

function Initialize-Tray {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $script:ExitRequested = $false
    $script:Window.ShowInTaskbar = $false
    $script:TrayIcon = New-Object System.Windows.Forms.NotifyIcon
    $script:TrayIcon.Text = 'NexusOptimizer'
    try { $script:TrayIcon.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) } catch {}
    if ($null -eq $script:TrayIcon.Icon) { $script:TrayIcon.Icon = [System.Drawing.SystemIcons]::Application }
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $accountItem = $menu.Items.Add(('Аккаунт: ' + $script:AccountName.Replace('&','&&')))
    $accountItem.Enabled = $false
    $openItem = $menu.Items.Add('Открыть')
    $openItem.Add_Click({ Show-MainWindow })
    $exitItem = $menu.Items.Add('Выход')
    $exitItem.Add_Click({ Exit-App })
    $script:TrayIcon.ContextMenuStrip = $menu
    $script:TrayIcon.Add_DoubleClick({ Show-MainWindow })
    $script:TrayIcon.Visible = $true
}

function Load-XhSettings {
    $d = @{ enabled=$false; style='cross'; color='#FF0000'; size=12; gap=4; thick=2 }
    $file = Join-Path $Script:BackupsDir 'crosshair.json'
    if (Test-Path $file) {
        try {
            $j = Get-Content -Path $file -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in @('enabled','style','color','size','gap','thick')) { if ($null -ne $j.$k) { $d[$k] = $j.$k } }
        } catch {}
    }
    $script:Xh = $d
}

function Save-XhSettings {
    try { ($script:Xh | ConvertTo-Json) | Set-Content -Path (Join-Path $Script:BackupsDir 'crosshair.json') -Encoding UTF8 } catch {}
}

function Initialize-XhWindow {
    if (-not ([System.Management.Automation.PSTypeName]'NexusWin').Type) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NexusWin {
    [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW")] public static extern IntPtr GetWindowLongPtr(IntPtr h, int i);
    [DllImport("user32.dll", EntryPoint="SetWindowLongPtrW")] public static extern IntPtr SetWindowLongPtr(IntPtr h, int i, IntPtr v);
}
'@
    }
    $w = New-Object System.Windows.Window
    $w.WindowStyle = 'None'
    $w.AllowsTransparency = $true
    $w.Background = [System.Windows.Media.Brushes]::Transparent
    $w.Topmost = $true
    $w.ShowInTaskbar = $false
    $w.ShowActivated = $false
    $w.ResizeMode = 'NoResize'
    $w.Left = 0; $w.Top = 0
    $w.Width = [System.Windows.SystemParameters]::PrimaryScreenWidth
    $w.Height = [System.Windows.SystemParameters]::PrimaryScreenHeight
    $cv = New-Object System.Windows.Controls.Canvas
    $cv.IsHitTestVisible = $false
    $w.Content = $cv
    $w.Add_SourceInitialized({
        $h = (New-Object System.Windows.Interop.WindowInteropHelper($script:XhWin)).Handle
        $ex = [NexusWin]::GetWindowLongPtr($h, -20).ToInt64()
        [void][NexusWin]::SetWindowLongPtr($h, -20, [IntPtr]($ex -bor 0x80020 -bor 0x80))
    })
    $script:XhWin = $w
}

function Update-Crosshair {
    if ($null -eq $script:XhWin) { Initialize-XhWindow }
    $w = $script:XhWin
    if (-not $script:Xh.enabled) { if ($w.IsVisible) { $w.Hide() }; return }
    $cv = $w.Content
    $cv.Children.Clear()
    $brush = (New-Object System.Windows.Media.BrushConverter).ConvertFromString([string]$script:Xh.color)
    $cx = $w.Width / 2; $cy = $w.Height / 2
    $t = [double]$script:Xh.thick; $g = [double]$script:Xh.gap; $s = [double]$script:Xh.size
    $style = [string]$script:Xh.style
    if ($style -eq 'cross' -or $style -eq 'both') {
        $arms = @(
            @(($cx - $t/2), ($cy - $g - $s), $t, $s),
            @(($cx - $t/2), ($cy + $g), $t, $s),
            @(($cx - $g - $s), ($cy - $t/2), $s, $t),
            @(($cx + $g), ($cy - $t/2), $s, $t)
        )
        foreach ($a in $arms) {
            $r = New-Object System.Windows.Shapes.Rectangle
            $r.Width = $a[2]; $r.Height = $a[3]; $r.Fill = $brush
            [void]$cv.Children.Add($r)
            [System.Windows.Controls.Canvas]::SetLeft($r, $a[0])
            [System.Windows.Controls.Canvas]::SetTop($r, $a[1])
        }
    }
    if ($style -eq 'dot' -or $style -eq 'both') {
        $e = New-Object System.Windows.Shapes.Ellipse
        $e.Width = 2*$t; $e.Height = 2*$t; $e.Fill = $brush
        [void]$cv.Children.Add($e)
        [System.Windows.Controls.Canvas]::SetLeft($e, $cx - $t)
        [System.Windows.Controls.Canvas]::SetTop($e, $cy - $t)
    }
    if ($style -eq 'circle') {
        $e = New-Object System.Windows.Shapes.Ellipse
        $e.Width = 2*$s; $e.Height = 2*$s; $e.Stroke = $brush; $e.StrokeThickness = $t
        [void]$cv.Children.Add($e)
        [System.Windows.Controls.Canvas]::SetLeft($e, $cx - $s)
        [System.Windows.Controls.Canvas]::SetTop($e, $cy - $s)
    }
    if (-not $w.IsVisible) { $w.Show() }
}

function New-XhTile([string]$Style, [string]$Caption) {
    $sc = [math]::Min(1.0, 24.0 / ([double]$script:Xh.size + [double]$script:Xh.gap + 1))
    $t = [math]::Max(1.0, [double]$script:Xh.thick * $sc)
    $g = [double]$script:Xh.gap * $sc
    $s = [math]::Max(2.0, [double]$script:Xh.size * $sc)
    $brush = Get-Brush ([string]$script:Xh.color)
    $black = Get-Brush '#FF000000'
    $cv = New-Object System.Windows.Controls.Canvas
    $cv.Width = 64; $cv.Height = 64
    $cx = 32.0; $cy = 32.0
    $rects = @()
    if ($Style -eq 'cross' -or $Style -eq 'both') {
        $rects += ,@(($cx - $t/2), ($cy - $g - $s), $t, $s)
        $rects += ,@(($cx - $t/2), ($cy + $g), $t, $s)
        $rects += ,@(($cx - $g - $s), ($cy - $t/2), $s, $t)
        $rects += ,@(($cx + $g), ($cy - $t/2), $s, $t)
    }
    foreach ($pass in 0,1) {
        foreach ($r in $rects) {
            $rect = New-Object System.Windows.Shapes.Rectangle
            $off = if ($pass -eq 0) { 1.0 } else { 0.0 }
            $rect.Width = $r[2] + 2*$off; $rect.Height = $r[3] + 2*$off
            $rect.Fill = if ($pass -eq 0) { $black } else { $brush }
            [void]$cv.Children.Add($rect)
            [System.Windows.Controls.Canvas]::SetLeft($rect, $r[0] - $off)
            [System.Windows.Controls.Canvas]::SetTop($rect, $r[1] - $off)
        }
    }
    if ($Style -eq 'dot' -or $Style -eq 'both') {
        $d = [math]::Max(2.0, 2*$t)
        $o = New-Object System.Windows.Shapes.Ellipse
        $o.Width = $d + 2; $o.Height = $d + 2; $o.Fill = $black
        [void]$cv.Children.Add($o)
        [System.Windows.Controls.Canvas]::SetLeft($o, $cx - $d/2 - 1)
        [System.Windows.Controls.Canvas]::SetTop($o, $cy - $d/2 - 1)
        $e = New-Object System.Windows.Shapes.Ellipse
        $e.Width = $d; $e.Height = $d; $e.Fill = $brush
        [void]$cv.Children.Add($e)
        [System.Windows.Controls.Canvas]::SetLeft($e, $cx - $d/2)
        [System.Windows.Controls.Canvas]::SetTop($e, $cy - $d/2)
    }
    if ($Style -eq 'circle') {
        $o = New-Object System.Windows.Shapes.Ellipse
        $o.Width = 2*$s + 2; $o.Height = 2*$s + 2; $o.Stroke = $black; $o.StrokeThickness = $t + 2
        [void]$cv.Children.Add($o)
        [System.Windows.Controls.Canvas]::SetLeft($o, $cx - $s - 1)
        [System.Windows.Controls.Canvas]::SetTop($o, $cy - $s - 1)
        $e = New-Object System.Windows.Shapes.Ellipse
        $e.Width = 2*$s; $e.Height = 2*$s; $e.Stroke = $brush; $e.StrokeThickness = $t
        [void]$cv.Children.Add($e)
        [System.Windows.Controls.Canvas]::SetLeft($e, $cx - $s)
        [System.Windows.Controls.Canvas]::SetTop($e, $cy - $s)
    }
    $bd = New-Object System.Windows.Controls.Border
    $bd.Width = 64; $bd.Height = 64; $bd.CornerRadius = New-Object System.Windows.CornerRadius 8
    $bd.Background = Get-Brush '#FF1C2A36'
    $bd.Child = $cv
    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Children.Add($bd) | Out-Null
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $Caption; $tb.Foreground = Get-Brush '#E0E0E0'; $tb.FontSize = 12
    $tb.HorizontalAlignment = 'Center'; $tb.Margin = '0,4,0,0'
    $panel.Children.Add($tb) | Out-Null
    return $panel
}

function Refresh-XhUi {
    $script:XhLoading = $true
    $script:Ui.XhSizeSlider.Value = [double]$script:Xh.size
    $script:Ui.XhGapSlider.Value = [double]$script:Xh.gap
    $script:Ui.XhThickSlider.Value = [double]$script:Xh.thick
    $script:Ui.XhSizeText.Text = [string]$script:Xh.size
    $script:Ui.XhGapText.Text = [string]$script:Xh.gap
    $script:Ui.XhThickText.Text = [string]$script:Xh.thick
    $script:Ui.BtnXhCross.Content = New-XhTile 'cross' 'Крест'
    $script:Ui.BtnXhDot.Content = New-XhTile 'dot' 'Точка'
    $script:Ui.BtnXhCircle.Content = New-XhTile 'circle' 'Круг'
    $script:Ui.BtnXhBoth.Content = New-XhTile 'both' 'Крест + точка'
    foreach ($pair in @(@('cross','BtnXhCross'),@('dot','BtnXhDot'),@('circle','BtnXhCircle'),@('both','BtnXhBoth'))) {
        $script:Ui[$pair[1]].Background = if ($script:Xh.style -eq $pair[0]) { Get-Brush '#CCE10600' } else { Get-Brush '#A0101010' }
    }
    $script:Ui.BtnXhToggle.Content = if ($script:Xh.enabled) { 'Выключить прицел' } else { 'Включить прицел' }
    $script:XhLoading = $false
}

function Set-XhValue([string]$Key, $Value) {
    if ($script:XhLoading) { return }
    $script:Xh[$Key] = $Value
    Save-XhSettings
    Update-Crosshair
    Refresh-XhUi
}

$Script:LicenseServer = 'https://nexus-keys2.mironprihodko20.workers.dev/validate'
$Script:LicensePath = Join-Path $Script:BackupsDir 'license.json'

function Test-LicenseKey([string]$Key) {
    try {
        $r = Invoke-RestMethod -Uri $Script:LicenseServer -Method Post -ContentType 'application/json' -Body ((@{ key = $Key }) | ConvertTo-Json -Compress) -TimeoutSec 15
        $field = { param($name) $p = $r.PSObject.Properties[$name]; if ($p -and $null -ne $p.Value) { [string]$p.Value } else { '' } }
        return [pscustomobject]@{ Valid = [bool]$r.PSObject.Properties['valid'].Value; Reason = (& $field 'reason'); Plan = (& $field 'plan'); Expires = (& $field 'expires'); Network = $false }
    } catch {
        return [pscustomobject]@{ Valid = $false; Reason = ''; Plan = ''; Expires = ''; Network = $true }
    }
}

function Get-LicenseMessage([string]$Reason, [bool]$Network) {
    if ($Network) { return 'Нет связи с сервером. Проверьте интернет и попробуйте снова.' }
    switch ($Reason) {
        'bad format' { return 'Неверный формат ключа. Проверьте, что ключ введён полностью.' }
        'bad key' { return 'Ключ не найден. Проверьте, что он введён без ошибок.' }
        'expired' { return 'Срок действия ключа истёк.' }
        default { return 'Ключ не подошёл.' }
    }
}

function Save-License([string]$Key, $Res) {
    $obj = [ordered]@{ key = $Key; plan = $Res.Plan; expires = $Res.Expires; checkedAt = (Get-Date).ToString('o') }
    ($obj | ConvertTo-Json) | Set-Content -Path $Script:LicensePath -Encoding UTF8
}

function Get-LicenseState {
    if (-not (Test-Path $Script:LicensePath)) { return $false }
    try { $saved = Get-Content $Script:LicensePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$saved.key)) { return $false }
    $res = Test-LicenseKey -Key ([string]$saved.key)
    if (-not $res.Network) {
        if ($res.Valid) { Save-License -Key ([string]$saved.key) -Res $res; return $true }
        return $false
    }
    try {
        $fresh = ((Get-Date) - [datetime]::Parse([string]$saved.checkedAt)).TotalDays -lt 7
        $exp = if ($saved.expires) { [datetime]::Parse([string]$saved.expires) } else { [datetime]::MaxValue }
        return ($fresh -and (Get-Date) -lt $exp)
    } catch { return $false }
}

function Show-LicenseWindow {
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="NexusOptimizer" Width="500" SizeToContent="Height" WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize" WindowStartupLocation="CenterScreen" Topmost="True">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Background" Value="#A0101010"/>
      <Setter Property="BorderBrush" Value="#E10600"/>
      <Setter Property="FontWeight" Value="Bold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" CornerRadius="16" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#CCE10600"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Border x:Name="Root" CornerRadius="18" BorderBrush="#E10600" BorderThickness="1" Padding="26">
    <Border.Background>
      <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
        <GradientStop Color="#F21C0404" Offset="0"/>
        <GradientStop Color="#F2080808" Offset="0.55"/>
        <GradientStop Color="#F2000000" Offset="1"/>
      </LinearGradientBrush>
    </Border.Background>
    <Border.Effect>
      <DropShadowEffect Color="#E10600" BlurRadius="30" ShadowDepth="0" Opacity="0.45"/>
    </Border.Effect>
    <StackPanel>
      <TextBlock Text="АКТИВАЦИЯ" Foreground="#E10600" FontSize="12" FontWeight="Bold"/>
      <TextBlock Text="Введите ключ" Foreground="#FFFFFF" FontSize="24" FontWeight="Bold" Margin="0,4,0,8"/>
      <TextBlock Text="Ключ выдаёт администратор. Вставьте его целиком, он начинается с NX-." Foreground="#A3A3A3" FontSize="12" TextWrapping="Wrap"/>
      <TextBox x:Name="KeyBox" Margin="0,16,0,0" Height="42" FontSize="15" FontFamily="Consolas" Padding="12,8" Foreground="#FFFFFF" Background="#55000000" BorderBrush="#E10600" BorderThickness="1" CaretBrush="#FFFFFF" VerticalContentAlignment="Center"/>
      <TextBlock x:Name="StatusText" Foreground="#FF6B6B" FontSize="12" TextWrapping="Wrap" Margin="0,10,0,0"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
        <Button x:Name="BtnExit" Content="Выход" Width="120" Height="38" Margin="0,0,10,0"/>
        <Button x:Name="BtnActivate" Content="Активировать" Width="170" Height="38" Background="#D9E10600"/>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
'@
    $win = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $keyBox = $win.FindName('KeyBox')
    $status = $win.FindName('StatusText')
    $win.FindName('Root').Add_MouseLeftButtonDown({ $win.DragMove() })
    $win.FindName('BtnExit').Add_Click({ $win.Close() })
    $activate = {
        $key = $keyBox.Text.Trim()
        $res = Test-LicenseKey -Key $key
        if ($res.Valid) {
            Save-License -Key $key -Res $res
            $win.Tag = 'OK'
            $win.Close()
        } else {
            $status.Text = Get-LicenseMessage -Reason $res.Reason -Network $res.Network
        }
    }
    $win.FindName('BtnActivate').Add_Click({ & $activate })
    $keyBox.Add_KeyDown({ if ($_.Key -eq 'Enter') { & $activate } })
    [void]$win.ShowDialog()
    return ($win.Tag -eq 'OK')
}

function Show-AccountWindow {
    Add-Type -AssemblyName System.Net.Http
    $dialog = [Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="NexusOptimizer — Вход" Width="500" SizeToContent="Height" WindowStartupLocation="CenterScreen" WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize" FontFamily="Segoe UI" FontSize="14" Foreground="White">
 <Window.Resources>
  <Style TargetType="Button">
   <Setter Property="Foreground" Value="White"/><Setter Property="Background" Value="#111713"/><Setter Property="Height" Value="42"/><Setter Property="Cursor" Value="Hand"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="BorderBrush" Value="#20CC78"/>
   <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
    <Border x:Name="Frame" Background="{TemplateBinding Background}" CornerRadius="12" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1.2"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
    <ControlTemplate.Triggers>
     <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Frame" Property="BorderBrush" Value="#20CC78"/></Trigger>
     <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Frame" Property="BorderBrush" Value="White"/></Trigger>
     <Trigger Property="IsPressed" Value="True"><Setter TargetName="Frame" Property="Opacity" Value="0.7"/></Trigger>
    </ControlTemplate.Triggers>
   </ControlTemplate></Setter.Value></Setter>
  </Style>
 </Window.Resources>
  <Border CornerRadius="20" BorderBrush="#274634" BorderThickness="1" Padding="30,22,30,24">
   <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0.45,1"><GradientStop Color="#14251A" Offset="0"/><GradientStop Color="#101713" Offset="0.36"/><GradientStop Color="#090B0A" Offset="1"/></LinearGradientBrush></Border.Background>
  <StackPanel>
    <Grid x:Name="Header" Background="Transparent"><StackPanel Orientation="Horizontal" VerticalAlignment="Center"><Border Width="35" Height="35" CornerRadius="11" Background="#111A14" BorderBrush="#294535" BorderThickness="1" Margin="0,0,10,0"><Grid><Ellipse Width="25" Height="25" Stroke="#21D17D" StrokeThickness="1.4"/><TextBlock Text="N" Foreground="#21D17D" FontWeight="Bold" FontSize="16" HorizontalAlignment="Center" VerticalAlignment="Center"/></Grid></Border><StackPanel VerticalAlignment="Center"><TextBlock FontWeight="Bold" FontSize="15"><Run>NEXUS</Run><Run Foreground="#20CC78">OPTIMIZER</Run></TextBlock><TextBlock Text="АККАУНТ И ЛИЦЕНЗИЯ" Foreground="#829188" FontSize="9" FontWeight="Bold" Margin="1,2,0,0"/></StackPanel></StackPanel><Button x:Name="Dismiss" HorizontalAlignment="Right" Width="32" Height="32" Content="×" FontSize="20" Background="Transparent" IsCancel="True" ToolTip="Закрыть"/></Grid>
    <TextBlock x:Name="Heading" Text="Вход в аккаунт" FontSize="26" FontWeight="SemiBold" Margin="0,22,0,4"/>
    <TextBlock Text="Войдите, чтобы открыть NexusOptimizer" Foreground="#829188" FontSize="13" Margin="0,0,0,16"/>
   <StackPanel x:Name="Fields">
    <TextBlock Text="Логин" Foreground="#D6CACA"/>
    <Border Background="#99000000" BorderBrush="#20CC78" BorderThickness="1" CornerRadius="10" Margin="0,6,0,12" Padding="12,10"><TextBox x:Name="Username" AutomationProperties.Name="Логин" MaxLength="20" BorderThickness="0" Background="Transparent" Foreground="White" CaretBrush="White"/></Border>
    <TextBlock Text="Пароль" Foreground="#D6CACA"/>
    <Border Background="#99000000" BorderBrush="#20CC78" BorderThickness="1" CornerRadius="10" Margin="0,6,0,12" Padding="12,10"><PasswordBox x:Name="Pass" AutomationProperties.Name="Пароль" BorderThickness="0" Background="Transparent" Foreground="White" CaretBrush="White"/></Border>
     <PasswordBox x:Name="RepeatPass" Visibility="Collapsed" AutomationProperties.Name="Повторите пароль" Background="#120909" Foreground="White" CaretBrush="White" BorderBrush="#20CC78" Padding="12,9" Margin="0,0,0,12"/>
   </StackPanel>
    <TextBlock x:Name="Feedback" TextWrapping="Wrap" Foreground="#FF948C" FontSize="13"/>
    <Button x:Name="Submit" Content="Войти" Background="#16864E" BorderBrush="#20CC78" Margin="0,10,0,0" IsDefault="True"/>
   <StackPanel x:Name="Choices">
     <Button x:Name="SwitchMode" Content="Создать аккаунт" Foreground="#35D98B" Background="Transparent" BorderBrush="Transparent" Margin="0,8,0,0"/>
    <TextBlock Text="или продолжить через" HorizontalAlignment="Center" Foreground="#B9ADAD" Margin="0,15,0,12" FontSize="13"/>
     <UniformGrid Columns="2"><Button x:Name="Google" Content="Google" Background="#FFFFFF" Foreground="#3C4043" BorderBrush="#20CC78" Margin="0,0,5,0"/><Button x:Name="Discord" Content="Discord" Background="#5865F2" BorderBrush="#20CC78" Margin="5,0,0,0"/></UniformGrid>
   </StackPanel>
  </StackPanel>
 </Border>
</Window>
'@)
    $controls = @{}
    foreach ($id in 'Header','Dismiss','Heading','Fields','Username','Pass','RepeatPass','Feedback','Submit','Choices','SwitchMode','Google','Discord') {
        $controls[$id] = $dialog.FindName($id)
    }
    foreach ($icon in @(@('Google','google-signin.png',22),@('Discord','discord-mark.png',23))) {
        $resourcePath = Join-Path $Script:AppRoot ('assets\' + $icon[1])
        if (Test-Path $resourcePath) {
            $image = New-Object System.Windows.Controls.Image
            $bitmap = [Windows.Media.Imaging.BitmapImage]::new()
            $bitmap.BeginInit()
            $bitmap.UriSource = [uri]$resourcePath
            $bitmap.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $bitmap.EndInit()
            $bitmap.Freeze()
            $image.Source = $bitmap
            $image.Width = [double]$icon[2]
            $image.Height = [double]$icon[2]
            $image.Stretch = 'Uniform'
            $image.Margin = '0,0,9,0'
            $image.VerticalAlignment = 'Center'
            $label = New-Object System.Windows.Controls.TextBlock
            $label.Text = if ($icon[0] -eq 'Discord') { 'Discord' } else { 'Google' }
            $label.VerticalAlignment = 'Center'
            $label.FontWeight = 'SemiBold'
            if ($icon[0] -eq 'Google') { $label.Foreground = Get-Brush '#3C4043' } else { $label.Foreground = Get-Brush '#FFFFFF' }
            $row = New-Object System.Windows.Controls.StackPanel
            $row.Orientation = 'Horizontal'
            [void]$row.Children.Add($image)
            [void]$row.Children.Add($label)
            $controls[$icon[0]].Content = $row
        }
    }
    $auth = @{ register=$false; busy=$false; provider=''; task=$null; state=''; next=[datetime]::MinValue; until=[datetime]::MinValue }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.BaseAddress = [uri]'https://nexus-keys2.mironprihodko20.workers.dev/'
    $client.Timeout = [timespan]::FromSeconds(15)
    $ticker = [Windows.Threading.DispatcherTimer]::new()
    $ticker.Interval = [timespan]::FromMilliseconds(200)
    $resetForm = {
        param([string]$notice)
        $client.CancelPendingRequests()
        $auth.busy = $false
        $auth.task = $null
        $auth.provider = ''
        $auth.state = ''
        $controls.Fields.Visibility = $controls.Choices.Visibility = 'Visible'
        $controls.Feedback.Text = $notice
        $controls.Pass.Clear()
        $controls.RepeatPass.Clear()
        if ($auth.register) {
            $controls.Heading.Text = 'Регистрация'
            $controls.Submit.Content = 'Зарегистрироваться'
            $controls.SwitchMode.Content = 'Уже есть аккаунт? Войти'
            $controls.RepeatPass.Visibility = 'Visible'
        } else {
            $controls.Heading.Text = 'Вход в аккаунт'
            $controls.Submit.Content = 'Войти'
            $controls.SwitchMode.Content = 'Создать аккаунт'
            $controls.RepeatPass.Visibility = 'Collapsed'
        }
    }
    $dialog.Add_ContentRendered({ [void]$controls.Username.Focus() })
    $controls.Header.Add_MouseLeftButtonDown({ $dialog.DragMove() })
    $controls.SwitchMode.Add_Click({
        $auth.register = !$auth.register
        & $resetForm $(if ($auth.register) { 'Логин: 3–20 латинских букв, цифр или _. Введите пароль дважды (от 6 символов).' } else { '' })
    })
    $beginAuth = {
        param($provider)
        if ($auth.busy) { & $resetForm ''; return }
        try {
            $auth.provider = $provider
            if ($provider) {
                $auth.state = [guid]::NewGuid().ToString('N')
                $auth.until = [datetime]::UtcNow.AddMinutes(5)
                $auth.next = [datetime]::UtcNow.AddSeconds(3)
                Start-Process -FilePath ("$($client.BaseAddress.AbsoluteUri)auth/$provider/start?state=$($auth.state)")
                $controls.Heading.Text = "Вход через $provider"
                $controls.Feedback.Text = 'Подтвердите вход в браузере. После подтверждения программа продолжит автоматически.'
            } else {
                $login = $controls.Username.Text.Trim()
                if ($login -cnotmatch '^[A-Za-z0-9_]{3,20}$') { $controls.Feedback.Text = 'Логин: 3–20 латинских букв, цифр или _.'; return }
                if ($controls.Pass.Password.Length -lt 6) { $controls.Feedback.Text = 'Введите пароль длиной от 6 символов.'; return }
                if ($auth.register -and $controls.Pass.Password -cne $controls.RepeatPass.Password) { $controls.Feedback.Text = 'Пароли не совпадают. Повторите пароль во втором поле.'; return }
                $endpoint = if ($auth.register) { 'register' } else { 'login' }
                $payload = @{login=$login;password=$controls.Pass.Password} | ConvertTo-Json -Compress
                $auth.task = $client.PostAsync($endpoint,[Net.Http.StringContent]::new($payload,[Text.Encoding]::UTF8,'application/json'))
                $controls.Pass.Clear()
                $controls.RepeatPass.Clear()
                $controls.Feedback.Text = 'Ожидаем ответ сервера…'
            }
            $auth.busy = $true
            $controls.Fields.Visibility = $controls.Choices.Visibility = 'Collapsed'
            $controls.Submit.Content = 'Отменить'
        } catch { & $resetForm 'Не удалось начать вход. Проверьте подключение и браузер.' }
    }
    $controls.Google.Add_Click({ & $beginAuth 'google' })
    $controls.Discord.Add_Click({ & $beginAuth 'discord' })
    $controls.Submit.Add_Click({ & $beginAuth '' })
    $ticker.Add_Tick({
        if ($script:ShowEvent.WaitOne(0)) { $dialog.WindowState = 'Normal'; [void]$dialog.Activate() }
        if (!$auth.busy) { return }
        try {
            if ($auth.provider -and [datetime]::UtcNow -ge $auth.until) { & $resetForm 'Время ожидания истекло. Начните вход заново.'; return }
            if (!$auth.task) {
                if ([datetime]::UtcNow -ge $auth.next) { $auth.task = $client.GetAsync("auth/result?state=$($auth.state)") }
                return
            }
            if (!$auth.task.IsCompleted) { return }
            $response = $auth.task.GetAwaiter().GetResult()
            $auth.task = $null
            try {
                switch ([int]$response.StatusCode) {
                    401 { & $resetForm 'Неверный логин или пароль.'; return }
                    409 { & $resetForm 'Логин уже занят. Выберите другой или войдите.'; return }
                    200 { $data = $response.Content.ReadAsStringAsync().Result | ConvertFrom-Json }
                    default { & $resetForm 'Сервер отклонил запрос. Попробуйте позже.'; return }
                }
            } finally { $response.Dispose() }
            if ($data.ok -isnot [bool] -or !$data.ok) {
                if ($auth.provider -and $data.pending -eq $true) { $auth.next = [datetime]::UtcNow.AddSeconds(3); return }
                throw 'Invalid response'
            }
            if ($auth.provider) {
                if ($data.provider -cne $auth.provider -or [string]::IsNullOrWhiteSpace($data.name)) { throw 'Invalid profile' }
                $dialog.Tag = "$($auth.provider): $($data.name)"
            } else {
                if ($data.login -ne $controls.Username.Text.Trim()) { throw 'Invalid login' }
                $dialog.Tag = $data.login
            }
            if (!$auth.provider -and $auth.register) {
                $auth.register = $false
                & $resetForm 'Аккаунт создан. Войдите в него и затем активируйте ключ.'
                return
            }
            $dialog.Close()
        } catch { & $resetForm 'Не удалось подтвердить вход. Проверьте соединение и попробуйте снова.' }
    })
    $ticker.Start()
    try { [void]$dialog.ShowDialog(); return $dialog.Tag }
    finally { $ticker.Stop(); $client.Dispose(); $controls.Pass.Clear(); $controls.RepeatPass.Clear() }
}

function RootGrid_MouseLeftButtonDown($Sender, $EventArgs) {
    if ($EventArgs.ChangedButton -ne [System.Windows.Input.MouseButton]::Left) { return }
    if ($EventArgs.ClickCount -eq 2) {
        $script:Window.WindowState = if ($script:Window.WindowState -eq 'Maximized') { 'Normal' } else { 'Maximized' }
        return
    }
    $source = $EventArgs.OriginalSource
    while ($source -is [System.Windows.DependencyObject]) {
        if ($source -is [System.Windows.Controls.Button]) { return }
        if ($source -eq $Sender) { break }
        $source = [System.Windows.Media.VisualTreeHelper]::GetParent($source)
    }
    if ($script:Window.WindowState -eq 'Maximized') {
        $script:Window.WindowState = 'Normal'
        $script:Window.Left = [Math]::Max(0, [System.Windows.Forms.Cursor]::Position.X - ($script:Window.Width / 2))
        $script:Window.Top = [Math]::Max(0, [System.Windows.Forms.Cursor]::Position.Y - 18)
    }
    try { $script:Window.DragMove() } catch {}
}

function Update-AccountCard {
    if (-not $script:Ui.AccountNameText) { return }
    $stored = $null
    try {
        $path = Join-Path $Script:BackupsDir 'account.json'
        if (Test-Path $path) { $stored = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json }
    } catch {}
    $display = if ($stored -and -not [string]::IsNullOrWhiteSpace([string]$stored.nickname)) { [string]$stored.nickname } else { [string]$script:AccountName }
    if ([string]::IsNullOrWhiteSpace($display)) { $display = 'user' }
    $script:Ui.AccountNameText.Text = $display
    $script:Ui.AccountLicenseText.Text = 'Лицензия: не активна'
    try {
        $license = Get-Content $Script:LicensePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$license.plan -match 'LIFE|LIFETIME|БЕССРОЧ' -or [string]::IsNullOrWhiteSpace([string]$license.expires)) {
            $script:Ui.AccountLicenseText.Text = 'Лицензия: бессрочная'
        } else {
            $expiry = [datetime]::Parse([string]$license.expires).ToLocalTime()
            $days = [math]::Max(0, [math]::Ceiling(($expiry - (Get-Date)).TotalDays))
            $script:Ui.AccountLicenseText.Text = "До $($expiry.ToString('dd.MM.yyyy')) · $days дн."
        }
    } catch {}
    try {
        $avatar = [string]$stored.avatar
        if ($avatar -and (Test-Path $avatar)) {
            $bmp = [Windows.Media.Imaging.BitmapImage]::new()
            $bmp.BeginInit(); $bmp.UriSource = [uri]$avatar; $bmp.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad; $bmp.EndInit(); $bmp.Freeze()
            $script:Ui.AccountAvatarImage.Source = $bmp
            $script:Ui.AccountAvatarImage.Visibility = 'Visible'
            $script:Ui.AccountAvatarFallback.Visibility = 'Collapsed'
        } else {
            $script:Ui.AccountAvatarImage.Source = $null
            $script:Ui.AccountAvatarImage.Visibility = 'Collapsed'
            $script:Ui.AccountAvatarFallback.Visibility = 'Visible'
        }
    } catch {}
}

function Save-AccountProfile($Profile) {
    try { ($Profile | ConvertTo-Json) | Set-Content -Path (Join-Path $Script:BackupsDir 'account.json') -Encoding UTF8 } catch {}
}

function Start-App {
    $xaml = Build-Ui
    $reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
    $window = [Windows.Markup.XamlReader]::Load($reader)

    $script:Ui = @{}
    $script:Ui['Window'] = $window
    foreach ($name in @(
        'RootGrid','TopBar','TitleGlow','TitleText','AdminText','StatusText','ClockText','WindowMinimize','WindowMaximize','WindowClose',
        'NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair',
        'AccountButton','AccountPopup','AccountNameText','AccountLicenseText','AccountChevron','AccountAvatarImage','AccountAvatarFallback','AccountRename','AccountAvatar','AccountLogout',
        'PageMonitor','PageTweaks','PageProfiles','PageRust','PageColor','PageCrosshair',
        'CpuText','CpuBar','RamText','RamBar','GpuText','GpuBar','DiskText','DiskBar','ChartCanvas','SnowCanvas','BtnStartOptimize','TileFpsText','ChartHost','BgImage',
        'SysCpuText','SysRamText','SysGpuText','SysOsText','SysDiskText',
        'BtnRestorePoint','BtnApplyRustProfile','BtnOpenGraphics','BtnOpenPower','BtnRefresh',
        'SearchBox','CategoryCombo','TweakCountText','TweaksPanel','ProfilesPanel',
        'BtnRustPriority','BtnRustLaunch','BtnRustVerify','BtnRustConfig','BtnRustClean',
        'ManualEngineCombo','ManualCommandBox','BtnRunManual','ManualOutputBox',
        'BtnLoadCsv','BtnAnalyzeDemo','FpsAvgText','Fps1LowText','Fps01LowText','FrameP95Text','FrameP99Text','SamplesText','FpsChartCanvas','FpsAnalysisDetails',
        'NvStatusText','NvPowerBox','BtnApplyNvPower','BtnNvRefresh','NvRangeText',
        'BtnColorMild','BtnColorSat','BtnColorIntense','BtnColorMax','BtnColorCustom','BtnColorReset','SatSlider','ContrastSlider','BrightSlider','SatText','ContrastText','BrightText',
        'NavCrosshair','PageCrosshair','BtnXhCross','BtnXhDot','BtnXhCircle','BtnXhBoth','BtnXhRed','BtnXhWhite','BtnXhGreen','BtnXhCyan','BtnXhToggle','XhSizeSlider','XhGapSlider','XhThickSlider','XhSizeText','XhGapText','XhThickText'
    )) { $script:Ui[$name] = $window.FindName($name) }
    $script:Ui.TopBar.Add_MouseLeftButtonDown({ RootGrid_MouseLeftButtonDown $script:Ui.TopBar $_ })
    $script:Ui.WindowMinimize.Add_Click({ $script:WindowWasMaximized = ($script:Window.WindowState -eq 'Maximized'); $script:Window.WindowState = 'Minimized' })
    $script:Ui.WindowMaximize.Add_Click({
        if ($script:Window.WindowState -eq 'Maximized') {
            $script:Window.WindowState = 'Normal'
            $script:Ui.WindowMaximize.Content = '□'
            $script:Ui.WindowMaximize.ToolTip = 'На весь экран'
        } else {
            $script:Window.WindowState = 'Maximized'
            $script:Ui.WindowMaximize.Content = '❐'
            $script:Ui.WindowMaximize.ToolTip = 'Восстановить размер'
        }
    })
    $script:Ui.WindowClose.Add_Click({ Hide-ToTray })

    $Script:Tweaks = @((Load-JsonFile -Path $Script:TweaksPath).tweaks)
    # auto-update check (can be disabled via updater.json)
    Invoke-SelfUpdate
    $script:AccountName = Show-AccountWindow
    if ([string]::IsNullOrWhiteSpace($script:AccountName)) { return }
    if (-not (Get-LicenseState)) {
        if (-not (Show-LicenseWindow)) { return }
    }
    Update-AccountCard
    $Script:Profiles = @((Load-JsonFile -Path $Script:ProfilesPath).profiles)
    $script:CpuHistory = New-Object 'System.Collections.Generic.List[double]'
    $script:RamHistory = New-Object 'System.Collections.Generic.List[double]'
    $script:CurrentFrameTimes = New-Object 'System.Collections.Generic.List[double]'
    $global:NexusSuppressToggle = $false

    $cats = @('All') + @($Script:Tweaks | Select-Object -ExpandProperty category -Unique | Sort-Object)
    foreach ($c in $cats) { [void]$script:Ui.CategoryCombo.Items.Add($c) }
    $script:Ui.CategoryCombo.SelectedIndex = 0
    foreach ($e in @('PowerShell','CMD')) { [void]$script:Ui.ManualEngineCombo.Items.Add($e) }
    $script:Ui.ManualEngineCombo.SelectedIndex = 0

    $script:Ui.NavMonitor.Add_Click({ Clear-SnowCaps -Only @('NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair'); Show-Page 'PageMonitor' })
    $script:Ui.NavTweaks.Add_Click({ Clear-SnowCaps -Only @('NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair'); Show-Page 'PageTweaks' })
    $script:Ui.NavProfiles.Add_Click({ Clear-SnowCaps -Only @('NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair'); Show-Page 'PageProfiles' })
    $script:Ui.NavRust.Add_Click({ Clear-SnowCaps -Only @('NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair'); Show-Page 'PageRust' })
    $script:Ui.NavColor.Add_Click({ Clear-SnowCaps -Only @('NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair'); Show-Page 'PageColor' })
    $script:Ui.BtnColorMild.Add_Click({ Set-ColorPreset 'mild' })
    $script:Ui.BtnColorSat.Add_Click({ Set-ColorPreset 'sat' })
    $script:Ui.BtnColorIntense.Add_Click({ Set-ColorPreset 'intense' })
    $script:Ui.BtnColorMax.Add_Click({ Set-ColorPreset 'max' })
    $script:Ui.BtnColorCustom.Add_Click({ Set-ColorPreset 'custom' })
    $script:Ui.BtnColorReset.Add_Click({ Set-ColorPreset 'none' })
    foreach ($sl in @('SatSlider','ContrastSlider','BrightSlider')) {
        $script:Ui[$sl].Add_ValueChanged({ if (-not $script:ColorLoading) { $script:ColorPreset = 'custom' }; Update-ColorFromSliders })
    }
    Load-ColorSettings
    $script:Ui.NavCrosshair.Add_Click({ Clear-SnowCaps -Only @('NavMonitor','NavTweaks','NavProfiles','NavRust','NavColor','NavCrosshair'); Show-Page 'PageCrosshair' })
    $script:Ui.BtnXhCross.Add_Click({ Set-XhValue 'style' 'cross' })
    $script:Ui.BtnXhDot.Add_Click({ Set-XhValue 'style' 'dot' })
    $script:Ui.BtnXhCircle.Add_Click({ Set-XhValue 'style' 'circle' })
    $script:Ui.BtnXhBoth.Add_Click({ Set-XhValue 'style' 'both' })
    $script:Ui.BtnXhRed.Add_Click({ Set-XhValue 'color' '#FF0000' })
    $script:Ui.BtnXhWhite.Add_Click({ Set-XhValue 'color' '#FFFFFF' })
    $script:Ui.BtnXhGreen.Add_Click({ Set-XhValue 'color' '#00FF66' })
    $script:Ui.BtnXhCyan.Add_Click({ Set-XhValue 'color' '#00E5FF' })
    $script:Ui.BtnXhToggle.Add_Click({ Set-XhValue 'enabled' (-not [bool]$script:Xh.enabled) })
    $script:Ui.XhSizeSlider.Add_ValueChanged({ Set-XhValue 'size' ([int][math]::Round($script:Ui.XhSizeSlider.Value)) })
    $script:Ui.XhGapSlider.Add_ValueChanged({ Set-XhValue 'gap' ([int][math]::Round($script:Ui.XhGapSlider.Value)) })
    $script:Ui.XhThickSlider.Add_ValueChanged({ Set-XhValue 'thick' ([int][math]::Round($script:Ui.XhThickSlider.Value)) })
    $script:XhLoading = $false
    $script:XhWin = $null
    Load-XhSettings
    Update-Crosshair
    Refresh-XhUi

    $script:SearchTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:SearchTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:SearchTimer.Add_Tick({ $script:SearchTimer.Stop(); Refresh-TweaksGrid })
    $script:Ui.SearchBox.Add_TextChanged({ $script:SearchTimer.Stop(); $script:SearchTimer.Start() })
    $script:Ui.CategoryCombo.Add_SelectionChanged({ Refresh-TweaksGrid })
    $script:Ui.BtnRefresh.Add_Click({ Refresh-SystemInfo; Update-Monitor; Refresh-TweaksGrid; $script:Ui.StatusText.Text = 'Monitor refreshed' })
    $script:Ui.AccountButton.Add_Click({
        $script:Ui.AccountPopup.IsOpen = -not $script:Ui.AccountPopup.IsOpen
        $script:Ui.AccountChevron.Text = if ($script:Ui.AccountPopup.IsOpen) { '⌃' } else { '⌄' }
    })
    $script:Ui.AccountRename.Add_Click({
        Add-Type -AssemblyName Microsoft.VisualBasic
        $dlg = [Microsoft.VisualBasic.Interaction]::InputBox('Введите отображаемое имя:', 'Изменить ник', $script:Ui.AccountNameText.Text)
        if (-not [string]::IsNullOrWhiteSpace($dlg)) {
            $profile = @{ nickname = $dlg.Trim(); avatar = '' }
            try { $profile = Get-Content (Join-Path $Script:BackupsDir 'account.json') -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
            $profile.nickname = $dlg.Trim(); Save-AccountProfile $profile; Update-AccountCard
        }
        $script:Ui.AccountPopup.IsOpen = $false
    })
    $script:Ui.AccountAvatar.Add_Click({
        $pick = New-Object Microsoft.Win32.OpenFileDialog
        $pick.Filter = 'Изображения|*.png;*.jpg;*.jpeg;*.bmp;*.gif'
        if ($pick.ShowDialog() -eq $true) {
            $profile = @{ nickname = $script:Ui.AccountNameText.Text; avatar = $pick.FileName }
            try { $profile = Get-Content (Join-Path $Script:BackupsDir 'account.json') -Raw -Encoding UTF8 | ConvertFrom-Json; $profile.avatar = $pick.FileName } catch {}
            Save-AccountProfile $profile; Update-AccountCard
        }
        $script:Ui.AccountPopup.IsOpen = $false
    })
    $script:Ui.AccountLogout.Add_Click({
        $script:Ui.AccountPopup.IsOpen = $false
        try { if ($Script:AccountSessionPath) { Remove-Item $Script:AccountSessionPath -Force -ErrorAction SilentlyContinue } } catch {}
        $script:ExitRequested = $true
        $script:Window.Close()
        Start-Process (Join-Path $Script:AppRoot 'NexusOptimizer.exe') -WorkingDirectory $Script:AppRoot
    })

    $script:Ui.BtnApplyRustProfile.Add_Click({ Apply-Profile -ProfileId 'rust_esports'; Refresh-TweaksGrid })
    $script:Ui.BtnRustPriority.Add_Click({ $t = Get-TweakById 'rust_priority_high'; Apply-Tweak -Tweak $t -Engine 'PowerShell'; Refresh-TweaksGrid })
    $script:Ui.BtnRustLaunch.Add_Click({ $t = Get-TweakById 'rust_launch_options'; Apply-Tweak -Tweak $t -Engine 'PowerShell' })
    $script:Ui.BtnRustVerify.Add_Click({ $t = Get-TweakById 'rust_verify_files'; Apply-Tweak -Tweak $t -Engine 'PowerShell' })
    $script:Ui.BtnRustConfig.Add_Click({ $path = "$env:LOCALAPPDATALOW\Facepunch Studios LTD\Rust\cfg\client.cfg"; if (Test-Path $path) { Start-Process notepad.exe $path } else { [System.Windows.MessageBox]::Show("Файл не найден: $path",'NexusOptimizer','OK','Information') | Out-Null } })
    $script:Ui.BtnRustClean.Add_Click({ $t = Get-TweakById 'rust_clear_cache'; Apply-Tweak -Tweak $t -Engine 'PowerShell' })

    $script:Ui.BtnRunManual.Add_Click({
        $cmd = $script:Ui.ManualCommandBox.Text
        $eng = $script:Ui.ManualEngineCombo.SelectedItem
        if ([string]::IsNullOrWhiteSpace($cmd)) { return }
        if (-not (Confirm-Action -Title 'Run manual command' -Message "Выполнить команду?`n`nEngine: $eng`n`n$cmd")) { return }
        $r = Invoke-NexusCommand -Command $cmd -Engine $eng
        $script:Ui.ManualOutputBox.Text = $r.Output
        Add-HistoryRecord -Record ([ordered]@{timestamp=(Get-Date -Format 'o');tweakId='manual_command';name='Manual command';category='Manual';action='run';applyCommand=$cmd;rollbackCommand='';checkCommand='';result=$r.Output;exitCode=$r.ExitCode;rolledBack=$false})
        Refresh-BackupsGrid
    })
    $script:Ui.BtnStartOptimize.Add_Click({ Show-Page 'PageTweaks' })
    $script:Ui.BtnOpenGraphics.Add_Click({ Start-Process 'ms-settings:display-advancedgraphics' })
    $script:Ui.BtnOpenPower.Add_Click({ Start-Process 'powercfg.cpl' })
    $script:Ui.BtnRestorePoint.Add_Click({ $t = Get-TweakById 'safe_restore_point'; Apply-Tweak -Tweak $t -Engine 'PowerShell' })

    $script:Ui.BtnLoadCsv.Add_Click({ Load-FpsCsvDialog })
    $script:Ui.BtnAnalyzeDemo.Add_Click({ Load-DemoFrameTimes })
    $script:Ui.BtnNvRefresh.Add_Click({ Refresh-NvidiaUi })
    $script:Ui.BtnApplyNvPower.Add_Click({
        $v = 0
        if ([int]::TryParse($script:Ui.NvPowerBox.Text, [ref]$v)) { Apply-NvidiaPowerLimit -Watts $v } else { [System.Windows.MessageBox]::Show('Введите число ватт.','NexusOptimizer','OK','Warning') | Out-Null }
    })

    Refresh-SystemInfo
    Refresh-TweaksGrid
    Render-Profiles
    Refresh-NvidiaUi
    Load-DemoFrameTimes
    Update-Monitor
    Show-Page 'PageMonitor'
    $script:Ui.StatusText.Text = 'v' + $Script:AppVersion + '  •  Ready'
    Write-Log "NexusOptimizer started. v$($Script:AppVersion). Tweaks loaded: $($Script:Tweaks.Count). Admin=$(Test-IsAdmin)"

    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation(0,1,[TimeSpan]::FromMilliseconds(700))
    $script:Ui.RootGrid.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
    $bgFile = Join-Path $Script:AppRoot 'background.jpg'
    if (Test-Path $bgFile) {
        $bgImg = New-Object System.Windows.Media.Imaging.BitmapImage
        $bgImg.BeginInit(); $bgImg.CacheOption = 'OnLoad'; $bgImg.UriSource = [Uri]$bgFile; $bgImg.EndInit()
        $script:Ui.BgImage.Source = $bgImg
    }
    Start-Snow
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(2)
    $timer.Add_Tick({
        try {
            if ($script:Ui.PageMonitor.Visibility -eq 'Visible') { Update-Monitor }
            $script:Ui.ClockText.Text = (Get-Date -Format 'HH:mm:ss  dd.MM.yyyy')
        } catch {
            Write-Log ("Timer error: " + $_.Exception.Message + "`n" + $_.ScriptStackTrace) 'WARN'
        }
    })
    $timer.Start()

    $script:Ui.ClockText.Text = (Get-Date -Format 'HH:mm:ss  dd.MM.yyyy')
    $script:MonitorTimer = $timer
    $window.Add_Closed({ $script:MonitorTimer.Stop(); Stop-ColorCorrection; if ($script:TrayIcon) { $script:TrayIcon.Visible = $false; $script:TrayIcon.Dispose() }; [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() })
    $script:Window = $window
    $window.Add_LocationChanged({ Register-WindowMove })
    $window.Add_StateChanged({ if ($script:Window.WindowState -eq 'Minimized') { Hide-ToTray } })
    $window.Add_Closing({ param($s, $e) if (-not $script:ExitRequested) { $e.Cancel = $true; Hide-ToTray } })
    Initialize-Tray
    Show-MainWindow
    $script:ShowTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ShowTimer.Interval = [TimeSpan]::FromMilliseconds(500)
    $script:ShowTimer.Add_Tick({ if ($script:ShowEvent.WaitOne(0)) { Show-MainWindow } })
    $script:ShowTimer.Start()
    [System.Windows.Threading.Dispatcher]::Run()
}

try {
    Start-App
} catch {
    $err = $_
    $msg = ''
    try { $msg = ($err | Out-String) } catch {}
    if (-not $msg -or [string]::IsNullOrWhiteSpace([string]$msg)) { try { $msg = [string]$err.Exception.Message } catch {} }
    if (-not $msg -or [string]::IsNullOrWhiteSpace([string]$msg)) { try { $msg = [string]$err.ToString() } catch {} }
    if (-not $msg -or [string]::IsNullOrWhiteSpace([string]$msg)) { $msg = 'Unknown fatal error (no details from PowerShell).' }
    $details = [string]$msg
    try { if ($err.ScriptStackTrace) { $details += "

Stack:
" + $err.ScriptStackTrace } } catch {}
    try { if ($err.Exception -and $err.Exception.ToString() -and ($details -notlike '*' + $err.Exception.ToString() + '*')) { $details += "

Exception:
" + $err.Exception.ToString() } } catch {}
    try { Write-Log $details 'FATAL' } catch {}
    try { [IO.File]::AppendAllText((Join-Path $env:TEMP 'NexusOptimizer_fatal.log'), ((Get-Date -Format o) + "
" + $details + "
---
")) } catch {}
    try { [System.Windows.MessageBox]::Show($details, 'NexusOptimizer - Fatal Error', 'OK', 'Error') | Out-Null } catch {
        try { Add-Type -AssemblyName System.Windows.Forms | Out-Null; [System.Windows.Forms.MessageBox]::Show($details, 'NexusOptimizer - Fatal Error', 'OK', 'Error') | Out-Null } catch {}
    }
}
