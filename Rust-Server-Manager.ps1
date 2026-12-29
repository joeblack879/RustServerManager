<#
.SYNOPSIS
    All-in-One Rust Dedicated Server Manager (WPF)
.DESCRIPTION
    Complete, portable Windows PowerShell + WPF manager for Rust Dedicated Server
    with built-in SteamCMD installer, Vanilla / Oxide (uMod) / Carbon switcher,
    live WebRCON console & player management, map/wipe/backup tools, and Windows Firewall setup.
#>

#Requires -Version 5.1

param(
    [switch]$HeadlessTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure STA apartment state for WPF
if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$PSCommandPath`"")
    if ($HeadlessTest) { $argList += '-HeadlessTest' }
    Start-Process powershell.exe -ArgumentList $argList
    exit
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.IO.Compression.FileSystem

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ============================================================================
# PORTABLE PATHS & CONSTANTS
# ============================================================================
$Script:BaseDir       = $PSScriptRoot
$Script:SettingsFile  = Join-Path $Script:BaseDir 'manager-settings.json'
$Script:CrashLogFile  = Join-Path $Script:BaseDir 'manager-crash.log'

function Write-CrashLog {
    param(
        [string]$Context = 'Unhandled',
        [object]$ErrorObject = $null
    )
    try {
        $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
        $msg = ''
        $stack = ''
        if ($ErrorObject -is [System.Management.Automation.ErrorRecord]) {
            $msg = $ErrorObject.Exception.Message
            $stack = ($ErrorObject.ScriptStackTrace + [Environment]::NewLine + $ErrorObject.Exception.StackTrace).Trim()
        } elseif ($ErrorObject -is [System.Exception]) {
            $msg = $ErrorObject.Message
            $stack = [string]$ErrorObject.StackTrace
        } elseif ($null -ne $ErrorObject) {
            $msg = [string]$ErrorObject
        }
        $nl = [Environment]::NewLine
        $entry = "[$ts] [$Context] $msg$nl$stack$nl---$nl"
        [System.IO.File]::AppendAllText($Script:CrashLogFile, $entry, [System.Text.Encoding]::UTF8)
    } catch { }
}

function Get-SafeProp {
    param(
        $Object,
        [string]$Name,
        $Default = $null
    )
    if ($null -eq $Object -or [string]::IsNullOrEmpty($Name)) { return $Default }
    if ($Object -is [System.Array]) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            $v = $Object[$Name]
            if ($null -ne $v) { return $v }
        }
        return $Default
    }
    try {
        $prop = $Object.PSObject.Properties[$Name]
        if ($null -ne $prop -and $null -ne $prop.Value) {
            return $prop.Value
        }
    } catch { }
    return $Default
}

try {
    [System.AppDomain]::CurrentDomain.add_UnhandledException({
        param($sender, $e)
        Write-CrashLog -Context 'AppDomain.UnhandledException' -ErrorObject $e.ExceptionObject
    })
} catch { }
$Script:SteamCmdUrl   = 'https://steamcdn-a.akamaihd.net/client/installer/steamcmd.zip'
$Script:OxideUrl      = 'https://github.com/OxideMod/Oxide.Rust/releases/latest/download/Oxide.Rust.zip'
$Script:CarbonUrl     = 'https://github.com/CarbonCommunity/Carbon.Core/releases/latest/download/Carbon.Windows.Release.zip'

function New-StrongPassword {
    param([int]$Length = 20)
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] $Length
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) {
        [void]$sb.Append($chars[$b % $chars.Length])
    }
    return $sb.ToString()
}

function Resolve-ManagerPath {
    param([string]$PathValue)
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return $Script:BaseDir }
    if ([System.IO.Path]::IsPathRooted($PathValue)) { return $PathValue }
    return [System.IO.Path]::GetFullPath((Join-Path $Script:BaseDir $PathValue))
}

function Get-DefaultSettings {
    $randSeed = Get-Random -Minimum 10000 -Maximum 2147483647
    return [ordered]@{
        SteamCmdDir      = '.\steamcmd'
        ServerDir        = '.\server'
        BackupsDir       = '.\backups'
        Identity         = 'my_rust_server'
        Hostname         = 'My Rust Server'
        Description      = 'A Rust server for friends. Welcome!'
        HeaderImage      = ''
        ServerUrl        = ''
        MaxPlayers       = 10
        GamePort         = 28015
        RconPort         = 28016
        QueryPort        = 28017
        AppPort          = 28082
        RconPassword     = (New-StrongPassword -Length 20)
        Seed             = $randSeed
        WorldSize        = 3000
        PvE              = $false
        DecayScale       = '0.25'
        DecayUpkeep      = $true
        SaveInterval     = 300
        ExtraArgs        = ''
        NetworkMode      = 'Private'
        NoRespawnCooldown = $false
    }
}

function Load-Settings {
    $defaults = Get-DefaultSettings
    if (Test-Path $Script:SettingsFile) {
        try {
            $raw = Get-Content -LiteralPath $Script:SettingsFile -Raw -Encoding UTF8
            $loaded = $raw | ConvertFrom-Json
            foreach ($k in @($defaults.Keys)) {
                $prop = $loaded.PSObject.Properties[$k]
                if ($null -ne $prop -and $null -ne $prop.Value) {
                    $defaults[$k] = $prop.Value
                }
            }
            if ([string]::IsNullOrWhiteSpace([string]$defaults.RconPassword) -or [string]$defaults.RconPassword -eq 'CHANGE_ME') {
                $defaults.RconPassword = New-StrongPassword -Length 20
            }
        } catch {
            # Fall back to defaults on corrupt JSON
        }
    }
    $Script:Settings = $defaults
    Save-Settings | Out-Null
}

function Save-Settings {
    try {
        $json = $Script:Settings | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText($Script:SettingsFile, $json, [System.Text.Encoding]::UTF8)
        return $true
    } catch {
        return $false
    }
}

Load-Settings

# ============================================================================
# SHARED STATE & BACKGROUND RUNSPACE HELPERS
# ============================================================================
$Script:InstallState = [hashtable]::Synchronized(@{
    Busy       = $false
    StatusText = 'Idle'
    LogQueue   = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    Completed  = $false
    Success    = $true
    LastAction = ''
})

$Script:RconState = [hashtable]::Synchronized(@{
    Connected     = $false
    StopRequested = $false
    TargetUrl     = ''
    ServerRunning = $false
    SendQueue     = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    LogQueue      = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    ReplyQueue    = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    ServerInfo    = $null
    PlayerList    = @()
    LastInfoAt    = [DateTime]::MinValue
    LastError     = ''
})

$Script:RconRunspace = $null
$Script:RconPowerShell = $null
$Script:RconAsync = $null
$Script:ActiveInstallRS = $null
$Script:ActiveInstallPS = $null
$Script:ActiveInstallAsync = $null
$Script:ServerStartTime = $null
$Script:ShowRconPass = $false
$Script:NextCmdId = 2000
$Script:PendingCommandLabels = @{}
$Script:SpawnCatalog = @()
$Script:SpawnHistory = New-Object System.Collections.ArrayList
$Script:SpawnLastPlayerSig = ''
$Script:MapPreviewMode = 'icons'
$Script:MapPreviewLastImage = $null
$Script:MapPreviewLastMeta = @{ WorldSize = 0; Seed = 0; Mode = 'icons'; FilePath = ''; RustMapsUrl = '' }
$Script:MapPreviewPopout = $null
$Script:MapPreviewSuppressCombo = $false
$Script:ActiveMapRS = $null
$Script:ActiveMapPS = $null
$Script:ActiveMapAsync = $null
$Script:MapPreviewState = [hashtable]::Synchronized(@{
    RequestId = 0
    Busy      = $false
    Completed = $false
    Result    = $null
})

$Script:VerifiedMapSeeds = @(
    @{ WorldSize = 2500; Seed = 1337;   Label = '2500 Small — Seed 1337' }
    @{ WorldSize = 2500; Seed = 12345;  Label = '2500 Small — Seed 12345' }
    @{ WorldSize = 2500; Seed = 1;      Label = '2500 Small — Seed 1' }
    @{ WorldSize = 2500; Seed = 3;      Label = '2500 Small — Seed 3' }
    @{ WorldSize = 2500; Seed = 5;      Label = '2500 Small — Seed 5' }
    @{ WorldSize = 3000; Seed = 1337;   Label = '3000 Medium — Seed 1337' }
    @{ WorldSize = 3000; Seed = 12345;  Label = '3000 Medium — Seed 12345' }
    @{ WorldSize = 3000; Seed = 1;      Label = '3000 Medium — Seed 1' }
    @{ WorldSize = 3000; Seed = 2;      Label = '3000 Medium — Seed 2' }
    @{ WorldSize = 3000; Seed = 3;      Label = '3000 Medium — Seed 3' }
    @{ WorldSize = 3000; Seed = 5;      Label = '3000 Medium — Seed 5' }
    @{ WorldSize = 3000; Seed = 10;     Label = '3000 Medium — Seed 10' }
    @{ WorldSize = 3000; Seed = 1111;   Label = '3000 Medium — Seed 1111' }
    @{ WorldSize = 3000; Seed = 123456; Label = '3000 Medium — Seed 123456' }
    @{ WorldSize = 3500; Seed = 1337;   Label = '3500 Standard — Seed 1337' }
    @{ WorldSize = 3500; Seed = 12345;  Label = '3500 Standard — Seed 12345' }
    @{ WorldSize = 3500; Seed = 100000; Label = '3500 Standard — Seed 100000' }
    @{ WorldSize = 3500; Seed = 1234;   Label = '3500 Standard — Seed 1234' }
    @{ WorldSize = 3500; Seed = 1;      Label = '3500 Standard — Seed 1' }
    @{ WorldSize = 4000; Seed = 1337;   Label = '4000 Large — Seed 1337' }
    @{ WorldSize = 4000; Seed = 12345;  Label = '4000 Large — Seed 12345' }
    @{ WorldSize = 4000; Seed = 1234;   Label = '4000 Large — Seed 1234' }
    @{ WorldSize = 4000; Seed = 1;      Label = '4000 Large — Seed 1' }
)

function Enqueue-InstallLog {
    param([string]$Message)
    $ts = (Get-Date).ToString('HH:mm:ss')
    $Script:InstallState.LogQueue.Enqueue("[$ts] $Message")
}

function Enqueue-ConsoleLog {
    param([string]$Message)
    $ts = (Get-Date).ToString('HH:mm:ss')
    $Script:RconState.LogQueue.Enqueue("[$ts] $Message")
}

function Get-DetectedFramework {
    param([string]$ServerDir)
    if ([string]::IsNullOrWhiteSpace($ServerDir) -or -not (Test-Path $ServerDir)) {
        return 'Not Installed'
    }
    $exe = Join-Path $ServerDir 'RustDedicated.exe'
    if (-not (Test-Path $exe)) {
        return 'Not Installed'
    }
    $carbonDll = Join-Path $ServerDir 'carbon\managed\Carbon.dll'
    $winhttp   = Join-Path $ServerDir 'winhttp.dll'
    $doorstop  = Join-Path $ServerDir 'doorstop_config.ini'
    if ((Test-Path $carbonDll) -and (Test-Path $winhttp)) {
        $doorstopEnabled = $true
        if (Test-Path $doorstop) {
            $dText = Get-Content -LiteralPath $doorstop -Raw -ErrorAction SilentlyContinue
            if ($dText -match '(?im)^\s*enabled\s*=\s*false') {
                $doorstopEnabled = $false
            }
        }
        if ($doorstopEnabled) { return 'Carbon' }
    }
    $oxideDll = Join-Path $ServerDir 'RustDedicated_Data\Managed\Oxide.Core.dll'
    if (Test-Path $oxideDll) {
        return 'Oxide'
    }
    return 'Vanilla'
}

function Get-RustServerProcess {
    $serverDir = Resolve-ManagerPath $Script:Settings.ServerDir
    $targetExe = Join-Path $serverDir 'RustDedicated.exe'
    $procs = @(Get-Process -Name 'RustDedicated' -ErrorAction SilentlyContinue)
    foreach ($p in $procs) {
        try {
            if ($p.Path -and ($p.Path -ieq $targetExe)) {
                return $p
            }
        } catch { }
    }
    if ($procs.Count -gt 0) { return $procs[0] }
    return $null
}

function Get-NetworkAddresses {
    $lanIp = '127.0.0.1'
    $tailscaleIp = ''
    try {
        $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object {
                $_.OperationalStatus -eq 'Up' -and
                $_.NetworkInterfaceType -ne 'Loopback' -and
                $_.NetworkInterfaceType -ne 'Tunnel'
            }
        foreach ($nic in $nics) {
            $props = $nic.GetIPProperties()
            foreach ($ua in $props.UnicastAddresses) {
                if ($ua.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    $ipStr = $ua.Address.IPAddressToString
                    if ($nic.Name -match 'Tailscale' -or $nic.Description -match 'Tailscale' -or $ipStr -match '^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.') {
                        if (-not $tailscaleIp) { $tailscaleIp = $ipStr }
                    } elseif ($ipStr -notmatch '^169\.254\.' -and $ipStr -ne '127.0.0.1') {
                        if ($lanIp -eq '127.0.0.1') { $lanIp = $ipStr }
                    }
                }
            }
        }
    } catch { }
    return @{
        Lan       = $lanIp
        Tailscale = $tailscaleIp
        Localhost = '127.0.0.1'
    }
}

# ============================================================================
# WPF XAML LAYOUT
# ============================================================================
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Rust Dedicated Server Manager"
        Width="1240" Height="870"
        MinWidth="1120" MinHeight="780"
        WindowStartupLocation="CenterScreen"
        Background="#12151C"
        Foreground="#E5E7EB"
        FontFamily="Segoe UI">

  <Window.Resources>
    <Style x:Key="CardBorder" TargetType="Border">
      <Setter Property="Background" Value="#1B202B"/>
      <Setter Property="BorderBrush" Value="#2A3142"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Padding" Value="14"/>
    </Style>

    <Style x:Key="SectionTitle" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#F3F4F6"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,0,0,10"/>
    </Style>

    <Style x:Key="FieldLabel" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#9CA3AF"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Margin" Value="0,0,0,4"/>
    </Style>

    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#12151C"/>
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="BorderBrush" Value="#2A3142"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="8,6"/>
      <Setter Property="CaretBrush" Value="#E05A3A"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}"
                    CornerRadius="6">
              <ScrollViewer x:Name="PART_ContentHost" Margin="0"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ComboBoxItem">
      <Setter Property="Background" Value="#1B202B"/>
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="Padding" Value="8,5"/>
      <Style.Triggers>
        <Trigger Property="IsHighlighted" Value="True">
          <Setter Property="Background" Value="#2D3748"/>
          <Setter Property="Foreground" Value="#FFFFFF"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>

    <Style x:Key="BaseBtn" TargetType="Button">
      <Setter Property="Background" Value="#252C3A"/>
      <Setter Property="BorderBrush" Value="#343D52"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="13,7"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd"
                    Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}"
                    CornerRadius="6"
                    Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Opacity" Value="0.88"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Opacity" Value="0.75"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Opacity" Value="0.42"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="GreenBtn" TargetType="Button" BasedOn="{StaticResource BaseBtn}">
      <Setter Property="Background" Value="#22C55E"/>
      <Setter Property="BorderBrush" Value="#22C55E"/>
      <Setter Property="Foreground" Value="#06210F"/>
    </Style>

    <Style x:Key="RedBtn" TargetType="Button" BasedOn="{StaticResource BaseBtn}">
      <Setter Property="Background" Value="#EF4444"/>
      <Setter Property="BorderBrush" Value="#EF4444"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
    </Style>

    <Style x:Key="BlueBtn" TargetType="Button" BasedOn="{StaticResource BaseBtn}">
      <Setter Property="Background" Value="#3B82F6"/>
      <Setter Property="BorderBrush" Value="#3B82F6"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
    </Style>

    <Style x:Key="RustBtn" TargetType="Button" BasedOn="{StaticResource BaseBtn}">
      <Setter Property="Background" Value="#E05A3A"/>
      <Setter Property="BorderBrush" Value="#E05A3A"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
    </Style>

    <Style x:Key="AmberBtn" TargetType="Button" BasedOn="{StaticResource BaseBtn}">
      <Setter Property="Background" Value="#DE9B35"/>
      <Setter Property="BorderBrush" Value="#DE9B35"/>
      <Setter Property="Foreground" Value="#1A1206"/>
    </Style>

    <Style TargetType="TabControl">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="0"/>
    </Style>

    <Style TargetType="TabItem">
      <Setter Property="Foreground" Value="#9CA3AF"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="16,9"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TabItem">
            <Border x:Name="tabBd" Background="#1B202B" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="7" Padding="{TemplateBinding Padding}">
              <ContentPresenter ContentSource="Header" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="tabBd" Property="Background" Value="#E05A3A"/>
                <Setter TargetName="tabBd" Property="BorderBrush" Value="#E05A3A"/>
                <Setter Property="Foreground" Value="#FFFFFF"/>
              </Trigger>
              <MultiTrigger>
                <MultiTrigger.Conditions>
                  <Condition Property="IsMouseOver" Value="True"/>
                  <Condition Property="IsSelected" Value="False"/>
                </MultiTrigger.Conditions>
                <Setter TargetName="tabBd" Property="Background" Value="#252C3A"/>
                <Setter Property="Foreground" Value="#E5E7EB"/>
              </MultiTrigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="DataGrid">
      <Setter Property="Background" Value="#12151C"/>
      <Setter Property="Foreground" Value="#E5E7EB"/>
      <Setter Property="BorderBrush" Value="#2A3142"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="RowBackground" Value="#161A23"/>
      <Setter Property="AlternatingRowBackground" Value="#1B202B"/>
      <Setter Property="GridLinesVisibility" Value="Horizontal"/>
      <Setter Property="HorizontalGridLinesBrush" Value="#252C3A"/>
      <Setter Property="HeadersVisibility" Value="Column"/>
      <Setter Property="AutoGenerateColumns" Value="False"/>
      <Setter Property="IsReadOnly" Value="True"/>
      <Setter Property="SelectionMode" Value="Single"/>
      <Setter Property="CanUserAddRows" Value="False"/>
      <Setter Property="CanUserDeleteRows" Value="False"/>
      <Setter Property="RowHeight" Value="30"/>
      <Setter Property="FontSize" Value="12.5"/>
    </Style>

    <Style TargetType="DataGridColumnHeader">
      <Setter Property="Background" Value="#1F2633"/>
      <Setter Property="Foreground" Value="#9CA3AF"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="10,7"/>
      <Setter Property="BorderBrush" Value="#2A3142"/>
      <Setter Property="BorderThickness" Value="0,0,1,1"/>
    </Style>

    <Style TargetType="DataGridCell">
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="10,4"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Style.Triggers>
        <Trigger Property="IsSelected" Value="True">
          <Setter Property="Background" Value="#2D3A52"/>
          <Setter Property="Foreground" Value="#FFFFFF"/>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>

  <Grid Margin="16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- HEADER BAR -->
    <Border Grid.Row="0" Style="{StaticResource CardBorder}" Margin="0,0,0,12" Padding="14,10">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Border Width="10" Height="32" Background="#E05A3A" CornerRadius="4" Margin="0,0,12,0"/>
          <StackPanel>
            <TextBlock Text="RUST DEDICATED SERVER MANAGER" FontSize="17" FontWeight="Bold" Foreground="#F9FAFB"/>
            <TextBlock x:Name="TxtHeaderSubtitle" Text="Portable All-in-One Package  |  Vanilla / Oxide (uMod) / Carbon" FontSize="11.5" Foreground="#9CA3AF"/>
          </StackPanel>
        </StackPanel>

        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
          <Border x:Name="BadgeStatus" Background="#374151" CornerRadius="6" Padding="12,5" Margin="0,0,8,0">
            <TextBlock x:Name="TxtStatusBadge" Text="STOPPED" FontWeight="Bold" FontSize="12" Foreground="#F3F4F6"/>
          </Border>
          <Border x:Name="BadgeFramework" Background="#252C3A" BorderBrush="#343D52" BorderThickness="1" CornerRadius="6" Padding="12,5" Margin="0,0,8,0">
            <TextBlock x:Name="TxtFrameworkBadge" Text="Framework: Checking..." FontWeight="SemiBold" FontSize="12" Foreground="#E5E7EB"/>
          </Border>
          <Border x:Name="BadgeRcon" Background="#252C3A" BorderBrush="#343D52" BorderThickness="1" CornerRadius="6" Padding="12,5">
            <TextBlock x:Name="TxtRconBadge" Text="WebRCON: Disconnected" FontWeight="SemiBold" FontSize="12" Foreground="#9CA3AF"/>
          </Border>
        </StackPanel>
      </Grid>
    </Border>

    <!-- MAIN TABS -->
    <TabControl x:Name="MainTabs" Grid.Row="1">

      <!-- TAB 1: DASHBOARD & LIVE CONTROLS -->
      <TabItem Header="Dashboard &amp; Controls">
        <ScrollViewer VerticalScrollBarVisibility="Auto" Margin="0,10,0,0">
          <StackPanel>
            <Border Style="{StaticResource CardBorder}" Margin="0,0,0,12">
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <WrapPanel VerticalAlignment="Center">
                  <Button x:Name="BtnStartServer" Content="Start Server" Style="{StaticResource GreenBtn}" Margin="0,0,8,0"/>
                  <Button x:Name="BtnStopServer" Content="Stop Server" Style="{StaticResource RedBtn}" Margin="0,0,8,0"/>
                  <Button x:Name="BtnRestartServer" Content="Restart" Style="{StaticResource AmberBtn}" Margin="0,0,8,0"/>
                  <Button x:Name="BtnSaveWorld" Content="Save World" Style="{StaticResource BlueBtn}" Margin="0,0,8,0"/>
                  <Button x:Name="BtnOpenServerFolder" Content="Open Server Folder" Style="{StaticResource BaseBtn}"/>
                </WrapPanel>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                  <TextBlock x:Name="TxtPidUptime" Text="PID: --  |  Uptime: --" Foreground="#9CA3AF" FontSize="12.5" VerticalAlignment="Center"/>
                </StackPanel>
              </Grid>
            </Border>

            <Grid Margin="0,0,0,12">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="*"/>
              </Grid.ColumnDefinitions>

              <Border Grid.Column="0" Style="{StaticResource CardBorder}" Margin="0,0,10,0">
                <StackPanel>
                  <TextBlock Text="PLAYERS ONLINE" FontSize="11" FontWeight="SemiBold" Foreground="#9CA3AF"/>
                  <TextBlock x:Name="TxtStatPlayers" Text="0 / 10" FontSize="26" FontWeight="Bold" Foreground="#22C55E" Margin="0,4,0,0"/>
                </StackPanel>
              </Border>

              <Border Grid.Column="1" Style="{StaticResource CardBorder}" Margin="0,0,10,0">
                <StackPanel>
                  <TextBlock Text="SERVER FPS" FontSize="11" FontWeight="SemiBold" Foreground="#9CA3AF"/>
                  <TextBlock x:Name="TxtStatFps" Text="--" FontSize="26" FontWeight="Bold" Foreground="#3B82F6" Margin="0,4,0,0"/>
                </StackPanel>
              </Border>

              <Border Grid.Column="2" Style="{StaticResource CardBorder}" Margin="0,0,10,0">
                <StackPanel>
                  <TextBlock Text="ENTITY COUNT" FontSize="11" FontWeight="SemiBold" Foreground="#9CA3AF"/>
                  <TextBlock x:Name="TxtStatEntities" Text="--" FontSize="26" FontWeight="Bold" Foreground="#DE9B35" Margin="0,4,0,0"/>
                </StackPanel>
              </Border>

              <Border Grid.Column="3" Style="{StaticResource CardBorder}">
                <StackPanel>
                  <TextBlock Text="MEMORY USAGE" FontSize="11" FontWeight="SemiBold" Foreground="#9CA3AF"/>
                  <TextBlock x:Name="TxtStatMemory" Text="-- MB" FontSize="26" FontWeight="Bold" Foreground="#E05A3A" Margin="0,4,0,0"/>
                </StackPanel>
              </Border>
            </Grid>

            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="*"/>
              </Grid.ColumnDefinitions>

              <Border Grid.Column="0" Style="{StaticResource CardBorder}" Margin="0,0,10,0">
                <StackPanel>
                  <TextBlock Text="Quick Join Commands (Press F1 in Rust)" Style="{StaticResource SectionTitle}"/>

                  <TextBlock Text="LAN Network" Style="{StaticResource FieldLabel}"/>
                  <Grid Margin="0,0,0,10">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBox x:Name="TxtJoinLan" IsReadOnly="True" FontFamily="Consolas"/>
                    <Button x:Name="BtnCopyLan" Grid.Column="1" Content="Copy" Style="{StaticResource BaseBtn}" Margin="8,0,0,0"/>
                  </Grid>

                  <TextBlock Text="Tailscale VPN (Remote)" Style="{StaticResource FieldLabel}"/>
                  <Grid Margin="0,0,0,10">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBox x:Name="TxtJoinTailscale" IsReadOnly="True" FontFamily="Consolas"/>
                    <Button x:Name="BtnCopyTailscale" Grid.Column="1" Content="Copy" Style="{StaticResource BaseBtn}" Margin="8,0,0,0"/>
                  </Grid>

                  <TextBlock Text="Localhost (Same PC)" Style="{StaticResource FieldLabel}"/>
                  <Grid>
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBox x:Name="TxtJoinLocal" IsReadOnly="True" FontFamily="Consolas"/>
                    <Button x:Name="BtnCopyLocal" Grid.Column="1" Content="Copy" Style="{StaticResource BaseBtn}" Margin="8,0,0,0"/>
                  </Grid>
                </StackPanel>
              </Border>

              <Border Grid.Column="1" Style="{StaticResource CardBorder}">
                <StackPanel>
                  <TextBlock Text="Quick World Actions (via WebRCON)" Style="{StaticResource SectionTitle}"/>

                  <TextBlock Text="Time of Day" Style="{StaticResource FieldLabel}"/>
                  <WrapPanel Margin="0,0,0,10">
                    <Button x:Name="BtnTimeDawn" Content="Dawn (07:00)" Style="{StaticResource BaseBtn}" Margin="0,0,6,6"/>
                    <Button x:Name="BtnTimeNoon" Content="Noon (12:00)" Style="{StaticResource BaseBtn}" Margin="0,0,6,6"/>
                    <Button x:Name="BtnTimeSunset" Content="Sunset (19:00)" Style="{StaticResource BaseBtn}" Margin="0,0,6,6"/>
                    <Button x:Name="BtnTimeMidnight" Content="Midnight (00:00)" Style="{StaticResource BaseBtn}" Margin="0,0,0,6"/>
                  </WrapPanel>

                  <TextBlock Text="Weather &amp; World Events" Style="{StaticResource FieldLabel}"/>
                  <WrapPanel Margin="0,0,0,10">
                    <Button x:Name="BtnWeatherClear" Content="Clear" Style="{StaticResource BaseBtn}" Margin="0,0,6,6"/>
                    <Button x:Name="BtnWeatherRain" Content="Rain" Style="{StaticResource BaseBtn}" Margin="0,0,6,6"/>
                    <Button x:Name="BtnWeatherFog" Content="Fog" Style="{StaticResource BaseBtn}" Margin="0,0,12,6"/>
                    <Button x:Name="BtnCallAirdrop" Content="Call Airdrop" Style="{StaticResource AmberBtn}" Margin="0,0,6,6"/>
                    <Button x:Name="BtnCallHeli" Content="Call Patrol Heli" Style="{StaticResource RustBtn}" Margin="0,0,6,6"/>
                    <Button x:Name="BtnCallCargoShip" Content="Call Cargo Ship" Style="{StaticResource BlueBtn}" Margin="0,0,6,6"/>
                    <Button x:Name="BtnCallChinook" Content="Call Chinook" Style="{StaticResource BaseBtn}" Margin="0,0,0,6"/>
                  </WrapPanel>

                  <TextBlock Text="Bed &amp; Sleeping Bag Respawn Cooldown" Style="{StaticResource FieldLabel}" Margin="0,6,0,2"/>
                  <WrapPanel Margin="0,0,0,4">
                    <CheckBox x:Name="ChkNoRespawnCooldown" Content="No respawn cooldown (bags &amp; beds)" Foreground="#E5E7EB" VerticalAlignment="Center" Margin="0,0,12,4" ToolTip="Sets server.respawntimeadditionbag and server.respawntimeadditionbed to -10000 so newly started bag/bed cooldowns are zero. Saved to server.cfg so it survives restarts."/>
                    <Button x:Name="BtnResetRespawnTimers" Content="Reset Respawn Timers" Style="{StaticResource AmberBtn}" Margin="0,0,0,4" ToolTip="Vanilla Rust can only reset bag timers for the player who types debug.resetsleepingbagtimers in their own F1 console. Click for details."/>
                  </WrapPanel>
                  <TextBlock x:Name="TxtRespawnStatus" Text="Vanilla reset command: press F1 in game and type debug.resetsleepingbagtimers (resets your own bags and beds)." Foreground="#9CA3AF" FontSize="11.5" TextWrapping="Wrap" Margin="0,0,0,10"/>
                  <TextBlock Text="Broadcast Message to Server" Style="{StaticResource FieldLabel}"/>
                  <Grid>
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBox x:Name="TxtBroadcastMsg"/>
                    <Button x:Name="BtnSendBroadcast" Grid.Column="1" Content="Broadcast" Style="{StaticResource BlueBtn}" Margin="8,0,0,0"/>
                  </Grid>
                </StackPanel>
              </Border>
            </Grid>
          </StackPanel>
        </ScrollViewer>
      </TabItem>

      <!-- TAB 2: CONSOLE & PLAYERS -->
      <TabItem Header="Console &amp; Players">
        <Grid Margin="0,10,0,0">
          <Grid.RowDefinitions>
            <RowDefinition Height="1.35*"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>

          <Border Grid.Row="0" Style="{StaticResource CardBorder}" Margin="0,0,0,10">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>

              <Grid Grid.Row="0" Margin="0,0,0,8">
                <TextBlock Text="Live WebRCON Console" Style="{StaticResource SectionTitle}" Margin="0"/>
                <Button x:Name="BtnClearConsole" Content="Clear Console" Style="{StaticResource BaseBtn}" HorizontalAlignment="Right" Padding="10,4"/>
              </Grid>

              <TextBox x:Name="TxtConsoleLog" Grid.Row="1"
                       IsReadOnly="True"
                       TextWrapping="Wrap"
                       VerticalScrollBarVisibility="Auto"
                       FontFamily="Consolas" FontSize="12"
                       Background="#0D1017" Foreground="#D1D5DB"
                       Margin="0,0,0,8"/>

              <Grid Grid.Row="2">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBox x:Name="TxtConsoleInput" FontFamily="Consolas"/>
                <Button x:Name="BtnSendConsole" Grid.Column="1" Content="Send Command" Style="{StaticResource RustBtn}" Margin="8,0,0,0"/>
              </Grid>
            </Grid>
          </Border>

          <Border Grid.Row="1" Style="{StaticResource CardBorder}">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>

              <Grid Grid.Row="0" Margin="0,0,0,8">
                <TextBlock Text="Online Players" Style="{StaticResource SectionTitle}" Margin="0" VerticalAlignment="Center"/>
                <WrapPanel HorizontalAlignment="Right">
                  <Button x:Name="BtnRefreshPlayers" Content="Refresh" Style="{StaticResource BaseBtn}" Margin="0,0,6,0" Padding="10,5"/>
                  <Button x:Name="BtnKickPlayer" Content="Kick" Style="{StaticResource AmberBtn}" Margin="0,0,6,0" Padding="10,5"/>
                  <Button x:Name="BtnBanPlayer" Content="Ban" Style="{StaticResource RedBtn}" Margin="0,0,6,0" Padding="10,5"/>
                  <Button x:Name="BtnMakeOwner" Content="Make Owner/Admin" Style="{StaticResource GreenBtn}" Margin="0,0,6,0" Padding="10,5"/>
                  <Button x:Name="BtnSayPlayers" Content="Say to Server" Style="{StaticResource BlueBtn}" Padding="10,5"/>
                </WrapPanel>
              </Grid>

              <DataGrid x:Name="GridPlayers" Grid.Row="1">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="SteamID" Binding="{Binding SteamID}" Width="170"/>
                  <DataGridTextColumn Header="Name" Binding="{Binding DisplayName}" Width="*"/>
                  <DataGridTextColumn Header="Ping" Binding="{Binding Ping}" Width="80"/>
                  <DataGridTextColumn Header="Health" Binding="{Binding Health}" Width="90"/>
                  <DataGridTextColumn Header="Connected" Binding="{Binding Connected}" Width="120"/>
                </DataGrid.Columns>
              </DataGrid>
            </Grid>
          </Border>
        </Grid>
      </TabItem>

      <!-- TAB 3: CONFIG, MAP & WIPE MANAGER -->
      <!-- TAB 3: ITEM SPAWNER -->
      <TabItem Header="Item Spawner">
        <Grid Margin="0,10,0,0">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="1.15*"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>

          <!-- LEFT: ITEM CATALOG & PRESET KITS -->
          <Border Grid.Column="0" Style="{StaticResource CardBorder}" Margin="0,0,10,0">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>

              <Grid Grid.Row="0" Margin="0,0,0,8">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBlock Text="Rust Item Catalog" Style="{StaticResource SectionTitle}" Margin="0" VerticalAlignment="Center"/>
                <TextBlock x:Name="TxtSpawnCatalogCount" Grid.Column="1" Text="0 items" Foreground="#9CA3AF" FontSize="12" VerticalAlignment="Center"/>
              </Grid>

              <Grid Grid.Row="1" Margin="0,0,0,8">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="150"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBox x:Name="TxtSpawnSearch" ToolTip="Search by item name or shortname (e.g. ak, wood, syringe)" Margin="0,0,6,0"/>
                <ComboBox x:Name="CmbSpawnCategory" Grid.Column="1" Margin="0,0,6,0"/>
                <Button x:Name="BtnSpawnRefreshCatalog" Grid.Column="2" Content="Refresh" Style="{StaticResource BaseBtn}" Padding="10,6" ToolTip="Rebuild items.json from Rust server Bundles\items"/>
              </Grid>

              <DataGrid x:Name="GridSpawnItems" EnableRowVirtualization="True" EnableColumnVirtualization="True" VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling" ScrollViewer.CanContentScroll="True" RowHeight="36" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True" SelectionMode="Single" SelectionUnit="FullRow" HeadersVisibility="Column" GridLinesVisibility="Horizontal" Background="#0F131C" RowBackground="#141925" AlternatingRowBackground="#181F2E" Foreground="#E5E7EB" BorderBrush="#2A3142" BorderThickness="1" HorizontalGridLinesBrush="#232A3B" CanUserResizeRows="False">
                <DataGrid.Columns>
                  <DataGridTemplateColumn Header="" Width="42" CanUserResize="False">
                    <DataGridTemplateColumn.CellTemplate>
                      <DataTemplate>
                        <Image Width="32" Height="32" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality"/>
                      </DataTemplate>
                    </DataGridTemplateColumn.CellTemplate>
                  </DataGridTemplateColumn>
                  <DataGridTextColumn Header="Item Name" Binding="{Binding name}" Width="1.5*"/>
                  <DataGridTextColumn Header="Shortname" Binding="{Binding shortname}" Width="1.2*"/>
                  <DataGridTextColumn Header="Category" Binding="{Binding category}" Width="95"/>
                  <DataGridTextColumn Header="Stack" Binding="{Binding stackable}" Width="55"/>
                </DataGrid.Columns>
              </DataGrid>

              <StackPanel Grid.Row="3" Margin="0,10,0,0">
                <TextBlock Text="Quick Preset Kits (spawns using selected target &amp; location)" Style="{StaticResource FieldLabel}"/>
                <WrapPanel>
                  <Button x:Name="BtnKitStarter" Content="Starter Kit" Style="{StaticResource GreenBtn}" Margin="0,0,6,4" Padding="10,5"/>
                  <Button x:Name="BtnKitBuilding" Content="Building Kit" Style="{StaticResource BlueBtn}" Margin="0,0,6,4" Padding="10,5"/>
                  <Button x:Name="BtnKitRaid" Content="Combat / Raid Kit" Style="{StaticResource RustBtn}" Margin="0,0,0,4" Padding="10,5"/>
                </WrapPanel>
              </StackPanel>
            </Grid>
          </Border>

          <!-- RIGHT: TARGET, SPAWN LOCATION & MAP PICKER -->
          <ScrollViewer Grid.Column="1" VerticalScrollBarVisibility="Auto">
            <StackPanel>
              <Border Style="{StaticResource CardBorder}" Margin="0,0,0,10">
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="140"/>
                    <ColumnDefinition Width="*"/>
                  </Grid.ColumnDefinitions>
                  <Border Grid.Column="0" Width="132" Height="132" Background="#0F131C" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="6" HorizontalAlignment="Left" VerticalAlignment="Top">
                    <Image x:Name="ImgSpawnPreview" Width="128" Height="128" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality"/>
                  </Border>
                  <StackPanel Grid.Column="1" Margin="6,0,0,0">
                    <TextBlock Text="Item Preview" Style="{StaticResource SectionTitle}" Margin="0,0,0,4"/>
                    <TextBlock x:Name="TxtSpawnPreviewName" Text="No item selected" FontSize="16" FontWeight="SemiBold" Foreground="#F9FAFB" TextWrapping="Wrap"/>
                    <TextBlock x:Name="TxtSpawnPreviewShort" Text="" FontFamily="Consolas" FontSize="12.5" Foreground="#93C5FD" Margin="0,2,0,2"/>
                    <TextBlock x:Name="TxtSpawnPreviewMeta" Text="" FontSize="12" Foreground="#D1D5DB" Margin="0,0,0,4"/>
                    <TextBlock x:Name="TxtSpawnPreviewDesc" Text="Select an item in the catalog to see its preview." FontSize="12" Foreground="#9CA3AF" TextWrapping="Wrap" MaxHeight="60"/>
                  </StackPanel>
                </Grid>
              </Border>
              <Border Style="{StaticResource CardBorder}" Margin="0,0,0,10">
                <StackPanel>
                  <TextBlock Text="Spawn Controls" Style="{StaticResource SectionTitle}"/>

                  <TextBlock Text="Selected Item" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtSpawnSelectedItem" IsReadOnly="True" Text="(Select an item from the catalog)" FontWeight="SemiBold" Margin="0,0,0,8"/>

                  <TextBlock Text="Amount" Style="{StaticResource FieldLabel}"/>
                  <WrapPanel Margin="0,0,0,8">
                    <TextBox x:Name="TxtSpawnAmount" Text="1" Width="85" Margin="0,0,6,4"/>
                    <Button x:Name="BtnAmt1" Content="1" Style="{StaticResource BaseBtn}" Padding="9,5" Margin="0,0,4,4"/>
                    <Button x:Name="BtnAmt10" Content="10" Style="{StaticResource BaseBtn}" Padding="9,5" Margin="0,0,4,4"/>
                    <Button x:Name="BtnAmt100" Content="100" Style="{StaticResource BaseBtn}" Padding="9,5" Margin="0,0,4,4"/>
                    <Button x:Name="BtnAmt1000" Content="1000" Style="{StaticResource BaseBtn}" Padding="9,5" Margin="0,0,4,4"/>
                    <Button x:Name="BtnAmtStack" Content="Max Stack" Style="{StaticResource BaseBtn}" Padding="9,5" Margin="0,0,0,4"/>
                  </WrapPanel>

                  <TextBlock Text="Target Player (live from WebRCON)" Style="{StaticResource FieldLabel}"/>
                  <ComboBox x:Name="CmbSpawnTarget" Margin="0,0,0,10"/>

                  <TextBlock Text="Spawn Location" Style="{StaticResource FieldLabel}"/>
                  <StackPanel Margin="0,2,0,8">
                    <RadioButton x:Name="RbLocInventory" GroupName="SpawnLoc" Content="Into player's inventory (inventory.giveto)" Foreground="#E5E7EB" IsChecked="True" Margin="0,0,0,5"/>
                    <RadioButton x:Name="RbLocPlayerFeet" GroupName="SpawnLoc" Content="Dropped at player's feet (live player XYZ via entity.spawnitem)" Foreground="#E5E7EB" Margin="0,0,0,5"/>
                    <RadioButton x:Name="RbLocMap" GroupName="SpawnLoc" Content="At map location (click map below or enter X / Y / Z)" Foreground="#E5E7EB"/>
                  </StackPanel>

                  <!-- MAP PICKER & COORDINATES -->
                  <Border Background="#0F131C" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="6" Padding="8" Margin="0,0,0,10">
                    <StackPanel>
                      <Grid Margin="0,0,0,6">
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock Text="Click map to pick X / Z (Y defaults to 120m sky-drop)" Foreground="#9CA3AF" FontSize="11.5" VerticalAlignment="Center"/>
                        <Button x:Name="BtnSpawnSyncMap" Grid.Column="1" Content="Sync Map" Style="{StaticResource BaseBtn}" Padding="8,3" FontSize="11.5"/>
                      </Grid>

                      <Border Background="#090C12" BorderBrush="#232A3B" BorderThickness="1" CornerRadius="4" Height="210" HorizontalAlignment="Stretch" Margin="0,0,0,8">
                        <Grid x:Name="GridSpawnMapHost" HorizontalAlignment="Center" VerticalAlignment="Center" Cursor="Cross">
                          <Image x:Name="ImgSpawnMap" Stretch="Uniform" MaxHeight="206" RenderOptions.BitmapScalingMode="HighQuality"/>
                          <Canvas x:Name="CanvasSpawnPin" IsHitTestVisible="False">
                            <Ellipse x:Name="PinSpawnMap" Width="12" Height="12" Fill="#EF4444" Stroke="#FFFFFF" StrokeThickness="2" Visibility="Collapsed"/>
                          </Canvas>
                          <TextBlock x:Name="TxtSpawnMapHint" Text="Click 'Sync Map' or load a preview on the Config tab." Foreground="#6B7280" FontSize="11.5" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
                        </Grid>
                      </Border>

                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="*"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0" Margin="0,0,6,0">
                          <TextBlock Text="X (West - / East +)" Style="{StaticResource FieldLabel}"/>
                          <TextBox x:Name="TxtSpawnX" Text="0"/>
                        </StackPanel>
                        <StackPanel Grid.Column="1" Margin="0,0,6,0">
                          <TextBlock Text="Y (Height, 120 = sky drop)" Style="{StaticResource FieldLabel}"/>
                          <TextBox x:Name="TxtSpawnY" Text="120"/>
                        </StackPanel>
                        <StackPanel Grid.Column="2">
                          <TextBlock Text="Z (South - / North +)" Style="{StaticResource FieldLabel}"/>
                          <TextBox x:Name="TxtSpawnZ" Text="0"/>
                        </StackPanel>
                      </Grid>
                    </StackPanel>
                  </Border>

                  <Button x:Name="BtnSpawnItem" Content="Spawn Item" Style="{StaticResource RustBtn}" FontSize="14" Padding="14,9" Margin="0,0,0,6"/>
                  <TextBlock x:Name="TxtSpawnStatus" Text="Ready. Note: vanilla world drops (entity.spawnitem) drop 1 item per entity (capped at 10 per click)." Foreground="#9CA3AF" FontSize="11.5" TextWrapping="Wrap"/>
                </StackPanel>
              </Border>

              <Border Style="{StaticResource CardBorder}">
                <StackPanel>
                  <TextBlock Text="Recent Spawns" Style="{StaticResource SectionTitle}" Margin="0,0,0,6"/>
                  <ListBox x:Name="LstSpawnHistory" Height="110" Background="#0F131C" Foreground="#D1D5DB" BorderBrush="#2A3142" BorderThickness="1" FontFamily="Consolas" FontSize="11.5"/>
                </StackPanel>
              </Border>
            </StackPanel>
          </ScrollViewer>
        </Grid>
      </TabItem>

      <TabItem Header="Vehicles &amp; Animals">
        <Grid Margin="0,10,0,0">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="1.05*"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>

          <Border Grid.Column="0" Style="{StaticResource CardBorder}" Margin="0,0,10,0">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>
              <Grid Grid.Row="0" Margin="0,0,0,8">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBlock Text="Vehicles &amp; Animals" Style="{StaticResource SectionTitle}" Margin="0" VerticalAlignment="Center"/>
                <TextBlock x:Name="TxtVehCount" Grid.Column="1" Text="" Foreground="#9CA3AF" FontSize="12" VerticalAlignment="Center"/>
              </Grid>
              <Grid Grid.Row="1" Margin="0,0,0,8">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="150"/>
                </Grid.ColumnDefinitions>
                <TextBox x:Name="TxtVehSearch" ToolTip="Search by name or prefab (e.g. heli, boat, bear)" Margin="0,0,6,0"/>
                <ComboBox x:Name="CmbVehCategory" Grid.Column="1"/>
              </Grid>
              <DataGrid x:Name="GridVehicles" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True" SelectionMode="Single" SelectionUnit="FullRow" HeadersVisibility="Column" GridLinesVisibility="Horizontal" Background="#0F131C" RowBackground="#141925" AlternatingRowBackground="#181F2E" Foreground="#E5E7EB" BorderBrush="#2A3142" BorderThickness="1" HorizontalGridLinesBrush="#232A3B" CanUserResizeRows="False" RowHeight="28">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="1.6*"/>
                  <DataGridTextColumn Header="Prefab (entity.spawn)" Binding="{Binding Prefab}" Width="1.6*"/>
                  <DataGridTextColumn Header="Type" Binding="{Binding Category}" Width="80"/>
                  <DataGridTextColumn Header="Needs" Binding="{Binding Terrain}" Width="60"/>
                </DataGrid.Columns>
              </DataGrid>
              <TextBlock Grid.Row="3" Margin="0,8,0,0" Text="Spawn vehicles, siege weapons, and animals. Water vehicles and sharks need water; on land they sink to the sea floor or sit stranded." Foreground="#9CA3AF" FontSize="11.5" TextWrapping="Wrap"/>
            </Grid>
          </Border>

          <ScrollViewer Grid.Column="1" VerticalScrollBarVisibility="Auto">
            <StackPanel>
              <Border Style="{StaticResource CardBorder}" Margin="0,0,0,10">
                <StackPanel>
                  <TextBlock Text="Spawn Controls" Style="{StaticResource SectionTitle}"/>
                  <TextBlock Text="Selected Vehicle / Animal" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtVehSelected" IsReadOnly="True" Text="(Select one from the list)" FontWeight="SemiBold" Margin="0,0,0,8"/>

                  <TextBlock Text="Target Player (live from WebRCON)" Style="{StaticResource FieldLabel}"/>
                  <ComboBox x:Name="CmbVehTarget" Margin="0,0,0,10"/>

                  <TextBlock Text="Spawn Location" Style="{StaticResource FieldLabel}"/>
                  <StackPanel Margin="0,2,0,8">
                    <RadioButton x:Name="RbVehNearPlayer" GroupName="VehLoc" Content="Near selected player (about 5 m to their east, just above ground)" Foreground="#E5E7EB" IsChecked="True" Margin="0,0,0,5"/>
                    <RadioButton x:Name="RbVehMap" GroupName="VehLoc" Content="At map location (click map below or enter X / Z)" Foreground="#E5E7EB"/>
                  </StackPanel>

                  <Border Background="#0F131C" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="6" Padding="8" Margin="0,0,0,10">
                    <StackPanel>
                      <Grid Margin="0,0,0,6">
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock Text="Click map to pick X / Z (height comes from the server terrain)" Foreground="#9CA3AF" FontSize="11.5" VerticalAlignment="Center"/>
                        <Button x:Name="BtnVehSyncMap" Grid.Column="1" Content="Sync Map" Style="{StaticResource BaseBtn}" Padding="8,3" FontSize="11.5"/>
                      </Grid>
                      <Border Background="#090C12" BorderBrush="#232A3B" BorderThickness="1" CornerRadius="4" Height="230" HorizontalAlignment="Stretch" Margin="0,0,0,8">
                        <Grid x:Name="GridVehMapHost" HorizontalAlignment="Center" VerticalAlignment="Center" Cursor="Cross">
                          <Image x:Name="ImgVehMap" Stretch="Uniform" MaxHeight="226" RenderOptions.BitmapScalingMode="HighQuality"/>
                          <Canvas x:Name="CanvasVehPin" IsHitTestVisible="False">
                            <Ellipse x:Name="PinVehMap" Width="12" Height="12" Fill="#EF4444" Stroke="#FFFFFF" StrokeThickness="2" Visibility="Collapsed"/>
                          </Canvas>
                          <TextBlock x:Name="TxtVehMapHint" Text="Open this tab while the server is running to load the map." Foreground="#6B7280" FontSize="11.5" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
                        </Grid>
                      </Border>
                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="*"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0" Margin="0,0,6,0">
                          <TextBlock Text="X (West - / East +)" Style="{StaticResource FieldLabel}"/>
                          <TextBox x:Name="TxtVehX" Text="0"/>
                        </StackPanel>
                        <StackPanel Grid.Column="1" Margin="0,0,6,0">
                          <TextBlock Text="Ground / water Y (auto)" Style="{StaticResource FieldLabel}"/>
                          <TextBox x:Name="TxtVehY" Text="" IsReadOnly="True" ToolTip="Filled in automatically from the server heightmap / water map"/>
                        </StackPanel>
                        <StackPanel Grid.Column="2">
                          <TextBlock Text="Z (South - / North +)" Style="{StaticResource FieldLabel}"/>
                          <TextBox x:Name="TxtVehZ" Text="0"/>
                        </StackPanel>
                      </Grid>
                      <TextBlock x:Name="TxtVehTerrainInfo" Text="" Foreground="#93C5FD" FontSize="11.5" TextWrapping="Wrap" Margin="0,6,0,0"/>
                    </StackPanel>
                  </Border>

                  <Button x:Name="BtnVehSpawn" Content="Spawn Vehicle / Animal" Style="{StaticResource RustBtn}" FontSize="14" Padding="14,9" Margin="0,0,0,6"/>
                  <TextBlock x:Name="TxtVehStatus" Text="Ready. Command used: entity.spawn &lt;prefab&gt; &quot;x,y,z&quot;" Foreground="#9CA3AF" FontSize="11.5" TextWrapping="Wrap"/>
                </StackPanel>
              </Border>

              <Border Style="{StaticResource CardBorder}">
                <StackPanel>
                  <TextBlock Text="Recent Vehicle / Animal Spawns" Style="{StaticResource SectionTitle}" Margin="0,0,0,6"/>
                  <ListBox x:Name="LstVehHistory" Height="110" Background="#0F131C" Foreground="#D1D5DB" BorderBrush="#2A3142" BorderThickness="1" FontFamily="Consolas" FontSize="11.5"/>
                </StackPanel>
              </Border>
            </StackPanel>
          </ScrollViewer>
        </Grid>
      </TabItem>
      <TabItem Header="Config, Map &amp; Wipe">
        <ScrollViewer VerticalScrollBarVisibility="Auto" Margin="0,10,0,0">
          <StackPanel>
            <Grid Margin="0,0,0,12">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="*"/>
              </Grid.ColumnDefinitions>

              <Border Grid.Column="0" Style="{StaticResource CardBorder}" Margin="0,0,10,0">
                <StackPanel>
                  <TextBlock Text="Server &amp; Network Settings" Style="{StaticResource SectionTitle}"/>

                  <Grid Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="110"/>
                    </Grid.ColumnDefinitions>
                    <StackPanel Margin="0,0,8,0">
                      <TextBlock Text="Server Identity (Folder Name)" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtIdentity"/>
                    </StackPanel>
                    <StackPanel Grid.Column="1">
                      <TextBlock Text="Max Players" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtMaxPlayers"/>
                    </StackPanel>
                  </Grid>

                  <TextBlock Text="Server Name (server.hostname)" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtHostname" Margin="0,0,0,8"/>

                  <TextBlock Text="Server Description (press Enter for a new line)" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtDescription" AcceptsReturn="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Height="90" Margin="0,0,0,6"/>
                  <WrapPanel Margin="0,0,0,8">
                    <Button x:Name="BtnSaveServerInfo" Content="Save &amp; Apply Server Info" Style="{StaticResource GreenBtn}" Padding="10,5" Margin="0,0,8,0" ToolTip="Save server name, description, header image and website URL, and apply them to the running server without restarting"/>
                    <TextBlock x:Name="TxtServerInfoStatus" Text="No restart needed." Foreground="#9CA3AF" FontSize="11.5" VerticalAlignment="Center" TextWrapping="Wrap" MaxWidth="330"/>
                  </WrapPanel>

                  <Grid Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <StackPanel Grid.Column="0" Margin="0,0,6,0">
                      <TextBlock Text="Header Image URL (512x256)" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtHeaderImage" ToolTip="Optional 512x256 PNG/JPG URL (server.headerimage)"/>
                    </StackPanel>
                    <StackPanel Grid.Column="1">
                      <TextBlock Text="Website URL (server.url)" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtServerUrl" ToolTip="Optional website URL shown in server browser (server.url)"/>
                    </StackPanel>
                  </Grid>

                  <Grid Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <StackPanel Grid.Column="0" Margin="0,0,6,0">
                      <TextBlock Text="Game (UDP)" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtGamePort"/>
                    </StackPanel>
                    <StackPanel Grid.Column="1" Margin="0,0,6,0">
                      <TextBlock Text="RCON (TCP)" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtRconPort"/>
                    </StackPanel>
                    <StackPanel Grid.Column="2" Margin="0,0,6,0">
                      <TextBlock Text="Query (UDP)" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtQueryPort"/>
                    </StackPanel>
                    <StackPanel Grid.Column="3">
                      <TextBlock Text="Rust+ (TCP)" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtAppPort"/>
                    </StackPanel>
                  </Grid>

                  <TextBlock Text="WebRCON Password" Style="{StaticResource FieldLabel}"/>
                  <Grid>
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBox x:Name="TxtRconPassword" FontFamily="Consolas"/>
                    <Button x:Name="BtnToggleRconPass" Grid.Column="1" Content="Show" Style="{StaticResource BaseBtn}" Margin="6,0,0,0" Padding="10,6"/>
                    <Button x:Name="BtnRegenRconPass" Grid.Column="2" Content="Regenerate" Style="{StaticResource AmberBtn}" Margin="6,0,0,0" Padding="10,6"/>
                  </Grid>
                </StackPanel>
              </Border>

              <Border Grid.Column="1" Style="{StaticResource CardBorder}">
                <StackPanel>
                  <TextBlock Text="Map &amp; Family / Small-Group Gameplay" Style="{StaticResource SectionTitle}"/>

                  <Grid Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                      <ColumnDefinition Width="120"/>
                    </Grid.ColumnDefinitions>
                    <StackPanel Margin="0,0,8,0">
                      <TextBlock Text="Map Seed" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtSeed"/>
                    </StackPanel>
                    <Button x:Name="BtnRandomSeed" Grid.Column="1" Content="Randomize" Style="{StaticResource BaseBtn}" VerticalAlignment="Bottom" Margin="0,0,8,0" Padding="10,6"/>
                    <StackPanel Grid.Column="2">
                      <TextBlock Text="World Size" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtWorldSize"/>
                    </StackPanel>
                  </Grid>

                  <TextBlock Text="Quick Map Size Presets" Style="{StaticResource FieldLabel}"/>
                  <WrapPanel Margin="0,0,0,10">
                    <Button x:Name="BtnMap2500" Content="2500 Small Crew" Style="{StaticResource BaseBtn}" Margin="0,0,6,4" Padding="9,4"/>
                    <Button x:Name="BtnMap3000" Content="3000 Medium" Style="{StaticResource BaseBtn}" Margin="0,0,6,4" Padding="9,4"/>
                    <Button x:Name="BtnMap3500" Content="3500 Standard" Style="{StaticResource BaseBtn}" Margin="0,0,6,4" Padding="9,4"/>
                    <Button x:Name="BtnMap4000" Content="4000 Large" Style="{StaticResource BaseBtn}" Margin="0,0,0,4" Padding="9,4"/>
                  </WrapPanel>

                  <WrapPanel Margin="0,0,0,10">
                    <CheckBox x:Name="ChkPvE" Content="PvE Mode (+server.pve)" Margin="0,0,18,0"/>
                    <CheckBox x:Name="ChkUpkeep" Content="TC Building Upkeep (+decay.upkeep)"/>
                  </WrapPanel>

                  <Grid Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="110"/>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="130"/>
                    </Grid.ColumnDefinitions>
                    <StackPanel Margin="0,0,8,0">
                      <TextBlock Text="Decay Scale" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtDecayScale"/>
                    </StackPanel>
                    <StackPanel Grid.Column="1" VerticalAlignment="Bottom" Margin="0,0,8,0">
                      <WrapPanel>
                        <Button x:Name="BtnDecay0" Content="0 None" Style="{StaticResource BaseBtn}" Margin="0,0,4,0" Padding="7,5"/>
                        <Button x:Name="BtnDecay25" Content="0.25" Style="{StaticResource BaseBtn}" Margin="0,0,4,0" Padding="7,5"/>
                        <Button x:Name="BtnDecay50" Content="0.5" Style="{StaticResource BaseBtn}" Margin="0,0,4,0" Padding="7,5"/>
                        <Button x:Name="BtnDecay100" Content="1.0" Style="{StaticResource BaseBtn}" Padding="7,5"/>
                      </WrapPanel>
                    </StackPanel>
                    <StackPanel Grid.Column="2">
                      <TextBlock Text="Save Interval (s)" Style="{StaticResource FieldLabel}"/>
                      <TextBox x:Name="TxtSaveInterval"/>
                    </StackPanel>
                  </Grid>

                  <TextBlock Text="Extra Startup Arguments" Style="{StaticResource FieldLabel}"/>
                  <TextBox x:Name="TxtExtraArgs"/>
                </StackPanel>
              </Border>
            </Grid>

            <Border Style="{StaticResource CardBorder}" Margin="0,0,0,12">
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="384"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>

                <Border Grid.Column="0" Width="372" Height="372" Background="#0D1017" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="8" ClipToBounds="True" HorizontalAlignment="Left" VerticalAlignment="Top">
                  <Grid>
                    <Image x:Name="ImgMapPreview" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality"/>
                    <Border x:Name="PanelMapOverlay" Background="#D90D1017" CornerRadius="8" Padding="18" Visibility="Visible">
                      <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
                        <TextBlock x:Name="TxtMapOverlayTitle" Text="World Map Preview" Foreground="#F3F4F6" FontSize="15" FontWeight="SemiBold" TextAlignment="Center" TextWrapping="Wrap"/>
                        <TextBlock x:Name="TxtMapOverlayDetail" Text="Click Load Preview or pick a verified seed to inspect the map layout, biomes, and monuments." Foreground="#9CA3AF" FontSize="12" TextAlignment="Center" TextWrapping="Wrap" Margin="0,8,0,0"/>
                        <WrapPanel x:Name="PanelMapOverlayActions" HorizontalAlignment="Center" Margin="0,12,0,0" Visibility="Collapsed">
                          <Button x:Name="BtnOverlayOpenRustMaps" Content="Open on RustMaps (to render)" Style="{StaticResource RustBtn}" Margin="0,0,6,6" Padding="10,5"/>
                          <Button x:Name="BtnOverlayTryVerified" Content="Try a Pre-Rendered Seed" Style="{StaticResource BlueBtn}" Margin="0,0,0,6" Padding="10,5"/>
                        </WrapPanel>
                      </StackPanel>
                    </Border>
                  </Grid>
                </Border>

                <StackPanel Grid.Column="1" Margin="16,0,0,0">
                  <Grid Margin="0,0,0,10">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock x:Name="TxtMapPreviewHeader" Text="World Preview" Style="{StaticResource SectionTitle}" Margin="0" VerticalAlignment="Center"/>
                    <Border x:Name="BadgeMapPreview" Grid.Column="1" Background="#2A3142" CornerRadius="10" Padding="10,3" VerticalAlignment="Center">
                      <TextBlock x:Name="TxtMapPreviewStatus" Text="Ready" Foreground="#E5E7EB" FontSize="11.5" FontWeight="SemiBold"/>
                    </Border>
                  </Grid>

                  <TextBlock Text="Verified Map Seeds (Instant Preview &amp; Seed Generator)" Style="{StaticResource FieldLabel}"/>
                  <ComboBox x:Name="CmbVerifiedSeeds" Background="#12151C" Foreground="#111827" BorderBrush="#2A3142" Padding="8,5" FontSize="12.5" Height="32" Margin="0,0,0,8"/>
                  <WrapPanel Margin="0,0,0,12">
                    <Button x:Name="BtnNextVerifiedSeed" Content="Next Verified Seed" Style="{StaticResource BlueBtn}" Margin="0,0,8,6" Padding="10,5"/>
                    <Button x:Name="BtnRandomVerifiedSeed" Content="Random Verified Seed" Style="{StaticResource BaseBtn}" Margin="0,0,8,6" Padding="10,5"/>
                    <Button x:Name="BtnPreviewRandomSeed" Content="Randomize Any Seed" Style="{StaticResource AmberBtn}" Margin="0,0,0,6" Padding="10,5"/>
                  </WrapPanel>

                  <TextBlock Text="Preview Layer &amp; Actions" Style="{StaticResource FieldLabel}"/>
                  <WrapPanel Margin="0,0,0,8">
                    <Button x:Name="BtnMapModeIcons" Content="With Icons &amp; Monuments" Style="{StaticResource BlueBtn}" Margin="0,0,8,6" Padding="10,5"/>
                    <Button x:Name="BtnMapModeRaw" Content="Raw Terrain" Style="{StaticResource BaseBtn}" Margin="0,0,0,6" Padding="10,5"/>
                  </WrapPanel>
                  <WrapPanel Margin="0,0,0,12">
                    <Button x:Name="BtnLoadMapPreview" Content="Load Preview" Style="{StaticResource GreenBtn}" Margin="0,0,8,6"/>
                    <Button x:Name="BtnPopoutMapPreview" Content="Pop Out Full View" Style="{StaticResource BaseBtn}" Margin="0,0,8,6"/>
                    <Button x:Name="BtnOpenRustMaps" Content="Open on RustMaps" Style="{StaticResource RustBtn}" Margin="0,0,0,6"/>
                  </WrapPanel>

                  <Border Background="#12151C" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="6" Padding="11">
                    <StackPanel>
                      <TextBlock Text="Local Map &amp; Cache Status" Foreground="#D1D5DB" FontSize="12" FontWeight="SemiBold" Margin="0,0,0,4"/>
                      <TextBlock x:Name="TxtMapLocalInfo" Text="Checking local map files..." Foreground="#9CA3AF" FontSize="12" TextWrapping="Wrap"/>
                    </StackPanel>
                  </Border>
                </StackPanel>
              </Grid>
            </Border>

            <Border Style="{StaticResource CardBorder}">
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <Button x:Name="BtnSaveSettings" Content="Save All Settings" Style="{StaticResource GreenBtn}" Margin="0,0,18,0" VerticalAlignment="Center"/>
                <StackPanel Grid.Column="1">
                  <TextBlock Text="Backup &amp; Wipe Manager (Always auto-backs up before wiping)" Style="{StaticResource SectionTitle}" Margin="0,0,0,8"/>
                  <WrapPanel>
                    <Button x:Name="BtnBackupNow" Content="Backup World Now" Style="{StaticResource BlueBtn}" Margin="0,0,8,0"/>
                    <Button x:Name="BtnMapWipe" Content="Map Wipe (Keep BPs)" Style="{StaticResource AmberBtn}" Margin="0,0,8,0"/>
                    <Button x:Name="BtnFullWipe" Content="Full Wipe (Map + BPs)" Style="{StaticResource RedBtn}" Margin="0,0,8,0"/>
                    <Button x:Name="BtnOpenBackups" Content="Open Backups Folder" Style="{StaticResource BaseBtn}"/>
                  </WrapPanel>
                </StackPanel>
              </Grid>
            </Border>
          </StackPanel>
        </ScrollViewer>
      </TabItem>

      <!-- TAB 4: MODS & PLUGINS (OXIDE + CARBON) -->
      <TabItem Header="Mods &amp; Plugins">
        <Grid Margin="0,10,0,0">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>

          <Border Grid.Row="0" Style="{StaticResource CardBorder}" Margin="0,0,0,10">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>
              <StackPanel Orientation="Horizontal" Margin="0,0,0,10">
                <TextBlock Text="Active Modding Framework:" Foreground="#9CA3AF" FontSize="13" VerticalAlignment="Center" Margin="0,0,8,0"/>
                <TextBlock x:Name="TxtModTabFramework" Text="Checking..." Foreground="#E05A3A" FontSize="15" FontWeight="Bold" VerticalAlignment="Center"/>
              </StackPanel>
              <WrapPanel Grid.Row="1">
                <Button x:Name="BtnModInstallOxide" Content="Install / Update Oxide (uMod)" Style="{StaticResource RustBtn}" Margin="0,0,8,4"/>
                <Button x:Name="BtnModInstallCarbon" Content="Install / Update Carbon" Style="{StaticResource BlueBtn}" Margin="0,0,8,4"/>
                <Button x:Name="BtnModRevertVanilla" Content="Revert to Vanilla" Style="{StaticResource BaseBtn}" Margin="0,0,16,4"/>
                <Button x:Name="BtnOpenPluginsFolder" Content="Open Plugins Folder" Style="{StaticResource BaseBtn}" Margin="0,0,8,4"/>
                <Button x:Name="BtnOpenConfigsFolder" Content="Open Configs Folder" Style="{StaticResource BaseBtn}" Margin="0,0,0,4"/>
              </WrapPanel>
            </Grid>
          </Border>

          <Border Grid.Row="1" Style="{StaticResource CardBorder}">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>

              <Grid Grid.Row="0" Margin="0,0,0,8">
                <TextBlock x:Name="TxtPluginsHeader" Text="Installed Plugins (.cs)" Style="{StaticResource SectionTitle}" Margin="0" VerticalAlignment="Center"/>
                <WrapPanel HorizontalAlignment="Right">
                  <Button x:Name="BtnTogglePlugin" Content="Enable / Disable" Style="{StaticResource AmberBtn}" Margin="0,0,8,0" Padding="11,5"/>
                  <Button x:Name="BtnReloadPlugin" Content="Reload via WebRCON" Style="{StaticResource GreenBtn}" Margin="0,0,8,0" Padding="11,5"/>
                  <Button x:Name="BtnRefreshPlugins" Content="Refresh" Style="{StaticResource BaseBtn}" Padding="11,5"/>
                </WrapPanel>
              </Grid>

              <DataGrid x:Name="GridPlugins" Grid.Row="1">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="Plugin Name" Binding="{Binding Name}" Width="220"/>
                  <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="110"/>
                  <DataGridTextColumn Header="File" Binding="{Binding FileName}" Width="*"/>
                  <DataGridTextColumn Header="Size (KB)" Binding="{Binding SizeKB}" Width="95"/>
                  <DataGridTextColumn Header="Modified" Binding="{Binding Modified}" Width="160"/>
                </DataGrid.Columns>
              </DataGrid>
            </Grid>
          </Border>
        </Grid>
      </TabItem>

      <!-- TAB 5: SETUP & INSTALLER -->
      <TabItem Header="Setup &amp; Installer">
        <Grid Margin="0,10,0,0">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>

          <Border Grid.Row="0" Style="{StaticResource CardBorder}" Margin="0,0,0,10">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>

              <StackPanel Grid.Column="0" Margin="0,0,10,0">
                <TextBlock Text="SteamCMD Folder (relative or full)" Style="{StaticResource FieldLabel}"/>
                <TextBox x:Name="TxtPathSteamCmd"/>
              </StackPanel>
              <StackPanel Grid.Column="1" Margin="0,0,10,0">
                <TextBlock Text="Rust Server Folder (relative or full)" Style="{StaticResource FieldLabel}"/>
                <TextBox x:Name="TxtPathServer"/>
              </StackPanel>
              <StackPanel Grid.Column="2" Margin="0,0,10,0">
                <TextBlock Text="Backups Folder (relative or full)" Style="{StaticResource FieldLabel}"/>
                <TextBox x:Name="TxtPathBackups"/>
              </StackPanel>
              <Button x:Name="BtnSavePaths" Grid.Column="3" Content="Save Paths" Style="{StaticResource BaseBtn}" VerticalAlignment="Bottom"/>
            </Grid>
          </Border>

          <Border Grid.Row="1" Style="{StaticResource CardBorder}" Margin="0,0,0,10">
            <StackPanel>
              <TextBlock Text="One-Click Installation, Monthly Updates &amp; Firewall" Style="{StaticResource SectionTitle}" Margin="0,0,0,8"/>
              <WrapPanel>
                <Button x:Name="BtnInstallServer" Content="Install / Update Rust Server (SteamCMD)" Style="{StaticResource GreenBtn}" Margin="0,0,8,6"/>
                <Button x:Name="BtnUpdateAll" Content="Update Server + Active Mod Framework" Style="{StaticResource RustBtn}" Margin="0,0,8,6"/>
                <Button x:Name="BtnSetupOxide" Content="Install / Update Oxide" Style="{StaticResource AmberBtn}" Margin="0,0,8,6"/>
                <Button x:Name="BtnSetupCarbon" Content="Install / Update Carbon" Style="{StaticResource BlueBtn}" Margin="0,0,8,6"/>
                <Button x:Name="BtnSetupVanilla" Content="Revert to Vanilla" Style="{StaticResource BaseBtn}" Margin="0,0,8,6"/>
                <Button x:Name="BtnSetupFirewall" Content="Configure Windows Firewall" Style="{StaticResource BaseBtn}" Margin="0,0,0,6"/>
              </WrapPanel>
            </StackPanel>
          </Border>

          <Border Grid.Row="2" Style="{StaticResource CardBorder}" Margin="0,0,0,10">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <StackPanel Grid.Column="0">
                <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                  <TextBlock Text="Server Access: Public / Private" Style="{StaticResource SectionTitle}" Margin="0,0,12,0"/>
                  <Border x:Name="BadgeNetworkMode" CornerRadius="4" Padding="8,2" Background="#374151" VerticalAlignment="Center">
                    <TextBlock x:Name="TxtNetworkModeBadge" Text="CHECKING" Foreground="#F9FAFB" FontWeight="SemiBold" FontSize="12"/>
                  </Border>
                </StackPanel>
                <TextBlock x:Name="TxtNetworkModeDetail" Text="" Foreground="#D1D5DB" FontSize="12" TextWrapping="Wrap"/>
                <TextBlock x:Name="TxtNetworkModeNote" Text="" Foreground="#9CA3AF" FontSize="11.5" TextWrapping="Wrap" Margin="0,2,0,0"/>
                <Border x:Name="PanelPublicChecklist" Visibility="Collapsed" Margin="0,6,0,0" Background="#111827" CornerRadius="4" Padding="8,6">
                  <TextBlock x:Name="TxtPublicChecklist" Text="" Foreground="#E5E7EB" FontSize="12" TextWrapping="Wrap"/>
                </Border>
              </StackPanel>
              <StackPanel Grid.Column="1" Margin="14,0,0,0" VerticalAlignment="Center">
                <Button x:Name="BtnNetworkPrivate" Content="Set Private" Style="{StaticResource BaseBtn}" Margin="0,0,0,6" MinWidth="120"/>
                <Button x:Name="BtnNetworkPublic" Content="Set Public" Style="{StaticResource AmberBtn}" Margin="0,0,0,6" MinWidth="120"/>
                <Button x:Name="BtnNetworkRefresh" Content="Refresh Status" Style="{StaticResource BaseBtn}" MinWidth="120"/>
              </StackPanel>
            </Grid>
          </Border>

          <Border Grid.Row="3" Style="{StaticResource CardBorder}">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>
              <Grid Grid.Row="0" Margin="0,0,0,8">
                <StackPanel Orientation="Horizontal">
                  <TextBlock Text="Installer &amp; Setup Log" Style="{StaticResource SectionTitle}" Margin="0,0,12,0"/>
                  <TextBlock x:Name="TxtInstallerStatus" Text="Ready" Foreground="#9CA3AF" FontSize="12" VerticalAlignment="Center"/>
                </StackPanel>
                <Button x:Name="BtnClearInstallLog" Content="Clear Log" Style="{StaticResource BaseBtn}" HorizontalAlignment="Right" Padding="10,4"/>
              </Grid>
              <TextBox x:Name="TxtInstallLog" Grid.Row="1"
                       IsReadOnly="True"
                       TextWrapping="Wrap"
                       VerticalScrollBarVisibility="Auto"
                       FontFamily="Consolas" FontSize="12"
                       Background="#0D1017" Foreground="#D1D5DB"/>
            </Grid>
          </Border>
        </Grid>
      </TabItem>
    </TabControl>

    <!-- FOOTER -->
    <Border Grid.Row="2" Margin="0,10,0,0">
      <Grid>
        <TextBlock x:Name="TxtFooterMsg" Text="Ready." Foreground="#9CA3AF" FontSize="12"/>
        <TextBlock x:Name="TxtFooterPath" Text="" Foreground="#6B7280" FontSize="11.5" HorizontalAlignment="Right"/>
      </Grid>
    </Border>
  </Grid>
</Window>
'@

# Load Window & Bind Controls
$reader = New-Object System.Xml.XmlNodeReader $xaml
$Window = [Windows.Markup.XamlReader]::Load($reader)

$Ctrl = @{}
$controlNames = @(
    'TxtHeaderSubtitle','BadgeStatus','TxtStatusBadge','BadgeFramework','TxtFrameworkBadge','BadgeRcon','TxtRconBadge',
    'MainTabs',
    'BtnStartServer','BtnStopServer','BtnRestartServer','BtnSaveWorld','BtnOpenServerFolder','TxtPidUptime',
    'TxtStatPlayers','TxtStatFps','TxtStatEntities','TxtStatMemory',
    'TxtJoinLan','BtnCopyLan','TxtJoinTailscale','BtnCopyTailscale','TxtJoinLocal','BtnCopyLocal',
    'BtnTimeDawn','BtnTimeNoon','BtnTimeSunset','BtnTimeMidnight',
    'BtnWeatherClear','BtnWeatherRain','BtnWeatherFog','BtnCallAirdrop','BtnCallHeli','BtnCallCargoShip','BtnCallChinook',
    'TxtBroadcastMsg','BtnSendBroadcast',
    'BtnClearConsole','TxtConsoleLog','TxtConsoleInput','BtnSendConsole',
    'BtnRefreshPlayers','BtnKickPlayer','BtnBanPlayer','BtnMakeOwner','BtnSayPlayers','GridPlayers',
    'TxtIdentity','TxtMaxPlayers','TxtHostname','TxtDescription','TxtHeaderImage','TxtServerUrl','BtnSaveServerInfo','TxtServerInfoStatus',
    'TxtSpawnCatalogCount','TxtSpawnSearch','CmbSpawnCategory','BtnSpawnRefreshCatalog','GridSpawnItems','BtnKitStarter','BtnKitBuilding','BtnKitRaid',
    'TxtSpawnSelectedItem','TxtSpawnAmount','BtnAmt1','BtnAmt10','BtnAmt100','BtnAmt1000','BtnAmtStack','CmbSpawnTarget',
    'RbLocInventory','RbLocPlayerFeet','RbLocMap','BtnSpawnSyncMap','GridSpawnMapHost','ImgSpawnMap','CanvasSpawnPin','PinSpawnMap','TxtSpawnMapHint',
    'TxtSpawnX','TxtSpawnY','TxtSpawnZ','BtnSpawnItem','TxtSpawnStatus','LstSpawnHistory',
    'ImgSpawnPreview','TxtSpawnPreviewName','TxtSpawnPreviewShort','TxtSpawnPreviewMeta','TxtSpawnPreviewDesc',
    'TxtGamePort','TxtRconPort','TxtQueryPort','TxtAppPort',
    'TxtRconPassword','BtnToggleRconPass','BtnRegenRconPass',
    'TxtSeed','BtnRandomSeed','TxtWorldSize','BtnMap2500','BtnMap3000','BtnMap3500','BtnMap4000',
    'ChkPvE','ChkUpkeep','TxtDecayScale','BtnDecay0','BtnDecay25','BtnDecay50','BtnDecay100','TxtSaveInterval','TxtExtraArgs',
    'ImgMapPreview','PanelMapOverlay','TxtMapOverlayTitle','TxtMapOverlayDetail','PanelMapOverlayActions','BtnOverlayOpenRustMaps','BtnOverlayTryVerified',
    'TxtMapPreviewHeader','BadgeMapPreview','TxtMapPreviewStatus','BtnMapModeIcons','BtnMapModeRaw',
    'BtnLoadMapPreview','BtnPopoutMapPreview','BtnOpenRustMaps','CmbVerifiedSeeds','BtnNextVerifiedSeed','BtnRandomVerifiedSeed','BtnPreviewRandomSeed','TxtMapLocalInfo',
    'BtnSaveSettings','BtnBackupNow','BtnMapWipe','BtnFullWipe','BtnOpenBackups',
    'TxtModTabFramework','BtnModInstallOxide','BtnModInstallCarbon','BtnModRevertVanilla','BtnOpenPluginsFolder','BtnOpenConfigsFolder',
    'TxtPluginsHeader','BtnTogglePlugin','BtnReloadPlugin','BtnRefreshPlugins','GridPlugins',
    'TxtPathSteamCmd','TxtPathServer','TxtPathBackups','BtnSavePaths',
    'BtnInstallServer','BtnUpdateAll','BtnSetupOxide','BtnSetupCarbon','BtnSetupVanilla','BtnSetupFirewall',
    'BadgeNetworkMode','TxtNetworkModeBadge','TxtNetworkModeDetail','TxtNetworkModeNote','PanelPublicChecklist','TxtPublicChecklist','BtnNetworkPrivate','BtnNetworkPublic','BtnNetworkRefresh',
    'TxtInstallerStatus','BtnClearInstallLog','TxtInstallLog',
    'TxtVehCount','TxtVehSearch','CmbVehCategory','GridVehicles','TxtVehSelected','CmbVehTarget','RbVehNearPlayer','RbVehMap','BtnVehSyncMap','GridVehMapHost','ImgVehMap','CanvasVehPin','PinVehMap','TxtVehMapHint','TxtVehX','TxtVehY','TxtVehZ','TxtVehTerrainInfo','BtnVehSpawn','TxtVehStatus','LstVehHistory','ChkNoRespawnCooldown','BtnResetRespawnTimers','TxtRespawnStatus',
    'TxtFooterMsg','TxtFooterPath'
)

foreach ($name in $controlNames) {
    $el = $Window.FindName($name)
    if ($null -eq $el) {
        throw "XAML control not found: $name"
    }
    $Ctrl[$name] = $el
}

# ============================================================================
# UI HELPER FUNCTIONS
# ============================================================================
function Set-Footer {
    param([string]$Message)
    $Ctrl.TxtFooterMsg.Text = $Message
}

function Sync-RconPasswordDisplay {
    if ($Script:ShowRconPass) {
        $Ctrl.TxtRconPassword.Text = [string]$Script:Settings.RconPassword
        $Ctrl.TxtRconPassword.IsReadOnly = $false
        $Ctrl.BtnToggleRconPass.Content = 'Hide'
    } else {
        $Ctrl.TxtRconPassword.Text = ('*' * ([Math]::Max(8, ([string]$Script:Settings.RconPassword).Length)))
        $Ctrl.TxtRconPassword.IsReadOnly = $true
        $Ctrl.BtnToggleRconPass.Content = 'Show'
    }
}

function Populate-SettingsUI {
    $s = $Script:Settings
    $Ctrl.TxtPathSteamCmd.Text = [string]$s.SteamCmdDir
    $Ctrl.TxtPathServer.Text   = [string]$s.ServerDir
    $Ctrl.TxtPathBackups.Text  = [string]$s.BackupsDir

    $Ctrl.TxtIdentity.Text     = [string]$s.Identity
    $Ctrl.TxtHostname.Text     = [string]$s.Hostname
    $Ctrl.TxtDescription.Text  = ([string]$s.Description -replace '\\n', [Environment]::NewLine)
    $Ctrl.TxtHeaderImage.Text  = [string]$s.HeaderImage
    $Ctrl.TxtServerUrl.Text    = [string]$s.ServerUrl
    $Ctrl.TxtMaxPlayers.Text   = [string]$s.MaxPlayers
    $Ctrl.TxtGamePort.Text     = [string]$s.GamePort
    $Ctrl.TxtRconPort.Text     = [string]$s.RconPort
    $Ctrl.TxtQueryPort.Text    = [string]$s.QueryPort
    $Ctrl.TxtAppPort.Text      = [string]$s.AppPort
    Sync-RconPasswordDisplay

    $Ctrl.TxtSeed.Text         = [string]$s.Seed
    $Ctrl.TxtWorldSize.Text    = [string]$s.WorldSize
    $Ctrl.ChkPvE.IsChecked     = [bool]$s.PvE
    $Ctrl.ChkUpkeep.IsChecked  = [bool]$s.DecayUpkeep
    $Ctrl.TxtDecayScale.Text   = [string]$s.DecayScale
    $Ctrl.TxtSaveInterval.Text = [string]$s.SaveInterval
    $Ctrl.TxtExtraArgs.Text    = [string]$s.ExtraArgs

    Update-JoinCommands
    $Ctrl.TxtFooterPath.Text = "Server: $(Resolve-ManagerPath $s.ServerDir)"
}

$Script:DescriptionCheck = $null

function ConvertTo-ServerDescription {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { return '' }
    $v = $Value.Trim()
    $escaped = [string][char]92 + 'n'
    $v = $v.Replace(([string][char]13 + [string][char]10), $escaped)
    $v = $v.Replace([string][char]13, $escaped)
    $v = $v.Replace([string][char]10, $escaped)
    return $v
}

function ConvertTo-ServerConsoleValue {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    $v = ConvertTo-ServerDescription $Value
    $v = $v.Replace([string][char]34, [string][char]39)
    # A trailing backslash would escape the closing quote in the command line.
    while ($v.EndsWith([string][char]92)) { $v = $v.Substring(0, $v.Length - 1) }
    return $v
}

function Set-ServerInfoStatus {
    param([string]$Message)
    try {
        if ($Ctrl.ContainsKey('TxtServerInfoStatus')) { $Ctrl.TxtServerInfoStatus.Text = $Message }
    } catch { }
}

function Send-LiveServerInfo {
    $s = $Script:Settings
    $q = [string][char]34
    $h = ConvertTo-ServerConsoleValue ([string]$s.Hostname)
    $d = ConvertTo-ServerConsoleValue ([string]$s.Description)
    $hdr = ConvertTo-ServerConsoleValue ([string]$s.HeaderImage)
    $url = ConvertTo-ServerConsoleValue ([string]$s.ServerUrl)
    [void](Send-RconCommand -Command ('server.hostname ' + $q + $h + $q))
    [void](Send-RconCommand -Command ('server.description ' + $q + $d + $q))
    [void](Send-RconCommand -Command ('server.headerimage ' + $q + $hdr + $q))
    [void](Send-RconCommand -Command ('server.url ' + $q + $url + $q))
    [void](Send-RconCommand -Command 'server.writecfg')
    [void](Send-RconCommand -Command 'server.description' -FooterLabel 'Description readback')
    $Script:DescriptionCheck = @{ Expected = $d; StartedAt = Get-Date }
    Set-ServerInfoStatus 'Saved. Checking the running server...'
    Set-Footer 'Settings saved. Checking the live server description...'
}

function Complete-DescriptionCheck {
    param([string]$Reply)
    if ($null -eq $Script:DescriptionCheck) { return }
    $expected = [string]$Script:DescriptionCheck.Expected
    $Script:DescriptionCheck = $null
    $actual = $Reply.Trim()
    $prefix = 'server.description:'
    $q = [string][char]34
    $ok = $false
    if ($actual.StartsWith($prefix)) {
        $actual = $actual.Substring($prefix.Length).Trim()
        if ($actual.Length -ge 2 -and $actual.StartsWith($q) -and $actual.EndsWith($q)) {
            $actual = $actual.Substring(1, $actual.Length - 2)
        }
        $actual = ConvertTo-ServerDescription $actual
        $ok = ($actual -ceq $expected)
    }
    if ($ok) {
        $m = 'Description saved and applied live. No server restart needed; refresh the server browser to see it.'
    } else {
        $m = "Description saved locally, but the server read-back did not match: $Reply"
    }
    Set-ServerInfoStatus $m
    Set-Footer $m
    Enqueue-ConsoleLog $m
}

function Read-SettingsFromUI {
    $s = $Script:Settings
    $s.SteamCmdDir  = $Ctrl.TxtPathSteamCmd.Text.Trim()
    $s.ServerDir    = $Ctrl.TxtPathServer.Text.Trim()
    $s.BackupsDir   = $Ctrl.TxtPathBackups.Text.Trim()

    $id = ($Ctrl.TxtIdentity.Text.Trim() -replace '[^a-zA-Z0-9_\-]', '')
    if (-not $id) { $id = 'my_rust_server' }
    $s.Identity     = $id
    $s.Hostname     = $Ctrl.TxtHostname.Text.Trim()
    $s.Description  = ConvertTo-ServerDescription $Ctrl.TxtDescription.Text
    $s.HeaderImage  = $Ctrl.TxtHeaderImage.Text.Trim()
    $s.ServerUrl    = $Ctrl.TxtServerUrl.Text.Trim()

    $tmpInt = 0
    if ([int]::TryParse($Ctrl.TxtMaxPlayers.Text.Trim(), [ref]$tmpInt) -and $tmpInt -gt 0) { $s.MaxPlayers = $tmpInt }
    if ([int]::TryParse($Ctrl.TxtGamePort.Text.Trim(), [ref]$tmpInt) -and $tmpInt -gt 0)   { $s.GamePort = $tmpInt }
    if ([int]::TryParse($Ctrl.TxtRconPort.Text.Trim(), [ref]$tmpInt) -and $tmpInt -gt 0)   { $s.RconPort = $tmpInt }
    if ([int]::TryParse($Ctrl.TxtQueryPort.Text.Trim(), [ref]$tmpInt) -and $tmpInt -gt 0)  { $s.QueryPort = $tmpInt }
    if ([int]::TryParse($Ctrl.TxtAppPort.Text.Trim(), [ref]$tmpInt) -and $tmpInt -gt 0)    { $s.AppPort = $tmpInt }
    if ($Script:ShowRconPass -and -not [string]::IsNullOrWhiteSpace($Ctrl.TxtRconPassword.Text)) {
        $s.RconPassword = $Ctrl.TxtRconPassword.Text.Trim()
    }

    $tmpLong = [long]0
    if ([long]::TryParse($Ctrl.TxtSeed.Text.Trim(), [ref]$tmpLong)) { $s.Seed = $tmpLong }
    if ([int]::TryParse($Ctrl.TxtWorldSize.Text.Trim(), [ref]$tmpInt) -and $tmpInt -ge 1000) { $s.WorldSize = $tmpInt }
    $s.PvE          = [bool]$Ctrl.ChkPvE.IsChecked
    $s.DecayUpkeep  = [bool]$Ctrl.ChkUpkeep.IsChecked
    $s.DecayScale   = $Ctrl.TxtDecayScale.Text.Trim()
    if ([int]::TryParse($Ctrl.TxtSaveInterval.Text.Trim(), [ref]$tmpInt) -and $tmpInt -ge 30) { $s.SaveInterval = $tmpInt }
    $s.ExtraArgs    = $Ctrl.TxtExtraArgs.Text.Trim()

    Save-Settings | Out-Null
    $Script:RconState.TargetUrl = "ws://127.0.0.1:$($s.RconPort)/$($s.RconPassword)"
    Update-JoinCommands
    $Ctrl.TxtFooterPath.Text = "Server: $(Resolve-ManagerPath $s.ServerDir)"
}

function Update-JoinCommands {
    $ips = Get-NetworkAddresses
    $port = $Script:Settings.GamePort
    $Ctrl.TxtJoinLan.Text = "client.connect $($ips.Lan):$port"
    if ($ips.Tailscale) {
        $Ctrl.TxtJoinTailscale.Text = "client.connect $($ips.Tailscale):$port"
        $Ctrl.BtnCopyTailscale.IsEnabled = $true
    } else {
        $Ctrl.TxtJoinTailscale.Text = '(Tailscale not detected)'
        $Ctrl.BtnCopyTailscale.IsEnabled = $false
    }
    $Ctrl.TxtJoinLocal.Text = "client.connect 127.0.0.1:$port"
}

function Send-RconCommand {
    param(
        [string]$Command,
        [int]$Identifier = 0,
        [string]$FooterLabel = ''
    )
    if ([string]::IsNullOrWhiteSpace($Command)) { return $false }
    if (-not $Script:RconState.Connected) {
        Set-Footer 'WebRCON is not connected. Start the server and wait for it to finish booting.'
        return $false
    }
    if ($Identifier -eq 0) {
        $Script:NextCmdId++
        $Identifier = $Script:NextCmdId
    }
    if (-not [string]::IsNullOrWhiteSpace($FooterLabel)) {
        $Script:PendingCommandLabels[$Identifier] = $FooterLabel
    }
    $Script:RconState.SendQueue.Enqueue(@{
        Identifier = $Identifier
        Message    = $Command
        Name       = 'RustServerManager'
    })
    if ($Identifier -ge 2000) {
        Enqueue-ConsoleLog "> $Command"
    }
    return $true
}

# ============================================================================
# BACKGROUND WEBRCON WORKER
# ============================================================================
function Start-WebRconWorker {
    $Script:RconState.TargetUrl = "ws://127.0.0.1:$($Script:Settings.RconPort)/$($Script:Settings.RconPassword)"
    $Script:RconRunspace = [runspacefactory]::CreateRunspace()
    $Script:RconRunspace.Open()
    $Script:RconPowerShell = [powershell]::Create()
    $Script:RconPowerShell.Runspace = $Script:RconRunspace

    [void]$Script:RconPowerShell.AddScript({
        param($State)
        $utf8 = [System.Text.Encoding]::UTF8

        while (-not $State.StopRequested) {
            if (-not $State.ServerRunning -or [string]::IsNullOrWhiteSpace($State.TargetUrl)) {
                $State.Connected = $false
                Start-Sleep -Milliseconds 1000
                continue
            }

            $ws = $null
            $cts = $null
            $ms = $null
            try {
                $ws = New-Object System.Net.WebSockets.ClientWebSocket
                $cts = New-Object System.Threading.CancellationTokenSource
                $cts.CancelAfter(4000)
                $uri = New-Object System.Uri($State.TargetUrl)
                $ws.ConnectAsync($uri, $cts.Token).GetAwaiter().GetResult()
                $cts.Dispose()
                $cts = $null

                $State.Connected = $true
                $State.LastError = ''
                $ts = (Get-Date).ToString('HH:mm:ss')
                $State.LogQueue.Enqueue("[$ts] [WebRCON] Connected to Rust server.")

                $buf = New-Object byte[] 65536
                $seg = New-Object System.ArraySegment[byte]($buf, 0, $buf.Length)
                $recvTask = $ws.ReceiveAsync($seg, [System.Threading.CancellationToken]::None)
                $ms = New-Object System.IO.MemoryStream
                $lastPoll = [DateTime]::MinValue

                while (-not $State.StopRequested -and $State.ServerRunning -and $ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                    $now = Get-Date
                    if (($now - $lastPoll).TotalSeconds -ge 3) {
                        $lastPoll = $now
                        $State.SendQueue.Enqueue(@{ Identifier = 1001; Message = 'serverinfo'; Name = 'RustServerManager' })
                        $State.SendQueue.Enqueue(@{ Identifier = 1002; Message = 'playerlist'; Name = 'RustServerManager' })
                    }

                    $item = $null
                    while ($State.SendQueue.TryDequeue([ref]$item)) {
                        try {
                            $json = $item | ConvertTo-Json -Compress
                            $bytes = $utf8.GetBytes($json)
                            $outSeg = New-Object System.ArraySegment[byte]($bytes, 0, $bytes.Length)
                            $ws.SendAsync($outSeg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [System.Threading.CancellationToken]::None).GetAwaiter().GetResult()
                        } catch { }
                    }

                    if ($recvTask.IsCompleted) {
                        $res = $recvTask.GetAwaiter().GetResult()
                        if ($res.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
                            break
                        }
                        if ($res.Count -gt 0) {
                            if (($ms.Length + $res.Count) -le 4194304) {
                                $ms.Write($buf, 0, $res.Count)
                            } else {
                                $ms.SetLength(0)
                            }
                        }
                        if ($res.EndOfMessage) {
                            $raw = $utf8.GetString($ms.ToArray())
                            $ms.SetLength(0)
                            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                                try {
                                    $pkt = $raw | ConvertFrom-Json
                                    if ($null -ne $pkt) {
                                        $idProp = $pkt.PSObject.Properties['Identifier']
                                        $msgProp = $pkt.PSObject.Properties['Message']
                                        $id = if ($null -ne $idProp -and $null -ne $idProp.Value) { [int]$idProp.Value } else { 0 }
                                        $msg = if ($null -ne $msgProp -and $null -ne $msgProp.Value) { [string]$msgProp.Value } else { '' }
                                        $trimmed = $msg.Trim()
                                        if ($id -eq 1001 -and $trimmed.StartsWith('{')) {
                                            $infoObj = $trimmed | ConvertFrom-Json
                                            if ($null -ne $infoObj -and -not ($infoObj -is [System.Array])) {
                                                $State.ServerInfo = $infoObj
                                                $State.LastInfoAt = Get-Date
                                            }
                                        } elseif ($id -eq 1002 -and $trimmed.StartsWith('[')) {
                                            $parsed = $trimmed | ConvertFrom-Json
                                            $cleanList = New-Object System.Collections.ArrayList
                                            if ($null -ne $parsed) {
                                                if ($parsed -is [System.Array]) {
                                                    foreach ($plObj in $parsed) {
                                                        if ($null -ne $plObj -and -not ($plObj -is [System.Array])) {
                                                            [void]$cleanList.Add($plObj)
                                                        }
                                                    }
                                                } else {
                                                    [void]$cleanList.Add($parsed)
                                                }
                                            }
                                            $State.PlayerList = $cleanList.ToArray()
                                        } elseif (-not [string]::IsNullOrWhiteSpace($msg)) {
                                            $ts2 = (Get-Date).ToString('HH:mm:ss')
                                            foreach ($line in ($msg -split "`r?`n")) {
                                                if (-not [string]::IsNullOrWhiteSpace($line)) {
                                                    $State.LogQueue.Enqueue("[$ts2] $line")
                                                }
                                            }
                                            if ($id -ge 2000) {
                                                $State.ReplyQueue.Enqueue(@{ Id = $id; Message = ($trimmed -replace "`r?`n", ' | ') })
                                            }
                                        }
                                    }
                                } catch { }
                            }
                        }
                        $recvTask = $ws.ReceiveAsync($seg, [System.Threading.CancellationToken]::None)
                    } else {
                        Start-Sleep -Milliseconds 80
                    }
                }
            } catch {
                $State.LastError = $_.Exception.Message
            } finally {
                $State.Connected = $false
                if ($null -ne $ms)  { try { $ms.Dispose() } catch { } }
                if ($null -ne $cts) { try { $cts.Dispose() } catch { } }
                if ($null -ne $ws)  { try { $ws.Dispose() } catch { } }
            }

            if (-not $State.StopRequested) {
                Start-Sleep -Milliseconds 2500
            }
        }
    }).AddArgument($Script:RconState)

    $Script:RconAsync = $Script:RconPowerShell.BeginInvoke()
}

# ============================================================================
# BACKGROUND INSTALLER / MODDING FRAMEWORK RUNNER
# ============================================================================
function Start-BackgroundInstallTask {
    param(
        [string]$ActionName,
        [scriptblock]$TaskBlock,
        [hashtable]$TaskArgs
    )
    if ($Script:InstallState.Busy) {
        [System.Windows.MessageBox]::Show('An installation or update task is already running. Please wait for it to finish.', 'Busy', 'OK', 'Information') | Out-Null
        return
    }
    Read-SettingsFromUI
    $Script:InstallState.Busy = $true
    $Script:InstallState.Completed = $false
    $Script:InstallState.Success = $true
    $Script:InstallState.LastAction = $ActionName
    $Script:InstallState.StatusText = "Running: $ActionName..."
    $Ctrl.TxtInstallerStatus.Text = $Script:InstallState.StatusText
    $Ctrl.MainTabs.SelectedIndex = 6

    Enqueue-InstallLog "=== Starting: $ActionName ==="

    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs

    [void]$ps.AddScript($TaskBlock).AddArgument($Script:InstallState).AddArgument($TaskArgs)
    $Script:ActiveInstallRS = $rs
    $Script:ActiveInstallPS = $ps
    $Script:ActiveInstallAsync = $ps.BeginInvoke()
}

$Script:RunSteamCmdBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue("[$((Get-Date).ToString('HH:mm:ss'))] $m") }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $steamDir   = $ArgsMap.SteamCmdDir
        $serverDir  = $ArgsMap.ServerDir
        $steamUrl   = $ArgsMap.SteamCmdUrl
        $reapplyMod = $ArgsMap.ReapplyMod
        $oxideUrl   = $ArgsMap.OxideUrl
        $carbonUrl  = $ArgsMap.CarbonUrl

        New-Item -ItemType Directory -Path $steamDir, $serverDir -Force | Out-Null
        $steamExe = Join-Path $steamDir 'steamcmd.exe'

        if (-not (Test-Path $steamExe)) {
            & $log 'SteamCMD not found. Downloading from Valve...'
            $zipPath = Join-Path $steamDir 'steamcmd.zip'
            Invoke-WebRequest -Uri $steamUrl -OutFile $zipPath -UseBasicParsing
            & $log 'Extracting steamcmd.zip...'
            [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $steamDir)
            Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
            & $log "SteamCMD ready at $steamExe"
        }

        & $log 'Running SteamCMD for Rust Dedicated Server (App ID 258550)...'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $steamExe
        $psi.Arguments = "+force_install_dir `"$serverDir`" +login anonymous +app_update 258550 validate +quit"
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true

        $proc = [System.Diagnostics.Process]::Start($psi)
        while (-not $proc.HasExited) {
            while (-not $proc.StandardOutput.EndOfStream) {
                $line = $proc.StandardOutput.ReadLine()
                if (-not [string]::IsNullOrWhiteSpace($line)) { & $log $line }
            }
            Start-Sleep -Milliseconds 100
        }
        $remOut = $proc.StandardOutput.ReadToEnd()
        if ($remOut) { foreach ($l in ($remOut -split "`r?`n")) { if ($l.Trim()) { & $log $l } } }
        $remErr = $proc.StandardError.ReadToEnd()
        if ($remErr) { foreach ($l in ($remErr -split "`r?`n")) { if ($l.Trim()) { & $log "[ERR] $l" } } }

        & $log "SteamCMD finished with exit code $($proc.ExitCode)."

        if ($reapplyMod -eq 'Oxide') {
            & $log 'Re-applying Oxide (uMod) after server update...'
            $tmpZip = Join-Path $env:TEMP "Oxide.Rust.$(Get-Random).zip"
            Invoke-WebRequest -Uri $oxideUrl -OutFile $tmpZip -UseBasicParsing
            Expand-Archive -LiteralPath $tmpZip -DestinationPath $serverDir -Force
            Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
            & $log 'Oxide (uMod) updated successfully.'
        } elseif ($reapplyMod -eq 'Carbon') {
            & $log 'Re-applying Carbon after server update...'
            $tmpZip = Join-Path $env:TEMP "Carbon.Win.$(Get-Random).zip"
            Invoke-WebRequest -Uri $carbonUrl -OutFile $tmpZip -UseBasicParsing
            Expand-Archive -LiteralPath $tmpZip -DestinationPath $serverDir -Force
            Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
            & $log 'Carbon updated successfully.'
        }

        $State.Success = ($proc.ExitCode -eq 0 -or (Test-Path (Join-Path $serverDir 'RustDedicated.exe')))
        & $log '=== Completed ==='
    } catch {
        $State.Success = $false
        & $log "[ERROR] $($_.Exception.Message)"
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = if ($State.Success) { 'Completed successfully' } else { 'Finished with errors' }
    }
}

$Script:InstallModBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue("[$((Get-Date).ToString('HH:mm:ss'))] $m") }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $serverDir = $ArgsMap.ServerDir
        $targetMod = $ArgsMap.TargetMod
        $url       = $ArgsMap.Url

        if (-not (Test-Path (Join-Path $serverDir 'RustDedicated.exe'))) {
            throw "RustDedicated.exe not found in $serverDir. Install the Rust server first."
        }

        if ($targetMod -eq 'Oxide') {
            foreach ($cf in @('winhttp.dll', 'doorstop_config.ini')) {
                $p = Join-Path $serverDir $cf
                if (Test-Path $p) {
                    Remove-Item -LiteralPath $p -Force
                    & $log "Removed Carbon loader file: $cf (carbon\plugins preserved)"
                }
            }
            $tmpZip = Join-Path $env:TEMP "Oxide.Rust.$(Get-Random).zip"
            & $log "Downloading Oxide (uMod) from $url ..."
            Invoke-WebRequest -Uri $url -OutFile $tmpZip -UseBasicParsing
            & $log "Extracting Oxide into $serverDir ..."
            Expand-Archive -LiteralPath $tmpZip -DestinationPath $serverDir -Force
            Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
            New-Item -ItemType Directory -Path (Join-Path $serverDir 'oxide\plugins'), (Join-Path $serverDir 'oxide\plugins_disabled'), (Join-Path $serverDir 'oxide\config') -Force | Out-Null
            & $log 'Oxide (uMod) installed successfully!'
        } elseif ($targetMod -eq 'Carbon') {
            $tmpZip = Join-Path $env:TEMP "Carbon.Win.$(Get-Random).zip"
            & $log "Downloading Carbon from $url ..."
            Invoke-WebRequest -Uri $url -OutFile $tmpZip -UseBasicParsing
            & $log "Extracting Carbon into $serverDir ..."
            Expand-Archive -LiteralPath $tmpZip -DestinationPath $serverDir -Force
            Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
            New-Item -ItemType Directory -Path (Join-Path $serverDir 'carbon\plugins'), (Join-Path $serverDir 'carbon\plugins_disabled'), (Join-Path $serverDir 'carbon\configs') -Force | Out-Null
            & $log 'Carbon installed successfully! (Oxide plugins folder preserved if present)'
        }

        $State.Success = $true
        & $log '=== Completed ==='
    } catch {
        $State.Success = $false
        & $log "[ERROR] $($_.Exception.Message)"
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = if ($State.Success) { 'Completed successfully' } else { 'Finished with errors' }
    }
}

$Script:RevertVanillaBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue("[$((Get-Date).ToString('HH:mm:ss'))] $m") }
    try {
        $serverDir = $ArgsMap.ServerDir
        $steamDir  = $ArgsMap.SteamCmdDir
        $steamExe  = Join-Path $steamDir 'steamcmd.exe'

        foreach ($cf in @('winhttp.dll', 'doorstop_config.ini')) {
            $p = Join-Path $serverDir $cf
            if (Test-Path $p) {
                Remove-Item -LiteralPath $p -Force
                & $log "Removed Carbon loader file: $cf"
            }
        }
        $managedDir = Join-Path $serverDir 'RustDedicated_Data\Managed'
        if (Test-Path $managedDir) {
            Get-ChildItem -Path $managedDir -Filter 'Oxide*.dll' -ErrorAction SilentlyContinue | ForEach-Object {
                Remove-Item -LiteralPath $_.FullName -Force
                & $log "Removed Oxide DLL: $($_.Name)"
            }
        }
        if (Test-Path $steamExe) {
            & $log 'Validating stock Rust files via SteamCMD (saves & plugin folders are preserved)...'
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $steamExe
            $psi.Arguments = "+force_install_dir `"$serverDir`" +login anonymous +app_update 258550 validate +quit"
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            while (-not $proc.HasExited) {
                while (-not $proc.StandardOutput.EndOfStream) {
                    $line = $proc.StandardOutput.ReadLine()
                    if (-not [string]::IsNullOrWhiteSpace($line)) { & $log $line }
                }
                Start-Sleep -Milliseconds 100
            }
            & $log "Validation finished (exit code $($proc.ExitCode))."
        }
        & $log 'Server reverted to Vanilla. World saves and plugin folders were kept intact.'
        $State.Success = $true
    } catch {
        $State.Success = $false
        & $log "[ERROR] $($_.Exception.Message)"
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = if ($State.Success) { 'Reverted to Vanilla' } else { 'Finished with errors' }
    }
}

# ============================================================================
# SERVER START / STOP / BACKUP / WIPE / PLUGINS FUNCTIONS
# ============================================================================
function Write-ServerCfg {
    $s = $Script:Settings
    $serverDir = Resolve-ManagerPath $s.ServerDir
    $cfgDir = Join-Path $serverDir "server\$($s.Identity)\cfg"
    if (Test-Path $serverDir) {
        New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
        $cfgPath = Join-Path $cfgDir 'server.cfg'
        $pveVal = if ($s.PvE) { 'true' } else { 'false' }
        $upkeepVal = if ($s.DecayUpkeep) { 'true' } else { 'false' }
        $safeHost = ([string]$s.Hostname) -replace '"', "'"
            $safeDesc = ConvertTo-ServerConsoleValue ([string]$s.Description)
        $safeHdr  = ([string]$s.HeaderImage) -replace '"', ''
        $safeUrl  = ([string]$s.ServerUrl) -replace '"', ''
        $lines = @(
            "server.hostname `"$safeHost`""
            "server.description `"$safeDesc`""
            "server.headerimage `"$safeHdr`""
            "server.url `"$safeUrl`""
            "server.maxplayers $($s.MaxPlayers)"
            "server.pve $pveVal"
            "decay.scale $($s.DecayScale)"
            "decay.upkeep $upkeepVal"
            "server.saveinterval $($s.SaveInterval)"
        )
        if ([bool]$s.NoRespawnCooldown) {
            $lines += 'server.respawntimeadditionbag -10000'
            $lines += 'server.respawntimeadditionbed -10000'
        } else {
            $lines += 'server.respawntimeadditionbag 0'
            $lines += 'server.respawntimeadditionbed 0'
        }
        [System.IO.File]::WriteAllLines($cfgPath, $lines, [System.Text.Encoding]::UTF8)
        [System.IO.File]::WriteAllLines($cfgPath, $lines, [System.Text.Encoding]::UTF8)
    }
}

function Start-RustServer {
    Read-SettingsFromUI
    $existing = Get-RustServerProcess
    if ($null -ne $existing) {
        Set-Footer "RustDedicated is already running (PID $($existing.Id))."
        return
    }
    $s = $Script:Settings
    $serverDir = Resolve-ManagerPath $s.ServerDir
    $exe = Join-Path $serverDir 'RustDedicated.exe'
    if (-not (Test-Path $exe)) {
        $ans = [System.Windows.MessageBox]::Show(
            "RustDedicated.exe was not found in:`n$serverDir`n`nWould you like to open the Setup & Installer tab to install it now?",
            'Server Not Installed', 'YesNo', 'Question'
        )
        if ($ans -eq 'Yes') { $Ctrl.MainTabs.SelectedIndex = 6 }
        return
    }

    Write-ServerCfg
    $pveVal = if ($s.PvE) { 'true' } else { 'false' }
    $upkeepVal = if ($s.DecayUpkeep) { 'true' } else { 'false' }

    $argParts = @(
        '-batchmode',
        '-nographics',
        "+server.port $($s.GamePort)",
        "+server.queryport $($s.QueryPort)",
        "+app.port $($s.AppPort)",
        "+rcon.port $($s.RconPort)",
        "+rcon.password `"$($s.RconPassword)`"",
        '+rcon.web 1',
        '+rcon.ip 0.0.0.0',
        "+server.identity `"$($s.Identity)`"",
        '+server.hostname "' + (ConvertTo-ServerConsoleValue ([string]$s.Hostname)) + '"'
        '+server.description "' + (ConvertTo-ServerConsoleValue ([string]$s.Description)) + '"'
        "+server.maxplayers $($s.MaxPlayers)",
        '+server.level "Procedural Map"',
        "+server.seed $($s.Seed)",
        "+server.worldsize $($s.WorldSize)",
        "+server.saveinterval $($s.SaveInterval)",
        "+server.pve $pveVal",
        "+decay.scale $($s.DecayScale)",
        "+decay.upkeep $upkeepVal"
    )
    if (-not [string]::IsNullOrWhiteSpace([string]$s.HeaderImage)) {
        $argParts += "+server.headerimage `"$(([string]$s.HeaderImage) -replace '"', '')`""
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$s.ServerUrl)) {
        $argParts += "+server.url `"$(([string]$s.ServerUrl) -replace '"', '')`""
    }
    if (-not [string]::IsNullOrWhiteSpace($s.ExtraArgs)) {
        $argParts += $s.ExtraArgs
    }

    $fullArgs = $argParts -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $fullArgs
    $psi.WorkingDirectory = $serverDir
    $psi.UseShellExecute = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Minimized
    $proc = [System.Diagnostics.Process]::Start($psi)

    $Script:ServerStartTime = Get-Date
    $Script:RconState.TargetUrl = "ws://127.0.0.1:$($s.RconPort)/$($s.RconPassword)"
    $Script:RconState.ServerRunning = $true
    Enqueue-ConsoleLog "Started RustDedicated.exe (PID $($proc.Id)) - waiting for WebRCON..."
    Set-Footer "Rust Server started (PID $($proc.Id)). Initial map generation can take 1-3 minutes."
}

function Stop-RustServer {
    param([switch]$Silent)
    $proc = Get-RustServerProcess
    if ($null -eq $proc) {
        if (-not $Silent) { Set-Footer 'Server is not running.' }
        return
    }
    Set-Footer 'Stopping server gracefully (saving world)...'
    if ($Script:RconState.Connected) {
        Send-RconCommand -Command 'server.save' | Out-Null
        Start-Sleep -Milliseconds 1200
        Send-RconCommand -Command 'quit' | Out-Null
        for ($i = 0; $i -lt 24; $i++) {
            Start-Sleep -Milliseconds 500
            if ($proc.HasExited) { break }
        }
    }
    if (-not $proc.HasExited) {
        try {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        } catch { }
    }
    $Script:RconState.ServerRunning = $false
    $Script:RconState.Connected = $false
    $Script:RconState.ServerInfo = $null
    $Script:RconState.PlayerList = @()
    $Script:ServerStartTime = $null
    Enqueue-ConsoleLog 'Rust server stopped.'
    Set-Footer 'Rust server stopped.'
}

function Invoke-WorldBackup {
    Read-SettingsFromUI
    $s = $Script:Settings
    $serverDir  = Resolve-ManagerPath $s.ServerDir
    $backupsDir = Resolve-ManagerPath $s.BackupsDir
    $worldDir   = Join-Path $serverDir "server\$($s.Identity)"
    if (-not (Test-Path $worldDir)) {
        Set-Footer "No world folder found yet at $worldDir."
        return $null
    }
    New-Item -ItemType Directory -Path $backupsDir -Force | Out-Null
    $stamp = (Get-Date).ToString('yyyyMMdd_HHmmss')
    $zipPath = Join-Path $backupsDir "world_$($s.Identity)_$stamp.zip"
    if ($Script:RconState.Connected) {
        Send-RconCommand -Command 'server.save' | Out-Null
        Start-Sleep -Milliseconds 800
    }
    Compress-Archive -Path "$worldDir\*" -DestinationPath $zipPath -Force
    Set-Footer "World backup created: $zipPath"
    return $zipPath
}

function Invoke-Wipe {
    param([switch]$FullWipe)
    Read-SettingsFromUI
    $proc = Get-RustServerProcess
    if ($null -ne $proc) {
        [System.Windows.MessageBox]::Show('Please stop the Rust server before performing a wipe.', 'Server Running', 'OK', 'Warning') | Out-Null
        return
    }
    $wipeLabel = if ($FullWipe) { 'FULL WIPE (Map + Blueprints)' } else { 'MAP WIPE (Keep Blueprints)' }
    $ans = [System.Windows.MessageBox]::Show(
        "Perform $wipeLabel for identity '$($Script:Settings.Identity)'?`n`nAn automatic backup ZIP will be saved to your backups folder first.",
        "Confirm $wipeLabel", 'YesNo', 'Warning'
    )
    if ($ans -ne 'Yes') { return }

    $serverDir = Resolve-ManagerPath $Script:Settings.ServerDir
    $worldDir  = Join-Path $serverDir "server\$($Script:Settings.Identity)"
    if (-not (Test-Path $worldDir)) {
        [System.Windows.MessageBox]::Show("No world directory found at:`n$worldDir", 'Nothing to Wipe', 'OK', 'Information') | Out-Null
        return
    }

    $zip = Invoke-WorldBackup
    $removed = 0
    $patterns = @('*.map', '*.sav', '*.sav.*')
    if ($FullWipe) { $patterns += @('player.blueprints.*.db*') }

    foreach ($pat in $patterns) {
        Get-ChildItem -Path $worldDir -Filter $pat -File -ErrorAction SilentlyContinue | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force
            $removed++
        }
    }

    $newSeedAns = [System.Windows.MessageBox]::Show(
        "Wipe complete ($removed files removed; backup saved to $zip).`n`nGenerate a new random map seed?",
        'New Seed?', 'YesNo', 'Question'
    )
    if ($newSeedAns -eq 'Yes') {
        $Script:Settings.Seed = Get-Random -Minimum 10000 -Maximum 2147483647
        $Ctrl.TxtSeed.Text = [string]$Script:Settings.Seed
        Save-Settings | Out-Null
    }
    Set-Footer "$wipeLabel complete ($removed files removed)."
}

function Get-ActivePluginDirs {
    $serverDir = Resolve-ManagerPath $Script:Settings.ServerDir
    $fw = Get-DetectedFramework -ServerDir $serverDir
    if ($fw -eq 'Carbon') {
        return @{
            Framework = 'Carbon'
            Enabled   = Join-Path $serverDir 'carbon\plugins'
            Disabled  = Join-Path $serverDir 'carbon\plugins_disabled'
            Configs   = Join-Path $serverDir 'carbon\configs'
            ReloadCmd = 'c.reload'
        }
    } elseif ($fw -eq 'Oxide') {
        return @{
            Framework = 'Oxide'
            Enabled   = Join-Path $serverDir 'oxide\plugins'
            Disabled  = Join-Path $serverDir 'oxide\plugins_disabled'
            Configs   = Join-Path $serverDir 'oxide\config'
            ReloadCmd = 'o.reload'
        }
    }
    return @{
        Framework = $fw
        Enabled   = ''
        Disabled  = ''
        Configs   = ''
        ReloadCmd = ''
    }
}

function Refresh-PluginsGrid {
    $dirs = Get-ActivePluginDirs
    $Ctrl.TxtModTabFramework.Text = $dirs.Framework
    $items = New-Object System.Collections.ArrayList

    if ($dirs.Enabled -and (Test-Path $dirs.Enabled)) {
        Get-ChildItem -Path $dirs.Enabled -Filter '*.cs' -File -ErrorAction SilentlyContinue | ForEach-Object {
            [void]$items.Add([pscustomobject]@{
                Name     = $_.BaseName
                Status   = 'Enabled'
                FileName = $_.Name
                FullPath = $_.FullName
                SizeKB   = [math]::Round($_.Length / 1KB, 1)
                Modified = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
            })
        }
    }
    if ($dirs.Disabled -and (Test-Path $dirs.Disabled)) {
        Get-ChildItem -Path $dirs.Disabled -Filter '*.cs' -File -ErrorAction SilentlyContinue | ForEach-Object {
            [void]$items.Add([pscustomobject]@{
                Name     = $_.BaseName
                Status   = 'Disabled'
                FileName = $_.Name
                FullPath = $_.FullName
                SizeKB   = [math]::Round($_.Length / 1KB, 1)
                Modified = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
            })
        }
    }
    $Ctrl.GridPlugins.ItemsSource = $items
    $Ctrl.TxtPluginsHeader.Text = "Installed Plugins (.cs) - $($items.Count) found"
}


# ============================================================================
# PUBLIC / PRIVATE NETWORK MODE (Windows Firewall)
# ============================================================================
$Script:NetPrivateRemote = @('LocalSubnet', '100.64.0.0/10')
$Script:NetModeBusy = $false
$Script:PublicIpText = ''
$Script:PublicIpPS = $null
$Script:PublicIpAsync = $null
$Script:PublicIpTimer = $null

function Get-ManagerFirewallRuleDefs {
    $s = $Script:Settings
    return @(
        @{ Name = 'Rust Server - Game (UDP)';   Proto = 'UDP'; Port = [int]$s.GamePort;  Kind = 'Game' },
        @{ Name = 'Rust Server - Game (TCP)';   Proto = 'TCP'; Port = [int]$s.GamePort;  Kind = 'Game' },
        @{ Name = 'Rust Server - Query (UDP)';  Proto = 'UDP'; Port = [int]$s.QueryPort; Kind = 'Game' },
        @{ Name = 'Rust Server - Rust+ (TCP)';  Proto = 'TCP'; Port = [int]$s.AppPort;   Kind = 'Game' },
        @{ Name = 'Rust Server - WebRCON (TCP)'; Proto = 'TCP'; Port = [int]$s.RconPort; Kind = 'Rcon' }
    )
}

function Get-RemoteScopeKind {
    param([string]$Remote)
    $parts = @(([string]$Remote -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($parts.Count -eq 1 -and $parts[0] -ieq 'Any') { return 'Any' }
    $norm = @($parts | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
    $hasLocal = ($norm -contains 'localsubnet')
    $hasTail = [bool](@($norm | Where-Object { $_ -like '100.64.0.0/10' -or $_ -like '100.64.0.0/255.192.0.0' }).Count)
    if ($hasLocal -and $hasTail -and $norm.Count -eq 2) { return 'Private' }
    return 'Other'
}

function Get-ServerProgramRuleState {
    # Windows-created program rules for this server's exe (not owned by the manager; never modified).
    $result = @{ Found = $false; OpenAny = $false; Summary = '' }
    try {
        $exe = Join-Path (Resolve-ManagerPath $Script:Settings.ServerDir) 'RustDedicated.exe'
        $filters = @(Get-NetFirewallApplicationFilter -Program $exe -ErrorAction SilentlyContinue)
        $bits = @()
        foreach ($flt in $filters) {
            $rule = $flt | Get-NetFirewallRule -ErrorAction SilentlyContinue
            if ($null -eq $rule) { continue }
            if ([string]$rule.Direction -ne 'Inbound' -or [string]$rule.Action -ne 'Allow') { continue }
            $af = $rule | Get-NetFirewallAddressFilter
            $pf = $rule | Get-NetFirewallPortFilter
            $remote = (@($af.RemoteAddress) | ForEach-Object { [string]$_ }) -join ','
            $result.Found = $true
            if ([string]$rule.Enabled -eq 'True' -and (Get-RemoteScopeKind $remote) -eq 'Any') { $result.OpenAny = $true }
            $bits += ('{0} {1} remote={2} enabled={3}' -f $pf.Protocol, $pf.LocalPort, $remote, $rule.Enabled)
        }
        $result.Summary = $bits -join '; '
    } catch { }
    return $result
}

function Get-ManagerFirewallSnapshot {
    $rows = New-Object System.Collections.ArrayList
    foreach ($d in (Get-ManagerFirewallRuleDefs)) {
        $rules = @(Get-NetFirewallRule -DisplayName $d.Name -ErrorAction SilentlyContinue)
        if ($rules.Count -eq 0) {
            [void]$rows.Add([pscustomobject]@{ Name = $d.Name; Kind = $d.Kind; Exists = $false; Enabled = ''; Remote = ''; Scope = 'Missing'; Proto = $d.Proto; Port = [string]$d.Port })
            continue
        }
        foreach ($rule in $rules) {
            $af = $rule | Get-NetFirewallAddressFilter
            $pf = $rule | Get-NetFirewallPortFilter
            $remote = (@($af.RemoteAddress) | ForEach-Object { [string]$_ }) -join ','
            $scope = Get-RemoteScopeKind $remote
            if ([string]$rule.Enabled -ne 'True' -or [string]$rule.Action -ne 'Allow') { $scope = 'Other' }
            [void]$rows.Add([pscustomobject]@{ Name = $d.Name; Kind = $d.Kind; Exists = $true; Enabled = [string]$rule.Enabled; Remote = $remote; Scope = $scope; Proto = [string]$pf.Protocol; Port = ($pf.LocalPort -join ',') })
        }
    }
    return $rows.ToArray()
}

function Get-DetectedNetworkMode {
    $snap = @(Get-ManagerFirewallSnapshot)
    $prog = Get-ServerProgramRuleState
    $present = @($snap | Where-Object { $_.Exists })
    $info = @{ Mode = 'Unknown'; Source = ''; Snapshot = $snap; Program = $prog; RconLimited = $false }
    $rcon = @($snap | Where-Object { $_.Kind -eq 'Rcon' -and $_.Exists })
    $info.RconLimited = ($rcon.Count -gt 0 -and @($rcon | Where-Object { $_.Scope -ne 'Private' }).Count -eq 0 -and -not $prog.OpenAny)
    if ($present.Count -eq 0) {
        $info.Source = 'program'
        if ($prog.OpenAny) { $info.Mode = 'Public' }
        elseif ($prog.Found) { $info.Mode = 'Private' }
        else { $info.Mode = 'Public' }
        return $info
    }
    $info.Source = 'manager'
    if ($present.Count -lt $snap.Count) { $info.Mode = 'Incomplete'; return $info }
    $game = @($snap | Where-Object { $_.Kind -eq 'Game' })
    $gamePrivate = (@($game | Where-Object { $_.Scope -ne 'Private' }).Count -eq 0)
    $gamePublic = (@($game | Where-Object { $_.Scope -ne 'Any' }).Count -eq 0)
    $rconOk = (@($rcon | Where-Object { $_.Scope -ne 'Private' }).Count -eq 0)
    if ($gamePrivate -and $rconOk) { $info.Mode = 'Private' }
    elseif ($gamePublic -and $rconOk) { $info.Mode = 'Public' }
    elseif ($gamePublic) { $info.Mode = 'Public' }
    else { $info.Mode = 'Mixed' }
    return $info
}

function Get-SavedNetworkMode {
    $m = ''
    try { $m = [string]$Script:Settings.NetworkMode } catch { $m = '' }
    if ($m -eq 'Public' -or $m -eq 'Private') { return $m }
    return ''
}

function New-NetworkModeHelperScript {
    param(
        [ValidateSet('Private', 'Public')][string]$Mode,
        [string]$ResultPath
    )
    $gameRemote = if ($Mode -eq 'Public') { "@('Any')" } else { "@('LocalSubnet','100.64.0.0/10')" }
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('$ErrorActionPreference = ''Continue''')
    [void]$lines.Add('$resultPath = ''' + $ResultPath.Replace("'", "''") + '''')
    [void]$lines.Add('try {')
    [void]$lines.Add('  $rules = @(')
    foreach ($d in (Get-ManagerFirewallRuleDefs)) {
        $remote = if ($d.Kind -eq 'Rcon') { "@('LocalSubnet','100.64.0.0/10')" } else { $gameRemote }
        [void]$lines.Add("    @{ Name='$($d.Name)'; Proto='$($d.Proto)'; Port=$([int]$d.Port); Remote=$remote }")
    }
    [void]$lines.Add('  )')
    [void]$lines.Add('  foreach ($r in $rules) {')
    [void]$lines.Add('    Get-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue')
    [void]$lines.Add('    New-NetFirewallRule -DisplayName $r.Name -Direction Inbound -Action Allow -Protocol $r.Proto -LocalPort $r.Port -RemoteAddress $r.Remote -Description ''Rust Server Manager rule'' | Out-Null')
    [void]$lines.Add('  }')
    [void]$lines.Add('  $problems = @()')
  [void]$lines.Add('  foreach ($r in $rules) {')
  [void]$lines.Add('    $found = @(Get-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue)')
  [void]$lines.Add('    if ($found.Count -ne 1) { $problems += ($r.Name + '' count='' + $found.Count); continue }')
  [void]$lines.Add('    foreach ($f in $found) {')
  [void]$lines.Add('      $af = $f | Get-NetFirewallAddressFilter')
  [void]$lines.Add('      $actual = @(@($af.RemoteAddress) | ForEach-Object { ([string]$_).ToLowerInvariant() -replace ''/255\.192\.0\.0$'', ''/10'' } | Sort-Object)')
  [void]$lines.Add('      $want = @(@($r.Remote) | ForEach-Object { ([string]$_).ToLowerInvariant() } | Sort-Object)')
  [void]$lines.Add('      if (($actual -join '','') -ne ($want -join '','')) { $problems += ($r.Name + '' remote='' + ($actual -join '','')) }')
  [void]$lines.Add('    }')
  [void]$lines.Add('  }')
  [void]$lines.Add('  if ($problems.Count -eq 0) { Set-Content -LiteralPath $resultPath -Value ''OK'' -Encoding ASCII }')
  [void]$lines.Add('  else { Set-Content -LiteralPath $resultPath -Value (''FAIL: '' + ($problems -join ''; '')) -Encoding ASCII; exit 1 }')
    [void]$lines.Add('} catch {')
    [void]$lines.Add('  Set-Content -LiteralPath $resultPath -Value (''FAIL: '' + $_.Exception.Message) -Encoding ASCII')
    [void]$lines.Add('  exit 1')
    [void]$lines.Add('}')
    return ($lines -join [Environment]::NewLine)
}

function Invoke-NetworkModeFirewallChange {
    param([ValidateSet('Private', 'Public')][string]$Mode)
    $stamp = [guid]::NewGuid().ToString('N')
    $resultPath = Join-Path $env:TEMP ('RustServerManager_NetMode_Result_' + $stamp + '.txt')
    $scriptPath = Join-Path $env:TEMP ('RustServerManager_NetMode_' + $stamp + '.ps1')
    $body = New-NetworkModeHelperScript -Mode $Mode -ResultPath $resultPath
    [System.IO.File]::WriteAllText($scriptPath, $body, (New-Object System.Text.UTF8Encoding $true))
    $outcome = @{ Ok = $false; Cancelled = $false; Message = '' }
    try {
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if ($isAdmin) {
            $p = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $scriptPath + '"')) -Wait -PassThru -WindowStyle Hidden
        } else {
            $p = Start-Process powershell.exe -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $scriptPath + '"')) -Wait -PassThru -WindowStyle Hidden
        }
        if (Test-Path -LiteralPath $resultPath) {
            $txt = ([string](Get-Content -LiteralPath $resultPath -Raw)).Trim()
            if ($txt -eq 'OK') { $outcome.Ok = $true }
            else { $outcome.Message = $txt }
        } else {
            $outcome.Message = 'The firewall helper did not report a result.'
        }
    } catch {
        $msg = [string]$_.Exception.Message
        if ($msg -match '(?i)cancel') {
            $outcome.Cancelled = $true
            $outcome.Message = $msg
        } else {
            $outcome.Message = $msg
        }
    } finally {
        Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    }
    return $outcome
}

function Format-FirewallSnapshotText {
    param($Snapshot)
    $parts = @()
    foreach ($row in @($Snapshot)) {
        if ($row.Exists) { $parts += ('{0}: {1}' -f $row.Name, $row.Remote) }
        else { $parts += ('{0}: not created' -f $row.Name) }
    }
    return ($parts -join '   |   ')
}

function Update-NetworkModeUI {
    try {
        $info = Get-DetectedNetworkMode
        $mode = [string]$info.Mode
        $brush = [System.Windows.Media.BrushConverter]::new()
        switch ($mode) {
            'Private' { $Ctrl.TxtNetworkModeBadge.Text = 'PRIVATE'; $Ctrl.BadgeNetworkMode.Background = $brush.ConvertFromString('#166534') }
            'Public'  { $Ctrl.TxtNetworkModeBadge.Text = 'PUBLIC';  $Ctrl.BadgeNetworkMode.Background = $brush.ConvertFromString('#B45309') }
            'Mixed'   { $Ctrl.TxtNetworkModeBadge.Text = 'MIXED';   $Ctrl.BadgeNetworkMode.Background = $brush.ConvertFromString('#991B1B') }
            'Incomplete' { $Ctrl.TxtNetworkModeBadge.Text = 'INCOMPLETE'; $Ctrl.BadgeNetworkMode.Background = $brush.ConvertFromString('#991B1B') }
            default   { $Ctrl.TxtNetworkModeBadge.Text = 'UNKNOWN'; $Ctrl.BadgeNetworkMode.Background = $brush.ConvertFromString('#374151') }
        }
        $saved = Get-SavedNetworkMode
        $detail = Format-FirewallSnapshotText $info.Snapshot
        if ($info.Source -eq 'program') {
            $detail = 'Manager firewall rules have not been created yet. Current access comes from the Windows program rules for RustDedicated.exe. ' + $detail
        }
        $Ctrl.TxtNetworkModeDetail.Text = $detail

        $note = 'Private limits game (UDP/TCP 28015), query (UDP 28017) and Rust+ (TCP 28082) to this local network plus Tailscale (100.64.0.0/10). Public allows those from anywhere. RCON (TCP 28016) stays limited to the local network plus Tailscale in both modes. Changing mode asks for Windows administrator permission.'
        if ($info.Program.OpenAny) {
            $note += ' Note: Windows also has program rules named "rustdedicated" for this server that allow inbound traffic from any address. This switch does not change those rules, so Private only limits the manager''s own rules.'
        }
        if ($saved) { $note += (' Saved mode: {0}.' -f $saved) }
        $Ctrl.TxtNetworkModeNote.Text = $note

        if ($mode -eq 'Public') {
            $lan = (Get-NetworkAddresses).Lan
            $pub = if ($Script:PublicIpText) { $Script:PublicIpText } else { 'looking up...' }
            $check = @(
                ('Router checklist (forward to this PC, LAN IP {0}):' -f $lan),
                '  [ ] UDP 28015 (game)',
                '  [ ] UDP 28017 (Steam query / server list)',
                '  [ ] TCP 28082 - only needed for the Rust+ app',
                ('Public IP: {0}. The server name shows properly in the server browser only once the server is reachable from the internet.' -f $pub)
            ) -join [Environment]::NewLine
            $Ctrl.TxtPublicChecklist.Text = $check
            $Ctrl.PanelPublicChecklist.Visibility = 'Visible'
        } else {
            $Ctrl.PanelPublicChecklist.Visibility = 'Collapsed'
        }
        return $info
    } catch {
        Write-CrashLog -Context 'Update-NetworkModeUI' -ErrorObject $_
        return $null
    }
}

function Set-NetworkMode {
    param([ValidateSet('Private', 'Public')][string]$Mode)
    if ($Script:NetModeBusy) { return }
    $Script:NetModeBusy = $true
    try {
        Set-Footer ("Applying {0} mode. Approve the Windows administrator prompt if it appears..." -f $Mode)
        try { $Ctrl.TxtFooterMsg.Dispatcher.Invoke([action]{}, [System.Windows.Threading.DispatcherPriority]::Render) } catch { }
        $outcome = Invoke-NetworkModeFirewallChange -Mode $Mode
        $info = Update-NetworkModeUI
        $actual = if ($null -ne $info) { [string]$info.Mode } else { 'Unknown' }
        if ($outcome.Cancelled) {
            Set-Footer ("Firewall change cancelled at the administrator prompt. Mode unchanged ({0})." -f $actual)
            Enqueue-InstallLog 'Public/Private change cancelled at the UAC prompt.'
            return
        }
        if (-not $outcome.Ok) {
            Set-Footer ("Firewall change failed: {0}. Current mode: {1}." -f $outcome.Message, $actual)
            Enqueue-InstallLog ("[WARN] Public/Private change failed: {0}" -f $outcome.Message)
            return
        }
        if ($actual -eq $Mode) {
            $Script:Settings.NetworkMode = $Mode
            Save-Settings | Out-Null
            Set-Footer ("Server access set to {0}. Firewall rules re-checked and confirmed." -f $Mode)
            Enqueue-InstallLog ("Server access set to {0}." -f $Mode)
        } else {
            if ($actual -eq 'Public' -or $actual -eq 'Private') {
                $Script:Settings.NetworkMode = $actual
                Save-Settings | Out-Null
            }
            Set-Footer ("Requested {0}, but the firewall rules now read as {1}." -f $Mode, $actual)
        }
        Update-NetworkModeUI | Out-Null
    } catch {
        Write-CrashLog -Context 'Set-NetworkMode' -ErrorObject $_
        Set-Footer ('Could not change server access: ' + $_.Exception.Message)
    } finally {
        $Script:NetModeBusy = $false
    }
}

function Start-PublicIpLookup {
    try {
        if ($null -ne $Script:PublicIpAsync) { return }
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript({
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                $wc = New-Object System.Net.WebClient
                return ([string]$wc.DownloadString('https://api.ipify.org')).Trim()
            } catch {
                return ''
            }
        })
        $Script:PublicIpPS = $ps
        $Script:PublicIpAsync = $ps.BeginInvoke()
        $Script:PublicIpTimer = New-Object System.Windows.Threading.DispatcherTimer
        $Script:PublicIpTimer.Interval = [TimeSpan]::FromMilliseconds(500)
        $Script:PublicIpTimer.Add_Tick({
            try {
                if ($null -eq $Script:PublicIpAsync -or -not $Script:PublicIpAsync.IsCompleted) { return }
                $Script:PublicIpTimer.Stop()
                $res = @($Script:PublicIpPS.EndInvoke($Script:PublicIpAsync))
                $ip = if ($res.Count -gt 0) { [string]$res[0] } else { '' }
                if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') { $Script:PublicIpText = $ip } else { $Script:PublicIpText = 'unavailable' }
                Update-NetworkModeUI | Out-Null
            } catch {
                $Script:PublicIpText = 'unavailable'
            }
        })
        $Script:PublicIpTimer.Start()
    } catch {
        Write-CrashLog -Context 'Start-PublicIpLookup' -ErrorObject $_
    }
}

function Initialize-NetworkMode {
    try {
        $info = Get-DetectedNetworkMode
        $saved = Get-SavedNetworkMode
        if (-not $saved -and $null -ne $info -and ($info.Mode -eq 'Public' -or $info.Mode -eq 'Private')) {
            $Script:Settings.NetworkMode = [string]$info.Mode
            Save-Settings | Out-Null
        }
        Update-NetworkModeUI | Out-Null
        Start-PublicIpLookup
    } catch {
        Write-CrashLog -Context 'Initialize-NetworkMode' -ErrorObject $_
    }
}


function Invoke-FirewallSetup {
    try {
        $mode = Get-SavedNetworkMode
        if (-not $mode) {
            $detected = Get-DetectedNetworkMode
            if ($detected.Mode -eq 'Private') { $mode = 'Private' } else { $mode = 'Public' }
        }
        Enqueue-InstallLog ("Configuring Windows Firewall rules for {0} mode..." -f $mode)
        $outcome = Invoke-NetworkModeFirewallChange -Mode $mode
        $info = Update-NetworkModeUI
        $actual = if ($null -ne $info) { [string]$info.Mode } else { 'Unknown' }
        if ($outcome.Cancelled) {
            Enqueue-InstallLog '[WARN] Firewall setup cancelled at the administrator prompt.'
            Set-Footer 'Firewall setup cancelled.'
        } elseif (-not $outcome.Ok) {
            Enqueue-InstallLog ("[WARN] Firewall setup failed: {0}" -f $outcome.Message)
            Set-Footer 'Firewall setup failed.'
        } else {
            if ($actual -eq 'Public' -or $actual -eq 'Private') {
                $Script:Settings.NetworkMode = $actual
                Save-Settings | Out-Null
            }
            Enqueue-InstallLog ("Windows Firewall rules configured for {0} mode. RCON stays limited to the local network and Tailscale." -f $actual)
            Set-Footer ("Windows Firewall rules configured ({0} mode)." -f $actual)
        }
    } catch {
        Write-CrashLog -Context 'Invoke-FirewallSetup' -ErrorObject $_
        Enqueue-InstallLog "[WARN] Firewall setup cancelled or failed: $($_.Exception.Message)"
        Set-Footer 'Firewall setup cancelled.'
    }
}

# ============================================================================
# BUTTON EVENT WIRING
# ============================================================================
# ============================================================================
# WORLD MAP PREVIEW (RUSTMAPS FETCH, LOCAL CACHE & POP-OUT VIEWER)
# ============================================================================
function Get-MapCacheDir {
    $dir = Resolve-ManagerPath '.\map-cache'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    return $dir
}

function Get-CurrentPreviewParams {
    $size = 3000
    $seed = 1337
    $tmp = 0
    if ([int]::TryParse($Ctrl.TxtWorldSize.Text.Trim(), [ref]$tmp) -and $tmp -ge 1000 -and $tmp -le 6000) {
        $size = $tmp
    } elseif ($Script:Settings.WorldSize) {
        $size = [int]$Script:Settings.WorldSize
    }
    if ([int]::TryParse($Ctrl.TxtSeed.Text.Trim(), [ref]$tmp) -and $tmp -gt 0) {
        $seed = $tmp
    } elseif ($Script:Settings.Seed) {
        $seed = [int]$Script:Settings.Seed
    }
    return @{ WorldSize = $size; Seed = $seed; Mode = $Script:MapPreviewMode }
}

function Set-MapPreviewBadge {
    param([string]$Text, [string]$BgHex = '#2A3142', [string]$FgHex = '#E5E7EB')
    $Ctrl.TxtMapPreviewStatus.Text = $Text
    $Ctrl.BadgeMapPreview.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString($BgHex)
    $Ctrl.TxtMapPreviewStatus.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString($FgHex)
}

function Update-MapModeButtons {
    if ($Script:MapPreviewMode -eq 'raw') {
        $Ctrl.BtnMapModeIcons.Style = $Window.FindResource('BaseBtn')
        $Ctrl.BtnMapModeRaw.Style   = $Window.FindResource('BlueBtn')
    } else {
        $Ctrl.BtnMapModeIcons.Style = $Window.FindResource('BlueBtn')
        $Ctrl.BtnMapModeRaw.Style   = $Window.FindResource('BaseBtn')
    }
}

function Update-MapLocalInfo {
    param([int]$WorldSize, [int]$Seed, [string]$CacheFile = '')
    try {
        $srvDir = Resolve-ManagerPath $Script:Settings.ServerDir
        $id = $Ctrl.TxtIdentity.Text.Trim()
        if (-not $id) { $id = [string]$Script:Settings.Identity }
        $idDir = Join-Path (Join-Path $srvDir 'server') $id
        $localLines = @()
        if (Test-Path -LiteralPath $idDir) {
            $maps = @(Get-ChildItem -LiteralPath $idDir -Filter '*.map' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
            if ($maps.Count -gt 0) {
                $match = $maps | Where-Object { $_.Name -match ("proceduralmap\.{0}\.{1}\." -f $WorldSize, $Seed) } | Select-Object -First 1
                if ($null -ne $match) {
                    $mb = [math]::Round($match.Length / 1MB, 2)
                    $localLines += "Local .map (matches current): $($match.Name) ($mb MB)"
                } else {
                    $latest = $maps[0]
                    $mb = [math]::Round($latest.Length / 1MB, 2)
                    $localLines += "Local .map on disk: $($latest.Name) ($mb MB) — differs from selected $WorldSize / $Seed"
                }
            } else {
                $localLines += "Local .map: none generated yet in server\$id\"
            }
        } else {
            $localLines += 'Local .map: server identity folder not created yet.'
        }
        if ($CacheFile -and (Test-Path -LiteralPath $CacheFile)) {
            $ci = Get-Item -LiteralPath $CacheFile -ErrorAction SilentlyContinue
            if ($null -ne $ci) {
                $kb = [math]::Round($ci.Length / 1KB, 0)
                $localLines += "Preview cache: .\map-cache\$($ci.Name) ($kb KB)"
            }
        } else {
            $localLines += 'Preview cache folder: .\map-cache\'
        }
        $Ctrl.TxtMapLocalInfo.Text = ($localLines -join [Environment]::NewLine)
    } catch {
        Write-CrashLog -Context 'Update-MapLocalInfo' -ErrorObject $_
    }
}

function New-SafeBitmapImage {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 1024) { return $null }
    $ms = New-Object System.IO.MemoryStream(,$bytes)
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.StreamSource = $ms
        $bmp.EndInit()
        $bmp.Freeze()
        if ($bmp.PixelWidth -le 0 -or $bmp.PixelHeight -le 0) { return $null }
        return $bmp
    } finally {
        $ms.Dispose()
    }
}

function Invoke-FetchMapPreview {
    param(
        [int]$WorldSize,
        [int]$Seed,
        [string]$Mode = 'icons',
        [string]$CacheDir,
        [switch]$ForceRefresh
    )
    if (-not $CacheDir) { $CacheDir = Get-MapCacheDir }
    if (-not (Test-Path -LiteralPath $CacheDir)) {
        New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null
    }
    $normMode = if ($Mode -eq 'raw') { 'raw' } else { 'icons' }
    $cacheFile = Join-Path $CacheDir ("{0}_{1}_{2}.png" -f $WorldSize, $Seed, $normMode)
    $rustMapsUrl = "https://rustmaps.com/map/{0}_{1}" -f $WorldSize, $Seed

    if (-not $ForceRefresh -and (Test-Path -LiteralPath $cacheFile)) {
        $fi = Get-Item -LiteralPath $cacheFile -ErrorAction SilentlyContinue
        if ($null -ne $fi -and $fi.Length -gt 1024) {
            return @{
                Success     = $true
                Status      = 'Cached'
                FilePath    = $cacheFile
                RustMapsUrl = $rustMapsUrl
                ImageUrl    = ''
                WorldSize   = $WorldSize
                Seed        = $Seed
                Mode        = $normMode
                Message     = 'Loaded from local map-cache.'
            }
        }
    }

    try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 } catch { }
    $headers = @{ 'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) RustServerManager/1.0' }
    $html = ''
    try {
        $resp = Invoke-WebRequest -Uri $rustMapsUrl -UseBasicParsing -Headers $headers -TimeoutSec 15 -ErrorAction Stop
        $html = [string]$resp.Content
    } catch {
        $statusCode = 0
        try {
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }
        } catch { }
        if ($statusCode -eq 404) {
            return @{
                Success = $false; Status = 'NotRendered'; FilePath = ''; RustMapsUrl = $rustMapsUrl; ImageUrl = ''
                WorldSize = $WorldSize; Seed = $Seed; Mode = $normMode
                Message = "Seed $Seed (size $WorldSize) hasn't been rendered on RustMaps yet."
            }
        }
        return @{
            Success = $false; Status = 'Error'; FilePath = ''; RustMapsUrl = $rustMapsUrl; ImageUrl = ''
            WorldSize = $WorldSize; Seed = $Seed; Mode = $normMode
            Message = "Could not reach RustMaps: $($_.Exception.Message)"
        }
    }

    $m = [regex]::Match($html, 'https://content\.rustmaps\.com/maps/\d+/[a-f0-9]+/', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $m.Success) {
        return @{
            Success = $false; Status = 'NotRendered'; FilePath = ''; RustMapsUrl = $rustMapsUrl; ImageUrl = ''
            WorldSize = $WorldSize; Seed = $Seed; Mode = $normMode
            Message = "Seed $Seed (size $WorldSize) hasn't been rendered on RustMaps yet."
        }
    }

    $baseUrl = $m.Value
    $candidates = if ($normMode -eq 'raw') { @(($baseUrl + 'map_raw_normalized.png'), ($baseUrl + 'map_raw.png')) } else { @($baseUrl + 'map_icons.png') }
    $tmpFile = "$cacheFile.tmp"
    $downloadedUrl = ''
    foreach ($imgUrl in $candidates) {
        try {
            if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue }
            Invoke-WebRequest -Uri $imgUrl -UseBasicParsing -Headers $headers -OutFile $tmpFile -TimeoutSec 25 -ErrorAction Stop
            $ti = Get-Item -LiteralPath $tmpFile -ErrorAction SilentlyContinue
            if ($null -ne $ti -and $ti.Length -gt 1024) {
                $headBytes = [System.IO.File]::ReadAllBytes($tmpFile)
                if ($headBytes.Length -ge 4 -and $headBytes[0] -eq 0x89 -and $headBytes[1] -eq 0x50 -and $headBytes[2] -eq 0x4E -and $headBytes[3] -eq 0x47) {
                    Move-Item -LiteralPath $tmpFile -Destination $cacheFile -Force
                    $downloadedUrl = $imgUrl
                    break
                }
            }
        } catch {
            if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue }
        }
    }

    if (-not $downloadedUrl) {
        return @{
            Success = $false; Status = 'Error'; FilePath = ''; RustMapsUrl = $rustMapsUrl; ImageUrl = ''
            WorldSize = $WorldSize; Seed = $Seed; Mode = $normMode
            Message = 'RustMaps returned the map page, but the PNG image failed to download.'
        }
    }

    return @{
        Success = $true; Status = 'Loaded'; FilePath = $cacheFile; RustMapsUrl = $rustMapsUrl; ImageUrl = $downloadedUrl
        WorldSize = $WorldSize; Seed = $Seed; Mode = $normMode
        Message = 'Downloaded from RustMaps and cached locally.'
    }
}

$Script:MapFetchWorkerBlock = {
    param($State, [int]$RequestId, [int]$WorldSize, [int]$Seed, [string]$Mode, [string]$CacheDir, [bool]$ForceRefresh)
    $normMode = if ($Mode -eq 'raw') { 'raw' } else { 'icons' }
    $cacheFile = Join-Path $CacheDir ("{0}_{1}_{2}.png" -f $WorldSize, $Seed, $normMode)
    $rustMapsUrl = "https://rustmaps.com/map/{0}_{1}" -f $WorldSize, $Seed

    $res = @{
        RequestId = $RequestId; Success = $false; Status = 'Error'; FilePath = ''; RustMapsUrl = $rustMapsUrl
        ImageUrl = ''; WorldSize = $WorldSize; Seed = $Seed; Mode = $normMode; Message = ''
    }

    try {
        if (-not (Test-Path -LiteralPath $CacheDir)) { New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null }
        if (-not $ForceRefresh -and (Test-Path -LiteralPath $cacheFile)) {
            $fi = Get-Item -LiteralPath $cacheFile -ErrorAction SilentlyContinue
            if ($null -ne $fi -and $fi.Length -gt 1024) {
                $res.Success = $true; $res.Status = 'Cached'; $res.FilePath = $cacheFile; $res.Message = 'Loaded from local map-cache.'
                $State.Result = $res; $State.Completed = $true; $State.Busy = $false; return
            }
        }
        try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 } catch { }
        $headers = @{ 'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) RustServerManager/1.0' }
        $html = ''
        try {
            $resp = Invoke-WebRequest -Uri $rustMapsUrl -UseBasicParsing -Headers $headers -TimeoutSec 15 -ErrorAction Stop
            $html = [string]$resp.Content
        } catch {
            $statusCode = 0
            try { if ($_.Exception.Response -and $_.Exception.Response.StatusCode) { $statusCode = [int]$_.Exception.Response.StatusCode } } catch { }
            if ($statusCode -eq 404) {
                $res.Status = 'NotRendered'; $res.Message = "Seed $Seed (size $WorldSize) hasn't been rendered on RustMaps yet."
            } else {
                $res.Status = 'Error'; $res.Message = "Could not reach RustMaps: $($_.Exception.Message)"
            }
            $State.Result = $res; $State.Completed = $true; $State.Busy = $false; return
        }
        $m = [regex]::Match($html, 'https://content\.rustmaps\.com/maps/\d+/[a-f0-9]+/', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $m.Success) {
            $res.Status = 'NotRendered'; $res.Message = "Seed $Seed (size $WorldSize) hasn't been rendered on RustMaps yet."
            $State.Result = $res; $State.Completed = $true; $State.Busy = $false; return
        }
        $baseUrl = $m.Value
        $candidates = if ($normMode -eq 'raw') { @(($baseUrl + 'map_raw_normalized.png'), ($baseUrl + 'map_raw.png')) } else { @($baseUrl + 'map_icons.png') }
        $tmpFile = "$cacheFile.$RequestId.tmp"
        foreach ($imgUrl in $candidates) {
            try {
                if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue }
                Invoke-WebRequest -Uri $imgUrl -UseBasicParsing -Headers $headers -OutFile $tmpFile -TimeoutSec 25 -ErrorAction Stop
                $ti = Get-Item -LiteralPath $tmpFile -ErrorAction SilentlyContinue
                if ($null -ne $ti -and $ti.Length -gt 1024) {
                    $headBytes = [System.IO.File]::ReadAllBytes($tmpFile)
                    if ($headBytes.Length -ge 4 -and $headBytes[0] -eq 0x89 -and $headBytes[1] -eq 0x50 -and $headBytes[2] -eq 0x4E -and $headBytes[3] -eq 0x47) {
                        Move-Item -LiteralPath $tmpFile -Destination $cacheFile -Force
                        $res.Success = $true; $res.Status = 'Loaded'; $res.FilePath = $cacheFile; $res.ImageUrl = $imgUrl
                        $res.Message = 'Downloaded from RustMaps and cached locally.'
                        break
                    }
                }
            } catch {
                if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue }
            }
        }
        if (-not $res.Success -and -not $res.Message) {
            $res.Status = 'Error'; $res.Message = 'Failed to download PNG map image from RustMaps.'
        }
    } catch {
        $res.Status = 'Error'; $res.Message = "Map preview error: $($_.Exception.Message)"
    }
    $State.Result = $res; $State.Completed = $true; $State.Busy = $false
}

function Dispose-ActiveMapWorker {
    if ($null -ne $Script:ActiveMapPS) {
        try { $Script:ActiveMapPS.Stop() } catch { }
        try { $Script:ActiveMapPS.Dispose() } catch { }
        $Script:ActiveMapPS = $null
    }
    if ($null -ne $Script:ActiveMapRS) {
        try { $Script:ActiveMapRS.Close() } catch { }
        try { $Script:ActiveMapRS.Dispose() } catch { }
        $Script:ActiveMapRS = $null
    }
    $Script:ActiveMapAsync = $null
}

function Update-PopoutWindowContent {
    if ($null -eq $Script:MapPreviewPopout) { return }
    try {
        $pop = $Script:MapPreviewPopout
        if (-not $pop.IsLoaded) { return }
        $img = $pop.FindName('PopImgMap')
        $hdr = $pop.FindName('PopTxtHeader')
        $sub = $pop.FindName('PopTxtSub')
        $m = $Script:MapPreviewLastMeta
        $modeLabel = if ($m.Mode -eq 'raw') { 'Raw Terrain' } else { 'With Icons & Monuments' }
        if ($null -ne $hdr) { $hdr.Text = "Rust World Map — Size $($m.WorldSize) / Seed $($m.Seed)" }
        if ($null -ne $sub) { $sub.Text = "Layer: $modeLabel  |  Source: $($m.RustMapsUrl)" }
        if ($null -ne $img) { $img.Source = $Script:MapPreviewLastImage }
    } catch {
        Write-CrashLog -Context 'Update-PopoutWindowContent' -ErrorObject $_
    }
}

function Show-MapPreviewPopout {
    try {
        if ($null -ne $Script:MapPreviewPopout -and $Script:MapPreviewPopout.IsLoaded) {
            Update-PopoutWindowContent
            $Script:MapPreviewPopout.Activate() | Out-Null
            return
        }
        if ($null -eq $Script:MapPreviewLastImage) {
            Set-Footer 'Load a map preview first before popping out full view.'
            return
        }
        [xml]$popXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Rust World Map — Full View"
        Width="860" Height="910" MinWidth="600" MinHeight="640"
        WindowStartupLocation="CenterOwner"
        Background="#12151C" Foreground="#E5E7EB" FontFamily="Segoe UI">
  <Grid Margin="14">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
    </Grid.RowDefinitions>
    <Border Grid.Row="0" Background="#1B202B" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="8" Padding="12" Margin="0,0,0,10">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel>
          <TextBlock x:Name="PopTxtHeader" Text="Rust World Map" Foreground="#F3F4F6" FontSize="15" FontWeight="SemiBold"/>
          <TextBlock x:Name="PopTxtSub" Text="" Foreground="#9CA3AF" FontSize="12" Margin="0,2,0,0"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="PopBtnToggleMode" Content="Switch Icons / Raw" Background="#2563EB" Foreground="White" BorderThickness="0" Padding="12,6" Margin="0,0,8,0" Cursor="Hand"/>
          <Button x:Name="PopBtnOpenWeb" Content="Open on RustMaps" Background="#E05A3A" Foreground="White" BorderThickness="0" Padding="12,6" Margin="0,0,8,0" Cursor="Hand"/>
          <Button x:Name="PopBtnClose" Content="Close" Background="#2A3142" Foreground="#E5E7EB" BorderThickness="0" Padding="12,6" Cursor="Hand"/>
        </StackPanel>
      </Grid>
    </Border>
    <Border Grid.Row="1" Background="#0D1017" BorderBrush="#2A3142" BorderThickness="1" CornerRadius="8" Padding="8">
      <Image x:Name="PopImgMap" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality"/>
    </Border>
  </Grid>
</Window>
"@
        $popReader = New-Object System.Xml.XmlNodeReader $popXaml
        $popWin = [Windows.Markup.XamlReader]::Load($popReader)
        $popWin.Owner = $Window
        $Script:MapPreviewPopout = $popWin

        $popWin.FindName('PopBtnToggleMode').Add_Click({
            $Script:MapPreviewMode = if ($Script:MapPreviewMode -eq 'raw') { 'icons' } else { 'raw' }
            Update-MapModeButtons
            Start-MapPreviewLoad
        })
        $popWin.FindName('PopBtnOpenWeb').Add_Click({
            $p = Get-CurrentPreviewParams
            Start-Process ("https://rustmaps.com/map/{0}_{1}" -f $p.WorldSize, $p.Seed)
        })
        $popWin.FindName('PopBtnClose').Add_Click({
            if ($null -ne $Script:MapPreviewPopout) { $Script:MapPreviewPopout.Close() }
        })
        $popWin.Add_Closed({ $Script:MapPreviewPopout = $null })

        Update-PopoutWindowContent
        $popWin.Show()
    } catch {
        Write-CrashLog -Context 'Show-MapPreviewPopout' -ErrorObject $_
        Set-Footer "Could not open pop-out map window: $($_.Exception.Message)"
    }
}

function Start-MapPreviewLoad {
    param([switch]$ForceRefresh)
    try {
        $p = Get-CurrentPreviewParams
        $size = [int]$p.WorldSize
        $seed = [int]$p.Seed
        $mode = [string]$p.Mode
        $cacheDir = Get-MapCacheDir

        $Ctrl.TxtMapPreviewHeader.Text = "World Preview — $size / Seed $seed"
        Update-MapModeButtons
        Update-MapLocalInfo -WorldSize $size -Seed $seed

        $normMode = if ($mode -eq 'raw') { 'raw' } else { 'icons' }
        $cacheFile = Join-Path $cacheDir ("{0}_{1}_{2}.png" -f $size, $seed, $normMode)
        if (-not $ForceRefresh -and (Test-Path -LiteralPath $cacheFile)) {
            $bmp = New-SafeBitmapImage -Path $cacheFile
            if ($null -ne $bmp) {
                $Script:MapPreviewState.RequestId = [int]$Script:MapPreviewState.RequestId + 1
                $Script:MapPreviewState.Completed = $false
                $Script:MapPreviewState.Busy = $false
                $Ctrl.ImgMapPreview.Source = $bmp
                $Ctrl.PanelMapOverlay.Visibility = 'Collapsed'
                $Script:MapPreviewLastImage = $bmp
                $Script:MapPreviewLastMeta = @{
                    WorldSize   = $size
                    Seed        = $seed
                    Mode        = $normMode
                    FilePath    = $cacheFile
                    RustMapsUrl = ("https://rustmaps.com/map/{0}_{1}" -f $size, $seed)
                }
                Set-MapPreviewBadge -Text 'Cached' -BgHex '#1E3A8A' -FgHex '#BFDBFE'
                Sync-SpawnerMapImage
                Update-MapLocalInfo -WorldSize $size -Seed $seed -CacheFile $cacheFile
                Update-PopoutWindowContent
                return
            }
        }

        Dispose-ActiveMapWorker
        $reqId = [int]$Script:MapPreviewState.RequestId + 1
        $Script:MapPreviewState.RequestId = $reqId
        $Script:MapPreviewState.Busy = $true
        $Script:MapPreviewState.Completed = $false
        $Script:MapPreviewState.Result = $null

        Set-MapPreviewBadge -Text 'Loading...' -BgHex '#92400E' -FgHex '#FDE68A'
        $Ctrl.TxtMapOverlayTitle.Text = "Loading $size / Seed $seed..."
        $Ctrl.TxtMapOverlayDetail.Text = 'Fetching procedural map preview from RustMaps (non-blocking)...'
        $Ctrl.PanelMapOverlayActions.Visibility = 'Collapsed'
        $Ctrl.PanelMapOverlay.Visibility = 'Visible'

        $rs = [runspacefactory]::CreateRunspace()
        $rs.ApartmentState = 'MTA'
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($Script:MapFetchWorkerBlock)
        [void]$ps.AddArgument($Script:MapPreviewState)
        [void]$ps.AddArgument($reqId)
        [void]$ps.AddArgument($size)
        [void]$ps.AddArgument($seed)
        [void]$ps.AddArgument($normMode)
        [void]$ps.AddArgument($cacheDir)
        [void]$ps.AddArgument([bool]$ForceRefresh)

        $Script:ActiveMapRS = $rs
        $Script:ActiveMapPS = $ps
        $Script:ActiveMapAsync = $ps.BeginInvoke()
    } catch {
        Write-CrashLog -Context 'Start-MapPreviewLoad' -ErrorObject $_
        Set-MapPreviewBadge -Text 'Error' -BgHex '#7F1D1D' -FgHex '#FECACA'
    }
}

function Apply-MapPreviewResult {
    param($Res)
    if ($null -eq $Res) { return }
    if ([int]$Res.RequestId -ne [int]$Script:MapPreviewState.RequestId) { return }

    $size = [int]$Res.WorldSize
    $seed = [int]$Res.Seed
    $mode = [string]$Res.Mode
    $Ctrl.TxtMapPreviewHeader.Text = "World Preview — $size / Seed $seed"

    if ($Res.Success -and $Res.FilePath) {
        $bmp = New-SafeBitmapImage -Path ([string]$Res.FilePath)
        if ($null -ne $bmp) {
            $Ctrl.ImgMapPreview.Source = $bmp
            $Ctrl.PanelMapOverlay.Visibility = 'Collapsed'
            $Script:MapPreviewLastImage = $bmp
            $Script:MapPreviewLastMeta = @{
                WorldSize   = $size
                Seed        = $seed
                Mode        = $mode
                FilePath    = [string]$Res.FilePath
                RustMapsUrl = [string]$Res.RustMapsUrl
            }
            if ($Res.Status -eq 'Cached') {
                Set-MapPreviewBadge -Text 'Cached' -BgHex '#1E3A8A' -FgHex '#BFDBFE'
            } else {
                Set-MapPreviewBadge -Text 'Loaded' -BgHex '#14532D' -FgHex '#BBF7D0'
                Sync-SpawnerMapImage
            }
            Update-MapLocalInfo -WorldSize $size -Seed $seed -CacheFile ([string]$Res.FilePath)
            Update-PopoutWindowContent
            Set-Footer "World preview loaded for $size / Seed $seed ($($Res.Status))."
            return
        }
    }

    $Ctrl.ImgMapPreview.Source = $null
    $Script:MapPreviewLastImage = $null
    $Ctrl.PanelMapOverlay.Visibility = 'Visible'
    $Ctrl.PanelMapOverlayActions.Visibility = 'Visible'
    if ($Res.Status -eq 'NotRendered') {
        Set-MapPreviewBadge -Text 'Not rendered yet on RustMaps' -BgHex '#78350F' -FgHex '#FDE68A'
        $Ctrl.TxtMapOverlayTitle.Text = "Seed $seed ($size) isn't rendered on RustMaps yet"
        $Ctrl.TxtMapOverlayDetail.Text = "Brand-new random seeds aren't pre-rendered until someone opens them on RustMaps. Open it in your browser to trigger a render, or try a pre-rendered seed for an instant visual preview."
    } else {
        Set-MapPreviewBadge -Text 'Unavailable' -BgHex '#7F1D1D' -FgHex '#FECACA'
        $Ctrl.TxtMapOverlayTitle.Text = 'Could not load map preview'
        $Ctrl.TxtMapOverlayDetail.Text = [string]$Res.Message
    }
    Update-MapLocalInfo -WorldSize $size -Seed $seed
}

function Populate-VerifiedSeedsCombo {
    $Script:MapPreviewSuppressCombo = $true
    try {
        $Ctrl.CmbVerifiedSeeds.Items.Clear()
        foreach ($entry in $Script:VerifiedMapSeeds) {
            $item = New-Object System.Windows.Controls.ComboBoxItem
            $item.Content = [string]$entry.Label
            $item.Tag = $entry
            [void]$Ctrl.CmbVerifiedSeeds.Items.Add($item)
        }
    } finally {
        $Script:MapPreviewSuppressCombo = $false
    }
}

function Select-VerifiedSeed {
    param([switch]$RandomPick)
    $p = Get-CurrentPreviewParams
    $size = [int]$p.WorldSize
    $seed = [int]$p.Seed
    $matching = @($Script:VerifiedMapSeeds | Where-Object { [int]$_.WorldSize -eq $size })
    if ($matching.Count -eq 0) { $matching = @($Script:VerifiedMapSeeds) }
    if ($RandomPick -and $matching.Count -gt 1) {
        $others = @($matching | Where-Object { [int]$_.Seed -ne $seed })
        if ($others.Count -gt 0) { $matching = $others }
        $next = $matching[(Get-Random -Minimum 0 -Maximum $matching.Count)]
    } else {
        $idx = -1
        for ($i = 0; $i -lt $matching.Count; $i++) {
            if ([int]$matching[$i].Seed -eq $seed) { $idx = $i; break }
        }
        $next = $matching[($idx + 1) % $matching.Count]
    }
    $Ctrl.TxtWorldSize.Text = [string]$next.WorldSize
    $Ctrl.TxtSeed.Text = [string]$next.Seed
    Start-MapPreviewLoad
    Set-Footer "Selected verified pre-rendered seed: $($next.Label)"
}

$Script:MapDebounceTimer = New-Object System.Windows.Threading.DispatcherTimer
$Script:MapDebounceTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$Script:MapDebounceTimer.Add_Tick({
    $Script:MapDebounceTimer.Stop()
    try { Start-MapPreviewLoad } catch { Write-CrashLog -Context 'MapDebounceTimer.Tick' -ErrorObject $_ }
})

function Schedule-MapPreviewRefresh {
    $Script:MapDebounceTimer.Stop()
    $Script:MapDebounceTimer.Start()
}

$Ctrl.BtnStartServer.Add_Click({ Start-RustServer })
$Ctrl.BtnStopServer.Add_Click({ Stop-RustServer })
$Ctrl.BtnRestartServer.Add_Click({ Stop-RustServer -Silent; Start-Sleep -Milliseconds 1000; Start-RustServer })
$Ctrl.BtnSaveWorld.Add_Click({ if (Send-RconCommand -Command 'server.save') { Set-Footer 'Sent server.save via WebRCON.' } })
$Ctrl.BtnOpenServerFolder.Add_Click({
    $d = Resolve-ManagerPath $Script:Settings.ServerDir
    if (Test-Path $d) { Start-Process explorer.exe $d } else { Set-Footer "Folder does not exist yet: $d" }
})

$Ctrl.BtnCopyLan.Add_Click({ try { [System.Windows.Clipboard]::SetText($Ctrl.TxtJoinLan.Text); Set-Footer 'Copied LAN join command.' } catch { Write-CrashLog 'CopyLan' $_; Set-Footer 'Clipboard busy - try again.' } })
$Ctrl.BtnCopyTailscale.Add_Click({ try { [System.Windows.Clipboard]::SetText($Ctrl.TxtJoinTailscale.Text); Set-Footer 'Copied Tailscale join command.' } catch { Write-CrashLog 'CopyTailscale' $_; Set-Footer 'Clipboard busy - try again.' } })
$Ctrl.BtnCopyLocal.Add_Click({ try { [System.Windows.Clipboard]::SetText($Ctrl.TxtJoinLocal.Text); Set-Footer 'Copied Localhost join command.' } catch { Write-CrashLog 'CopyLocal' $_; Set-Footer 'Clipboard busy - try again.' } })

$Ctrl.BtnTimeDawn.Add_Click({ Send-RconCommand -Command 'env.time 7' | Out-Null })
$Ctrl.BtnTimeNoon.Add_Click({ Send-RconCommand -Command 'env.time 12' | Out-Null })
$Ctrl.BtnTimeSunset.Add_Click({ Send-RconCommand -Command 'env.time 19' | Out-Null })
$Ctrl.BtnTimeMidnight.Add_Click({ Send-RconCommand -Command 'env.time 0' | Out-Null })
$Ctrl.BtnWeatherClear.Add_Click({ Send-RconCommand -Command 'weather.load Clear' | Out-Null })
$Ctrl.BtnWeatherRain.Add_Click({ Send-RconCommand -Command 'weather.load RainHeavy' | Out-Null })
$Ctrl.BtnWeatherFog.Add_Click({ Send-RconCommand -Command 'weather.load Fog' | Out-Null })
$Ctrl.BtnCallAirdrop.Add_Click({ if (Send-RconCommand -Command 'eventschedule.triggerevent event_airdrop' -FooterLabel 'Call Airdrop') { Set-Footer 'Triggering Airdrop event...' } })
$Ctrl.BtnCallHeli.Add_Click({ if (Send-RconCommand -Command 'eventschedule.triggerevent event_helicopter' -FooterLabel 'Call Patrol Heli') { Set-Footer 'Triggering Patrol Helicopter event...' } })
$Ctrl.BtnCallCargoShip.Add_Click({ if (Send-RconCommand -Command 'eventschedule.triggerevent event_cargoship' -FooterLabel 'Call Cargo Ship') { Set-Footer 'Triggering Cargo Ship event...' } })
$Ctrl.BtnCallChinook.Add_Click({ if (Send-RconCommand -Command 'eventschedule.triggerevent event_cargoheli' -FooterLabel 'Call Chinook') { Set-Footer 'Triggering Chinook (CH47) event...' } })
$Ctrl.BtnSendBroadcast.Add_Click({
    $msg = $Ctrl.TxtBroadcastMsg.Text.Trim()
    if ($msg -and (Send-RconCommand -Command "say `"$($msg -replace '"', "'")`"" )) {
        $Ctrl.TxtBroadcastMsg.Text = ''
        Set-Footer 'Broadcast sent.'
    }
})

$Ctrl.BtnClearConsole.Add_Click({ $Ctrl.TxtConsoleLog.Clear() })
$sendConsoleAction = {
    $cmd = $Ctrl.TxtConsoleInput.Text.Trim()
    if ($cmd -and (Send-RconCommand -Command $cmd)) {
        $Ctrl.TxtConsoleInput.Text = ''
    }
}
$Ctrl.BtnSendConsole.Add_Click($sendConsoleAction)
$Ctrl.TxtConsoleInput.Add_KeyDown({
    if ($_.Key -eq 'Return') {
        & $sendConsoleAction
        $_.Handled = $true
    }
})

$Ctrl.BtnRefreshPlayers.Add_Click({ Send-RconCommand -Command 'playerlist' -Identifier 1002 | Out-Null })
$Ctrl.BtnKickPlayer.Add_Click({
    $sel = $Ctrl.GridPlayers.SelectedItem
    if ($null -eq $sel) { Set-Footer 'Select a player first.'; return }
    Send-RconCommand -Command "kick $($sel.SteamID) `"Kicked by admin`"" | Out-Null
})
$Ctrl.BtnBanPlayer.Add_Click({
    $sel = $Ctrl.GridPlayers.SelectedItem
    if ($null -eq $sel) { Set-Footer 'Select a player first.'; return }
    $ans = [System.Windows.MessageBox]::Show("Ban player $($sel.DisplayName) ($($sel.SteamID))?", 'Confirm Ban', 'YesNo', 'Warning')
    if ($ans -eq 'Yes') {
        Send-RconCommand -Command "banid $($sel.SteamID) `"$($sel.DisplayName)`" `"Banned by admin`"" | Out-Null
        Send-RconCommand -Command 'server.writecfg' | Out-Null
    }
})
$Ctrl.BtnMakeOwner.Add_Click({
    $sel = $Ctrl.GridPlayers.SelectedItem
    if ($null -eq $sel) { Set-Footer 'Select a player first.'; return }
    Send-RconCommand -Command "ownerid $($sel.SteamID) `"$($sel.DisplayName)`"" | Out-Null
    Send-RconCommand -Command 'server.writecfg' | Out-Null
    Set-Footer "Granted Owner/Admin to $($sel.DisplayName) and saved config."
})
$Ctrl.BtnSayPlayers.Add_Click({
    $Ctrl.MainTabs.SelectedIndex = 0
    $Ctrl.TxtBroadcastMsg.Focus() | Out-Null
})

$Ctrl.BtnToggleRconPass.Add_Click({
    if ($Script:ShowRconPass -and -not [string]::IsNullOrWhiteSpace($Ctrl.TxtRconPassword.Text)) {
        $Script:Settings.RconPassword = $Ctrl.TxtRconPassword.Text.Trim()
    }
    $Script:ShowRconPass = -not $Script:ShowRconPass
    Sync-RconPasswordDisplay
})
$Ctrl.BtnRegenRconPass.Add_Click({
    $Script:Settings.RconPassword = New-StrongPassword -Length 20
    Save-Settings | Out-Null
    Sync-RconPasswordDisplay
    Set-Footer 'Generated a new strong WebRCON password (restart server to apply).'
})
$Ctrl.BtnRandomSeed.Add_Click({
    $Ctrl.TxtSeed.Text = [string](Get-Random -Minimum 10000 -Maximum 2147483647)
    Schedule-MapPreviewRefresh
})
$Ctrl.BtnMap2500.Add_Click({ $Ctrl.TxtWorldSize.Text = '2500'; Schedule-MapPreviewRefresh })
$Ctrl.BtnMap3000.Add_Click({ $Ctrl.TxtWorldSize.Text = '3000'; Schedule-MapPreviewRefresh })
$Ctrl.BtnMap3500.Add_Click({ $Ctrl.TxtWorldSize.Text = '3500'; Schedule-MapPreviewRefresh })
$Ctrl.BtnMap4000.Add_Click({ $Ctrl.TxtWorldSize.Text = '4000'; Schedule-MapPreviewRefresh })

$Ctrl.BtnMapModeIcons.Add_Click({
    $Script:MapPreviewMode = 'icons'
    Update-MapModeButtons
    Start-MapPreviewLoad
})
$Ctrl.BtnMapModeRaw.Add_Click({
    $Script:MapPreviewMode = 'raw'
    Update-MapModeButtons
    Start-MapPreviewLoad
})
$Ctrl.BtnLoadMapPreview.Add_Click({ Start-MapPreviewLoad })
$Ctrl.BtnPopoutMapPreview.Add_Click({ Show-MapPreviewPopout })
$Ctrl.BtnOpenRustMaps.Add_Click({
    $p = Get-CurrentPreviewParams
    Start-Process ("https://rustmaps.com/map/{0}_{1}" -f $p.WorldSize, $p.Seed)
})
$Ctrl.BtnOverlayOpenRustMaps.Add_Click({
    $p = Get-CurrentPreviewParams
    Start-Process ("https://rustmaps.com/map/{0}_{1}" -f $p.WorldSize, $p.Seed)
})
$Ctrl.BtnOverlayTryVerified.Add_Click({ Select-VerifiedSeed })
$Ctrl.BtnNextVerifiedSeed.Add_Click({ Select-VerifiedSeed })
$Ctrl.BtnRandomVerifiedSeed.Add_Click({ Select-VerifiedSeed -RandomPick })
$Ctrl.BtnPreviewRandomSeed.Add_Click({
    $Ctrl.TxtSeed.Text = [string](Get-Random -Minimum 10000 -Maximum 2147483647)
    Schedule-MapPreviewRefresh
})
$Ctrl.CmbVerifiedSeeds.Add_SelectionChanged({
    if ($Script:MapPreviewSuppressCombo) { return }
    $sel = $Ctrl.CmbVerifiedSeeds.SelectedItem
    if ($null -ne $sel -and $null -ne $sel.Tag) {
        $entry = $sel.Tag
        $Ctrl.TxtWorldSize.Text = [string]$entry.WorldSize
        $Ctrl.TxtSeed.Text = [string]$entry.Seed
        Start-MapPreviewLoad
        Set-Footer "Selected verified seed: $($entry.Label)"
    }
})
$Ctrl.BtnDecay0.Add_Click({ $Ctrl.TxtDecayScale.Text = '0' })
$Ctrl.BtnDecay25.Add_Click({ $Ctrl.TxtDecayScale.Text = '0.25' })
$Ctrl.BtnDecay50.Add_Click({ $Ctrl.TxtDecayScale.Text = '0.5' })
$Ctrl.BtnDecay100.Add_Click({ $Ctrl.TxtDecayScale.Text = '1.0' })

$Ctrl.BtnSaveSettings.Add_Click({
    try {
        Read-SettingsFromUI
        Write-ServerCfg
        if ($Script:RconState.Connected) {
            Send-LiveServerInfo
        } else {
            Set-ServerInfoStatus 'Saved. Will apply when the server starts.'
            Set-Footer 'Settings saved to manager-settings.json and server.cfg (will apply when server starts).'
        }
    } catch {
        Write-CrashLog -Context 'BtnSaveSettings' -ErrorObject $_
        Set-ServerInfoStatus "Error saving settings: $($_.Exception.Message)"
        Set-Footer "Error saving settings: $($_.Exception.Message)"
    }
})
$Ctrl.BtnSaveServerInfo.Add_Click({
    try {
        $s = $Script:Settings
        $s.Hostname    = $Ctrl.TxtHostname.Text.Trim()
        $s.Description = ConvertTo-ServerDescription $Ctrl.TxtDescription.Text
        $s.HeaderImage = $Ctrl.TxtHeaderImage.Text.Trim()
        $s.ServerUrl   = $Ctrl.TxtServerUrl.Text.Trim()
        if (-not (Save-Settings)) { throw 'Could not write manager-settings.json.' }
        Write-ServerCfg
        if ($Script:RconState.Connected) {
            Send-LiveServerInfo
        } else {
            Set-ServerInfoStatus 'Saved. Will apply when the server starts.'
            Set-Footer 'Server info saved to manager-settings.json and server.cfg (will apply when server starts).'
        }
    } catch {
        Write-CrashLog -Context 'BtnSaveServerInfo' -ErrorObject $_
        Set-ServerInfoStatus "Error saving server info: $($_.Exception.Message)"
        Set-Footer "Error saving server info: $($_.Exception.Message)"
    }
})
$Ctrl.BtnBackupNow.Add_Click({ Invoke-WorldBackup | Out-Null })
$Ctrl.BtnMapWipe.Add_Click({ Invoke-Wipe })
$Ctrl.BtnFullWipe.Add_Click({ Invoke-Wipe -FullWipe })
$Ctrl.BtnOpenBackups.Add_Click({
    $d = Resolve-ManagerPath $Script:Settings.BackupsDir
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    Start-Process explorer.exe $d
})

$installOxideAction = {
    $proc = Get-RustServerProcess
    if ($null -ne $proc) { [System.Windows.MessageBox]::Show('Stop the Rust server before installing or switching mod frameworks.', 'Server Running', 'OK', 'Warning') | Out-Null; return }
    Start-BackgroundInstallTask -ActionName 'Install / Update Oxide (uMod)' -TaskBlock $Script:InstallModBlock -TaskArgs @{
        ServerDir = (Resolve-ManagerPath $Script:Settings.ServerDir)
        TargetMod = 'Oxide'
        Url       = $Script:OxideUrl
    }
}
$installCarbonAction = {
    $proc = Get-RustServerProcess
    if ($null -ne $proc) { [System.Windows.MessageBox]::Show('Stop the Rust server before installing or switching mod frameworks.', 'Server Running', 'OK', 'Warning') | Out-Null; return }
    Start-BackgroundInstallTask -ActionName 'Install / Update Carbon' -TaskBlock $Script:InstallModBlock -TaskArgs @{
        ServerDir = (Resolve-ManagerPath $Script:Settings.ServerDir)
        TargetMod = 'Carbon'
        Url       = $Script:CarbonUrl
    }
}
$revertVanillaAction = {
    $proc = Get-RustServerProcess
    if ($null -ne $proc) { [System.Windows.MessageBox]::Show('Stop the Rust server before reverting to Vanilla.', 'Server Running', 'OK', 'Warning') | Out-Null; return }
    Start-BackgroundInstallTask -ActionName 'Revert to Vanilla' -TaskBlock $Script:RevertVanillaBlock -TaskArgs @{
        ServerDir   = (Resolve-ManagerPath $Script:Settings.ServerDir)
        SteamCmdDir = (Resolve-ManagerPath $Script:Settings.SteamCmdDir)
    }
}

$Ctrl.BtnModInstallOxide.Add_Click($installOxideAction)
$Ctrl.BtnModInstallCarbon.Add_Click($installCarbonAction)
$Ctrl.BtnModRevertVanilla.Add_Click($revertVanillaAction)
$Ctrl.BtnSetupOxide.Add_Click($installOxideAction)
$Ctrl.BtnSetupCarbon.Add_Click($installCarbonAction)
$Ctrl.BtnSetupVanilla.Add_Click($revertVanillaAction)

$Ctrl.BtnOpenPluginsFolder.Add_Click({
    $dirs = Get-ActivePluginDirs
    if ($dirs.Enabled) {
        New-Item -ItemType Directory -Path $dirs.Enabled -Force | Out-Null
        Start-Process explorer.exe $dirs.Enabled
    } else {
        Set-Footer 'Install Oxide or Carbon first to use plugins.'
    }
})
$Ctrl.BtnOpenConfigsFolder.Add_Click({
    $dirs = Get-ActivePluginDirs
    if ($dirs.Configs) {
        New-Item -ItemType Directory -Path $dirs.Configs -Force | Out-Null
        Start-Process explorer.exe $dirs.Configs
    } else {
        Set-Footer 'Install Oxide or Carbon first to access plugin configs.'
    }
})
$Ctrl.BtnRefreshPlugins.Add_Click({ Refresh-PluginsGrid })
$Ctrl.BtnTogglePlugin.Add_Click({
    $sel = $Ctrl.GridPlugins.SelectedItem
    if ($null -eq $sel) { Set-Footer 'Select a plugin first.'; return }
    $dirs = Get-ActivePluginDirs
    if (-not $dirs.Enabled) { return }
    New-Item -ItemType Directory -Path $dirs.Enabled, $dirs.Disabled -Force | Out-Null
    if ($sel.Status -eq 'Enabled') {
        Move-Item -LiteralPath $sel.FullPath -Destination (Join-Path $dirs.Disabled $sel.FileName) -Force
        Set-Footer "Disabled plugin: $($sel.Name)"
    } else {
        Move-Item -LiteralPath $sel.FullPath -Destination (Join-Path $dirs.Enabled $sel.FileName) -Force
        Set-Footer "Enabled plugin: $($sel.Name)"
    }
    Refresh-PluginsGrid
})
$Ctrl.BtnReloadPlugin.Add_Click({
    $sel = $Ctrl.GridPlugins.SelectedItem
    if ($null -eq $sel) { Set-Footer 'Select a plugin first.'; return }
    $dirs = Get-ActivePluginDirs
    if ($dirs.ReloadCmd) {
        if (Send-RconCommand -Command "$($dirs.ReloadCmd) $($sel.Name)") {
            Set-Footer "Sent $($dirs.ReloadCmd) $($sel.Name) via WebRCON."
        }
    }
})

$Ctrl.BtnSavePaths.Add_Click({
    Read-SettingsFromUI
    Refresh-PluginsGrid
    Set-Footer 'Paths saved.'
})
$Ctrl.BtnInstallServer.Add_Click({
    $proc = Get-RustServerProcess
    if ($null -ne $proc) { [System.Windows.MessageBox]::Show('Stop the Rust server before updating via SteamCMD.', 'Server Running', 'OK', 'Warning') | Out-Null; return }
    Start-BackgroundInstallTask -ActionName 'Install / Update Rust Dedicated Server' -TaskBlock $Script:RunSteamCmdBlock -TaskArgs @{
        SteamCmdDir = (Resolve-ManagerPath $Script:Settings.SteamCmdDir)
        ServerDir   = (Resolve-ManagerPath $Script:Settings.ServerDir)
        SteamCmdUrl = $Script:SteamCmdUrl
        ReapplyMod  = ''
        OxideUrl    = $Script:OxideUrl
        CarbonUrl   = $Script:CarbonUrl
    }
})
$Ctrl.BtnUpdateAll.Add_Click({
    $proc = Get-RustServerProcess
    if ($null -ne $proc) { [System.Windows.MessageBox]::Show('Stop the Rust server before updating.', 'Server Running', 'OK', 'Warning') | Out-Null; return }
    $fw = Get-DetectedFramework -ServerDir (Resolve-ManagerPath $Script:Settings.ServerDir)
    $reapply = if ($fw -eq 'Oxide' -or $fw -eq 'Carbon') { $fw } else { '' }
    Start-BackgroundInstallTask -ActionName "Update Rust Server + $fw" -TaskBlock $Script:RunSteamCmdBlock -TaskArgs @{
        SteamCmdDir = (Resolve-ManagerPath $Script:Settings.SteamCmdDir)
        ServerDir   = (Resolve-ManagerPath $Script:Settings.ServerDir)
        SteamCmdUrl = $Script:SteamCmdUrl
        ReapplyMod  = $reapply
        OxideUrl    = $Script:OxideUrl
        CarbonUrl   = $Script:CarbonUrl
    }
})
$Ctrl.BtnSetupFirewall.Add_Click({ Invoke-FirewallSetup })
$Ctrl.BtnNetworkPrivate.Add_Click({ try { Set-NetworkMode -Mode 'Private' } catch { Write-CrashLog -Context 'BtnNetworkPrivate' -ErrorObject $_ } })
$Ctrl.BtnNetworkPublic.Add_Click({ try { Set-NetworkMode -Mode 'Public' } catch { Write-CrashLog -Context 'BtnNetworkPublic' -ErrorObject $_ } })
$Ctrl.BtnNetworkRefresh.Add_Click({ try { Update-NetworkModeUI | Out-Null; Set-Footer 'Server access status refreshed from the firewall rules.' } catch { Write-CrashLog -Context 'BtnNetworkRefresh' -ErrorObject $_ } })
$Ctrl.BtnClearInstallLog.Add_Click({ $Ctrl.TxtInstallLog.Clear() })

# ============================================================================
# ITEM SPAWNER LOGIC
# ============================================================================
function ConvertTo-SteamIdText {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        return ([decimal]$Value).ToString('F0', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $s = ([string]$Value).Trim()
    if ($s -match '^[0-9]+(\.[0-9]+)?[eE]\+?[0-9]+$') {
        try { return ([decimal]::Parse($s, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture)).ToString('F0', [System.Globalization.CultureInfo]::InvariantCulture) } catch { }
    }
    return $s
}

$Script:ItemIconCache = @{}
$Script:ItemIconDir = Join-Path $Script:BaseDir 'item-icons'

$Script:ClientItemIconDirs = @()

function Find-ClientItemIconDirs {
    # Read icons directly from the user's own Rust game install; none are redistributed.
    $roots = New-Object System.Collections.ArrayList
    $keys = @(
        @('HKCU:\Software\Valve\Steam', 'SteamPath'),
        @('HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'InstallPath'),
        @('HKLM:\SOFTWARE\Valve\Steam', 'InstallPath')
    )
    foreach ($k in $keys) {
        try {
            $reg = Get-ItemProperty -Path $k[0] -ErrorAction Stop
            $v = [string](Get-SafeProp $reg $k[1] '')
            if (-not [string]::IsNullOrWhiteSpace($v)) { [void]$roots.Add($v) }
        } catch { }
    }
    foreach ($envName in @('ProgramFiles(x86)', 'ProgramFiles')) {
        $base = [Environment]::GetEnvironmentVariable($envName)
        if (-not [string]::IsNullOrWhiteSpace($base)) { [void]$roots.Add((Join-Path $base 'Steam')) }
    }
    $candidates = New-Object System.Collections.ArrayList
    try { [void]$candidates.Add((Join-Path (Resolve-ManagerPath $Script:Settings.ServerDir) 'Bundles\items')) } catch { }
    foreach ($root in $roots) {
        $libs = New-Object System.Collections.ArrayList
        [void]$libs.Add($root)
        try {
            $vdf = Join-Path $root 'steamapps\libraryfolders.vdf'
            if ([IO.File]::Exists($vdf)) {
                foreach ($line in [IO.File]::ReadAllLines($vdf)) {
                    $m = [regex]::Match($line, '^\s*"(?:path|\d+)"\s+"([^"]+)"')
                    if ($m.Success) {
                        $libPath = $m.Groups[1].Value.Replace([string][char]92 + [string][char]92, [string][char]92)
                        if ([IO.Path]::IsPathRooted($libPath)) { [void]$libs.Add($libPath) }
                    }
                }
            }
        } catch { }
        foreach ($lib in $libs) {
            try { [void]$candidates.Add((Join-Path ($lib.Replace('/', '\')) 'steamapps\common\Rust\Bundles\items')) } catch { }
        }
    }
    $found = New-Object System.Collections.ArrayList
    foreach ($dir in $candidates) {
        if ([IO.Directory]::Exists($dir) -and -not ($found -contains $dir)) { [void]$found.Add($dir) }
    }
    $Script:ClientItemIconDirs = @($found.ToArray())
}
Find-ClientItemIconDirs

function Find-ClientItemIcon {
    param([string]$Shortname)
    if ([string]::IsNullOrWhiteSpace($Shortname)) { return $null }
    if ($Shortname.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) { return $null }
    foreach ($dir in $Script:ClientItemIconDirs) {
        $candidate = [IO.Path]::Combine([string]$dir, ($Shortname + '.png'))
        if ([IO.File]::Exists($candidate)) { return $candidate }
    }
    return $null
}

function Get-ItemIconImage {
    param([string]$Shortname, [int]$DecodeWidth = 64)
    try {
        $safe = ($Shortname -replace '[^A-Za-z0-9_\.\- ]', '')
        $key = "$safe|$DecodeWidth"
        if ($Script:ItemIconCache.ContainsKey($key)) { return $Script:ItemIconCache[$key] }
        $p = Join-Path $Script:ItemIconDir ($safe + '.png')
        if ([string]::IsNullOrWhiteSpace($safe) -or -not (Test-Path -LiteralPath $p)) {
            $clientIcon = Find-ClientItemIcon -Shortname $Shortname
            if ($null -ne $clientIcon) {
                $p = $clientIcon
            } else {
                $p = Join-Path $Script:ItemIconDir '_placeholder.png'
                $key = "_placeholder|$DecodeWidth"
                if ($Script:ItemIconCache.ContainsKey($key)) { return $Script:ItemIconCache[$key] }
            }
        }
        if (-not (Test-Path -LiteralPath $p)) { return $null }
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.DecodePixelWidth = $DecodeWidth
        $bmp.UriSource = New-Object System.Uri($p, [System.UriKind]::Absolute)
        $bmp.EndInit()
        $bmp.Freeze()
        $Script:ItemIconCache[$key] = $bmp
        return $bmp
    } catch {
        Write-CrashLog -Context 'Get-ItemIconImage' -ErrorObject $_
        return $null
    }
}

function Get-ItemIconPath {
    param([string]$Shortname)
    $safe = ($Shortname -replace '[^A-Za-z0-9_\.\- ]', '')
    if (-not [string]::IsNullOrWhiteSpace($safe)) {
        $p = Join-Path $Script:ItemIconDir ($safe + '.png')
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $clientIcon = Find-ClientItemIcon -Shortname $Shortname
    if ($null -ne $clientIcon) { return $clientIcon }
    return (Join-Path $Script:ItemIconDir '_placeholder.png')
}

function Update-SpawnPreview {
    param($Item)
    try {
        if ($null -eq $Item) {
            $Ctrl.ImgSpawnPreview.Source = Get-ItemIconImage -Shortname '' -DecodeWidth 128
            $Ctrl.TxtSpawnPreviewName.Text = 'No item selected'
            $Ctrl.TxtSpawnPreviewShort.Text = ''
            $Ctrl.TxtSpawnPreviewMeta.Text = ''
            $Ctrl.TxtSpawnPreviewDesc.Text = 'Select an item in the catalog to see its preview.'
            return
        }
        $sn = [string](Get-SafeProp $Item 'shortname' '')
        $Ctrl.ImgSpawnPreview.Source = Get-ItemIconImage -Shortname $sn -DecodeWidth 128
        $Ctrl.TxtSpawnPreviewName.Text = [string](Get-SafeProp $Item 'name' $sn)
        $Ctrl.TxtSpawnPreviewShort.Text = $sn
        $Ctrl.TxtSpawnPreviewMeta.Text = "Category: $([string](Get-SafeProp $Item 'category' 'Misc'))    Max stack: $([string](Get-SafeProp $Item 'stackable' 1))"
        $desc = [string](Get-SafeProp $Item 'description' '')
        $Ctrl.TxtSpawnPreviewDesc.Text = if ([string]::IsNullOrWhiteSpace($desc)) { '(No description)' } else { $desc }
    } catch {
        Write-CrashLog -Context 'Update-SpawnPreview' -ErrorObject $_
    }
}

function Build-ItemCatalogFromServer {
    $serverDir = Resolve-ManagerPath $Script:Settings.ServerDir
    $srcDir = Join-Path $serverDir 'Bundles\items'
    $outPath = Join-Path $Script:BaseDir 'items.json'
    if (-not (Test-Path $srcDir)) { return $false }
    $items = New-Object System.Collections.ArrayList
    foreach ($f in (Get-ChildItem -LiteralPath $srcDir -Filter '*.json' -ErrorAction SilentlyContinue)) {
        try {
            $j = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $j -and -not [string]::IsNullOrWhiteSpace([string](Get-SafeProp $j 'shortname' '')) -and -not [string]::IsNullOrWhiteSpace([string](Get-SafeProp $j 'Name' ''))) {
                $cat = [string](Get-SafeProp $j 'Category' 'Misc')
                if ([string]::IsNullOrWhiteSpace($cat)) { $cat = 'Misc' }
                $st = [int](Get-SafeProp $j 'stackable' 1)
                if ($st -lt 1) { $st = 1 }
                [void]$items.Add([ordered]@{
                    shortname = [string](Get-SafeProp $j 'shortname' '')
                    name      = [string](Get-SafeProp $j 'Name' '')
                    category  = $cat
                    stackable = $st
                    description = [string](Get-SafeProp $j 'Description' '')
                })
            }
        } catch { }
    }
    if ($items.Count -eq 0) { return $false }
    $sorted = @($items | Sort-Object { $_.name })
    $json = $sorted | ConvertTo-Json -Depth 3 -Compress
    [System.IO.File]::WriteAllText($outPath, $json, [System.Text.Encoding]::UTF8)
    return $true
}

function Load-ItemCatalog {
    param([switch]$ForceRebuild)
    try {
        $catPath = Join-Path $Script:BaseDir 'items.json'
        if ($ForceRebuild) {
            Find-ClientItemIconDirs
            $Script:ItemIconCache.Clear()
        }
        if ($ForceRebuild -or -not (Test-Path $catPath)) {
            Build-ItemCatalogFromServer | Out-Null
        }
        $loaded = New-Object System.Collections.ArrayList
        if (Test-Path $catPath) {
            $raw = [System.IO.File]::ReadAllText($catPath, [System.Text.Encoding]::UTF8)
            $parsed = $raw | ConvertFrom-Json
            if ($null -ne $parsed) {
                $iter = if ($parsed -is [System.Array]) { $parsed } else { @($parsed) }
                foreach ($it in $iter) {
                    if ($null -eq $it) { continue }
                    $sn = [string](Get-SafeProp $it 'shortname' '')
                    $nm = [string](Get-SafeProp $it 'name' '')
                    if ([string]::IsNullOrWhiteSpace($sn)) { continue }
                    [void]$loaded.Add([pscustomobject]@{
                        shortname = $sn
                        name      = if ($nm) { $nm } else { $sn }
                        category  = [string](Get-SafeProp $it 'category' 'Misc')
                        stackable = [int](Get-SafeProp $it 'stackable' 1)
                        description = [string](Get-SafeProp $it 'description' '')
                        iconPath  = (Get-ItemIconPath -Shortname $sn)
                    })
                }
            }
        }
        $Script:SpawnCatalog = $loaded.ToArray()
        $cats = @('All Categories') + @($Script:SpawnCatalog | Select-Object -ExpandProperty category -Unique | Sort-Object)
        $prevCat = if ($Ctrl.CmbSpawnCategory.SelectedItem) { [string]$Ctrl.CmbSpawnCategory.SelectedItem } else { 'All Categories' }
        $Ctrl.CmbSpawnCategory.ItemsSource = $cats
        $Ctrl.CmbSpawnCategory.SelectedItem = if ($cats -contains $prevCat) { $prevCat } else { 'All Categories' }
        Filter-SpawnCatalog
    } catch {
        Write-CrashLog -Context 'Load-ItemCatalog' -ErrorObject $_
    }
}

function Filter-SpawnCatalog {
    try {
        $q = if ($null -ne $Ctrl.TxtSpawnSearch.Text) { $Ctrl.TxtSpawnSearch.Text.Trim().ToLowerInvariant() } else { '' }
        $cat = if ($null -ne $Ctrl.CmbSpawnCategory.SelectedItem) { [string]$Ctrl.CmbSpawnCategory.SelectedItem } else { 'All Categories' }
        $filtered = New-Object System.Collections.ArrayList
        foreach ($it in $Script:SpawnCatalog) {
            if ($cat -ne 'All Categories' -and $it.category -ne $cat) { continue }
            if ($q -and ($it.name.ToLowerInvariant() -notlike "*$q*") -and ($it.shortname.ToLowerInvariant() -notlike "*$q*")) { continue }
            [void]$filtered.Add($it)
        }
        $Ctrl.GridSpawnItems.ItemsSource = $filtered
        $Ctrl.TxtSpawnCatalogCount.Text = "$($filtered.Count) / $(@($Script:SpawnCatalog).Count) items"
    } catch {
        Write-CrashLog -Context 'Filter-SpawnCatalog' -ErrorObject $_
    }
}

$Script:SpawnMapInfo = @{ Source = ''; Path = ''; PixelWidth = 0; PixelHeight = 0; WorldSize = 0; Seed = 0 }
$Script:SpawnMapPending = @{ Active = $false; Path = ''; StartedAt = [DateTime]::MinValue; Baseline = [DateTime]::MinValue; Size = 0; Seed = 0 }

function Get-LiveMapParams {
    $size = 0; $seed = [long]0
    [void][int]::TryParse($Ctrl.TxtWorldSize.Text.Trim(), [ref]$size)
    if ($size -lt 1000) { $size = [int]$Script:Settings.WorldSize }
    if (-not [long]::TryParse($Ctrl.TxtSeed.Text.Trim(), [ref]$seed)) { $seed = [long]$Script:Settings.Seed }
    return @{ WorldSize = $size; Seed = $seed }
}

function Get-ServerRenderMapPath {
    param([int]$WorldSize, [long]$Seed)
    $serverDir = Resolve-ManagerPath $Script:Settings.ServerDir
    return (Join-Path $serverDir "map_${WorldSize}_${Seed}.png")
}

function Test-FileReadable {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $false }
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'None')
        $len = $fs.Length
        $fs.Close()
        return ($len -gt 1000)
    } catch { return $false }
}

function Set-SpawnerMapFromFile {
    param([string]$Path, [string]$Source, [int]$WorldSize, [long]$Seed)
    $bmp = New-SafeBitmapImage -Path $Path
    if ($null -eq $bmp) { return $false }
    $Ctrl.ImgSpawnMap.Source = $bmp
    $Ctrl.TxtSpawnMapHint.Visibility = 'Collapsed'
    $Script:SpawnMapInfo = @{ Source = $Source; Path = $Path; PixelWidth = [int]$bmp.PixelWidth; PixelHeight = [int]$bmp.PixelHeight; WorldSize = $WorldSize; Seed = $Seed }
    $srcLabel = if ($Source -eq 'rendermap') { 'server render' } else { 'RustMaps' }
    $Ctrl.TxtSpawnStatus.Text = "Map loaded ($srcLabel): size $WorldSize, seed $Seed, $($bmp.PixelWidth)x$($bmp.PixelHeight) px. Click the map to pick a location."
    return $true
}

function Set-SpawnerMapMessage {
    param([string]$Message)
    $Ctrl.TxtSpawnMapHint.Text = $Message
    $Ctrl.TxtSpawnMapHint.Visibility = 'Visible'
    $Ctrl.TxtSpawnStatus.Text = $Message
}

function Sync-SpawnerMapImage {
    param([switch]$Force)
    try {
        $p = Get-LiveMapParams
        $size = [int]$p.WorldSize; $seed = [long]$p.Seed
        if (-not $Force -and $null -ne $Ctrl.ImgSpawnMap.Source -and [int]$Script:SpawnMapInfo.WorldSize -eq $size -and [long]$Script:SpawnMapInfo.Seed -eq $seed) { return }
        if ($Script:SpawnMapPending.Active -and -not $Force) { return }

        # 1) Server-rendered map (world.rendermap output) for this exact size/seed
        $renderPath = Get-ServerRenderMapPath -WorldSize $size -Seed $seed
        if ((Test-FileReadable -Path $renderPath) -and (Set-SpawnerMapFromFile -Path $renderPath -Source 'rendermap' -WorldSize $size -Seed $seed)) { return }

        # 2) RustMaps preview already loaded for this exact size/seed
        $meta = $Script:MapPreviewLastMeta
        if ($null -ne $Script:MapPreviewLastImage -and $null -ne $meta -and [int]$meta.WorldSize -eq $size -and [long]$meta.Seed -eq $seed) {
            $Ctrl.ImgSpawnMap.Source = $Script:MapPreviewLastImage
            $Ctrl.TxtSpawnMapHint.Visibility = 'Collapsed'
            $Script:SpawnMapInfo = @{ Source = 'rustmaps'; Path = [string]$meta.FilePath; PixelWidth = [int]$Script:MapPreviewLastImage.PixelWidth; PixelHeight = [int]$Script:MapPreviewLastImage.PixelHeight; WorldSize = $size; Seed = $seed }
            $Ctrl.TxtSpawnStatus.Text = "Map loaded (RustMaps): size $size, seed $seed. Click the map to pick a location."
            return
        }

        # 3) Ask the running server to render its own map
        if ($Script:RconState.Connected) {
            $baseline = if (Test-Path -LiteralPath $renderPath) { (Get-Item -LiteralPath $renderPath).LastWriteTime } else { [DateTime]::MinValue }
            if (Send-RconCommand -Command 'world.rendermap') {
                $Script:SpawnMapPending = @{ Active = $true; Path = $renderPath; StartedAt = Get-Date; Baseline = $baseline; Size = $size; Seed = $seed }
                $Ctrl.ImgSpawnMap.Source = $null
                $Script:SpawnMapInfo.Source = ''
                Set-SpawnerMapMessage "Rendering the map on the server (world.rendermap)... this takes a few seconds."
                return
            }
        }

        # 4) Nothing available
        $Ctrl.ImgSpawnMap.Source = $null
        $Script:SpawnMapInfo.Source = ''
        Set-SpawnerMapMessage "No map image for seed $seed (size $size). Start the server and click Sync Map to render it, or type X / Y / Z manually."
    } catch {
        Write-CrashLog -Context 'Sync-SpawnerMapImage' -ErrorObject $_
        try { Set-SpawnerMapMessage "Could not load the map: $($_.Exception.Message)" } catch { }
    }
}

function Update-SpawnerMapPending {
    try {
        if (-not $Script:SpawnMapPending.Active) { return }
        $pp = $Script:SpawnMapPending
        $path = [string]$pp.Path
        if (Test-Path -LiteralPath $path) {
            $lw = (Get-Item -LiteralPath $path).LastWriteTime
            if (($lw -gt [DateTime]$pp.Baseline -or ([DateTime]$pp.Baseline -eq [DateTime]::MinValue)) -and (Test-FileReadable -Path $path)) {
                $Script:SpawnMapPending.Active = $false
                [void](Set-SpawnerMapFromFile -Path $path -Source 'rendermap' -WorldSize ([int]$pp.Size) -Seed ([long]$pp.Seed))
                return
            }
        }
        if (((Get-Date) - [DateTime]$pp.StartedAt).TotalSeconds -gt 45) {
            $Script:SpawnMapPending.Active = $false
            Set-SpawnerMapMessage "The server did not produce a map image within 45 seconds. Click Sync Map to try again, or type X / Y / Z manually."
        }
    } catch {
        Write-CrashLog -Context 'Update-SpawnerMapPending' -ErrorObject $_
        $Script:SpawnMapPending.Active = $false
    }
}

function Add-SpawnHistoryEntry {
    param([string]$Entry)
    $ts = (Get-Date).ToString('HH:mm:ss')
    $Script:SpawnHistory.Insert(0, "[$ts] $Entry")
    while ($Script:SpawnHistory.Count -gt 25) { $Script:SpawnHistory.RemoveAt($Script:SpawnHistory.Count - 1) }
    $Ctrl.LstSpawnHistory.ItemsSource = $null
    $Ctrl.LstSpawnHistory.ItemsSource = @($Script:SpawnHistory)
}

function Update-SpawnTargetCombo {
    param([array]$PlayerObjects)
    try {
        $sigParts = New-Object System.Collections.ArrayList
        $entries = New-Object System.Collections.ArrayList
        if ($null -ne $PlayerObjects -and @($PlayerObjects).Count -gt 0) {
            [void]$entries.Add([pscustomobject]@{ Label = "All Online Players ($(@($PlayerObjects).Count))"; Mode = 'ALL'; SteamID = ''; DisplayName = 'All Online Players'; X = 0.0; Y = 0.0; Z = 0.0 })
            foreach ($p in $PlayerObjects) {
                $sid = ConvertTo-SteamIdText (Get-SafeProp $p 'SteamID' '')
                $dn  = [string](Get-SafeProp $p 'DisplayName' '')
                if ([string]::IsNullOrWhiteSpace($sid) -and [string]::IsNullOrWhiteSpace($dn)) { continue }
                $pos = Get-SafeProp $p 'Position' $null
                $px = if ($null -ne $pos) { [math]::Round([double](Get-SafeProp $pos 'x' 0), 1) } else { 0.0 }
                $py = if ($null -ne $pos) { [math]::Round([double](Get-SafeProp $pos 'y' 0), 1) } else { 0.0 }
                $pz = if ($null -ne $pos) { [math]::Round([double](Get-SafeProp $pos 'z' 0), 1) } else { 0.0 }
                [void]$sigParts.Add("$sid|$dn|$px,$py,$pz")
                [void]$entries.Add([pscustomobject]@{
                    Label       = "$dn ($sid) [$px, $py, $pz]"
                    Mode        = 'PLAYER'
                    SteamID     = $sid
                    DisplayName = $dn
                    X           = $px
                    Y           = $py
                    Z           = $pz
                })
            }
        } else {
            [void]$entries.Add([pscustomobject]@{ Label = '(No players online)'; Mode = 'NONE'; SteamID = ''; DisplayName = ''; X = 0.0; Y = 0.0; Z = 0.0 })
        }
        $sig = ($sigParts -join ';')
        if ($sig -eq $Script:SpawnLastPlayerSig -and $Ctrl.CmbSpawnTarget.Items.Count -gt 0) { return }
        $prevSel = $Ctrl.CmbSpawnTarget.SelectedItem
        $prevKey = if ($null -ne $prevSel) { if ($prevSel.Mode -eq 'PLAYER') { $prevSel.SteamID } else { $prevSel.Mode } } else { '' }
        $Script:SpawnLastPlayerSig = $sig
        $Ctrl.CmbSpawnTarget.DisplayMemberPath = 'Label'
        $Ctrl.CmbSpawnTarget.ItemsSource = $entries
        $picked = $null
        if ($prevKey) {
            foreach ($e in $entries) {
                if (($e.Mode -eq 'PLAYER' -and $e.SteamID -eq $prevKey) -or ($e.Mode -ne 'PLAYER' -and $e.Mode -eq $prevKey)) { $picked = $e; break }
            }
        }
        if ($null -eq $picked) {
            $picked = if ($entries.Count -gt 1) { $entries[1] } else { $entries[0] }
        }
        $Ctrl.CmbSpawnTarget.SelectedItem = $picked
    } catch {
        Write-CrashLog -Context 'Update-SpawnTargetCombo' -ErrorObject $_
    }
}

function Invoke-SpawnSingleItem {
    param([string]$Shortname, [int]$Amount)
    if ([string]::IsNullOrWhiteSpace($Shortname)) { return $false }
    if ($Amount -lt 1) { $Amount = 1 }
    if (-not $Script:RconState.Connected) {
        $Ctrl.TxtSpawnStatus.Text = 'WebRCON is not connected. Start the server first.'
        Set-Footer 'WebRCON is not connected.'
        return $false
    }
    $selTarget = $Ctrl.CmbSpawnTarget.SelectedItem
    $allTargets = @()
    if ($null -ne $Ctrl.CmbSpawnTarget.ItemsSource) {
        foreach ($t in $Ctrl.CmbSpawnTarget.ItemsSource) {
            if ($t.Mode -eq 'PLAYER') { $allTargets += $t }
        }
    }
    if ($Ctrl.RbLocInventory.IsChecked) {
        $targets = if ($null -ne $selTarget -and $selTarget.Mode -eq 'ALL') { $allTargets } elseif ($null -ne $selTarget -and $selTarget.Mode -eq 'PLAYER') { @($selTarget) } else { @() }
        if (@($targets).Count -eq 0) {
            $Ctrl.TxtSpawnStatus.Text = 'No online player selected for inventory spawn.'
            Set-Footer 'Select an online player or switch to Map Location.'
            return $false
        }
        foreach ($t in $targets) {
            $idArg = if (-not [string]::IsNullOrWhiteSpace($t.SteamID)) { $t.SteamID } else { $t.DisplayName }
            $cmd = "inventory.giveto `"$idArg`" `"$Shortname`" $Amount"
            Send-RconCommand -Command $cmd -FooterLabel "Give $Shortname x$Amount" | Out-Null
            Add-SpawnHistoryEntry "INV: $Shortname x$Amount -> $($t.DisplayName)"
        }
        $Ctrl.TxtSpawnStatus.Text = "Sent inventory.giveto $Shortname x$Amount to $(@($targets).Count) player(s)."
        return $true
    } elseif ($Ctrl.RbLocPlayerFeet.IsChecked) {
        $targets = if ($null -ne $selTarget -and $selTarget.Mode -eq 'ALL') { $allTargets } elseif ($null -ne $selTarget -and $selTarget.Mode -eq 'PLAYER') { @($selTarget) } else { @() }
        if (@($targets).Count -eq 0) {
            $Ctrl.TxtSpawnStatus.Text = 'No online player selected for feet drop.'
            Set-Footer 'Select an online player or switch to Map Location.'
            return $false
        }
        $drops = [Math]::Min($Amount, 10)
        foreach ($t in $targets) {
            $dropY = [math]::Round([double]$t.Y + 1.2, 2)
            $posStr = "$($t.X),$dropY,$($t.Z)"
            for ($d = 0; $d -lt $drops; $d++) {
                Send-RconCommand -Command "entity.spawnitem $Shortname `"$posStr`"" -FooterLabel "Drop $Shortname" | Out-Null
            }
            Add-SpawnHistoryEntry "FEET: $Shortname x$drops @ $($t.DisplayName) ($posStr)"
        }
        $capNote = if ($Amount -gt 10) { ' (vanilla world drops capped at 10 entities)' } else { '' }
        $Ctrl.TxtSpawnStatus.Text = "Dropped $Shortname x$drops at $(@($targets).Count) player(s)' feet$capNote."
        return $true
    } else {
        $cx = 0.0; $cy = 120.0; $cz = 0.0
        if (-not [double]::TryParse($Ctrl.TxtSpawnX.Text.Trim(), [ref]$cx)) { $cx = 0.0 }
        if (-not [double]::TryParse($Ctrl.TxtSpawnY.Text.Trim(), [ref]$cy)) { $cy = 120.0 }
        if (-not [double]::TryParse($Ctrl.TxtSpawnZ.Text.Trim(), [ref]$cz)) { $cz = 0.0 }
        $posStr = "$([math]::Round($cx,1)),$([math]::Round($cy,1)),$([math]::Round($cz,1))"
        $drops = [Math]::Min($Amount, 10)
        for ($d = 0; $d -lt $drops; $d++) {
            Send-RconCommand -Command "entity.spawnitem $Shortname `"$posStr`"" -FooterLabel "Map Drop $Shortname" | Out-Null
        }
        Add-SpawnHistoryEntry "MAP: $Shortname x$drops @ ($posStr)"
        $capNote = if ($Amount -gt 10) { ' (vanilla world drops capped at 10 entities)' } else { '' }
        $Ctrl.TxtSpawnStatus.Text = "Spawned $Shortname x$drops at ($posStr)$capNote."
        return $true
    }
}

$Ctrl.MainTabs.Add_SelectionChanged({
    try {
        $ti = $Ctrl.MainTabs.SelectedItem
        if ($null -ne $ti -and [string]$ti.Header -eq 'Item Spawner') {
            if (@($Script:SpawnCatalog).Count -eq 0 -and -not $Script:InstallState.Busy) { Load-ItemCatalog }
            Sync-SpawnerMapImage
        }
        if ($null -ne $ti -and [string]$ti.Header -eq 'Vehicles & Animals') { Sync-VehicleMapImage; Request-VehTerrainExport; Update-VehicleTargetCombo }
    } catch { Write-CrashLog -Context 'MainTabs.SelectionChanged' -ErrorObject $_ }
})
$Ctrl.TxtSpawnSearch.Add_TextChanged({ Filter-SpawnCatalog })
$Ctrl.CmbSpawnCategory.Add_SelectionChanged({ Filter-SpawnCatalog })
$Ctrl.BtnSpawnRefreshCatalog.Add_Click({ Load-ItemCatalog -ForceRebuild; Set-Footer "Rebuilt item catalog ($(@($Script:SpawnCatalog).Count) items)." })
function Find-VisualChildImage {
    param($Parent)
    if ($null -eq $Parent) { return $null }
    $n = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($Parent)
    for ($k = 0; $k -lt $n; $k++) {
        $child = [System.Windows.Media.VisualTreeHelper]::GetChild($Parent, $k)
        if ($child -is [System.Windows.Controls.Image]) { return $child }
        $found = Find-VisualChildImage -Parent $child
        if ($null -ne $found) { return $found }
    }
    return $null
}

$Ctrl.GridSpawnItems.Add_LoadingRow({
    param($sender, $e)
    try {
        $item = $e.Row.Item
        if ($null -eq $item) { return }
        $row = $e.Row
        $apply = {
            try {
                $img = Find-VisualChildImage -Parent $row
                if ($null -eq $img) { $row.ApplyTemplate() | Out-Null; $row.UpdateLayout(); $img = Find-VisualChildImage -Parent $row }
                if ($null -ne $img) {
                    $it = $row.Item
                    $sn = if ($null -ne $it) { [string](Get-SafeProp $it 'shortname' '') } else { '' }
                    $img.Source = Get-ItemIconImage -Shortname $sn -DecodeWidth 64
                }
            } catch {
                Write-CrashLog -Context 'GridSpawnItems.ApplyRowIcon' -ErrorObject $_
            }
        }.GetNewClosure()
        [void]$row.Dispatcher.BeginInvoke([action]$apply, [System.Windows.Threading.DispatcherPriority]::Loaded)
    } catch {
        Write-CrashLog -Context 'GridSpawnItems.LoadingRow' -ErrorObject $_
    }
})

$Ctrl.GridSpawnItems.Add_SelectionChanged({
    $sel = $Ctrl.GridSpawnItems.SelectedItem
    if ($null -ne $sel) {
        $Ctrl.TxtSpawnSelectedItem.Text = "$($sel.name) ($($sel.shortname)) — max stack $($sel.stackable)"
    }
    Update-SpawnPreview -Item $sel
})
$Ctrl.BtnAmt1.Add_Click({ $Ctrl.TxtSpawnAmount.Text = '1' })
$Ctrl.BtnAmt10.Add_Click({ $Ctrl.TxtSpawnAmount.Text = '10' })
$Ctrl.BtnAmt100.Add_Click({ $Ctrl.TxtSpawnAmount.Text = '100' })
$Ctrl.BtnAmt1000.Add_Click({ $Ctrl.TxtSpawnAmount.Text = '1000' })
$Ctrl.BtnAmtStack.Add_Click({
    $sel = $Ctrl.GridSpawnItems.SelectedItem
    if ($null -ne $sel -and [int]$sel.stackable -gt 0) { $Ctrl.TxtSpawnAmount.Text = [string]$sel.stackable }
})
$Ctrl.BtnSpawnSyncMap.Add_Click({
    try { Sync-SpawnerMapImage -Force } catch { Write-CrashLog -Context 'BtnSpawnSyncMap' -ErrorObject $_ }
})
$Ctrl.ImgSpawnMap.Add_MouseLeftButtonDown({
    param($s, $e)
    try {
        $w = $Ctrl.ImgSpawnMap.ActualWidth
        $h = $Ctrl.ImgSpawnMap.ActualHeight
        if ($w -le 1 -or $h -le 1) { return }
        $pt = $e.GetPosition($Ctrl.ImgSpawnMap)
        $ws = [double]$Script:Settings.WorldSize
        if ($ws -lt 1000) { $ws = 3000.0 }
        if ([string]$Script:SpawnMapInfo.Source -eq 'rendermap' -and [int]$Script:SpawnMapInfo.PixelWidth -gt 0) {
            # Server rendermap: 1 pixel = 1 metre, image centre = world origin (ocean margin included), north = up
            $pxImg = ($pt.X / $w) * [double]$Script:SpawnMapInfo.PixelWidth
            $pyImg = ($pt.Y / $h) * [double]$Script:SpawnMapInfo.PixelHeight
            $wx = [math]::Round($pxImg - ([double]$Script:SpawnMapInfo.PixelWidth / 2.0), 1)
            $wz = [math]::Round(([double]$Script:SpawnMapInfo.PixelHeight / 2.0) - $pyImg, 1)
        } else {
            $wx = [math]::Round((($pt.X / $w) - 0.5) * $ws, 1)
            $wz = [math]::Round((0.5 - ($pt.Y / $h)) * $ws, 1)
        }
        $Ctrl.TxtSpawnX.Text = [string]$wx
        $Ctrl.TxtSpawnZ.Text = [string]$wz
        if ([string]::IsNullOrWhiteSpace($Ctrl.TxtSpawnY.Text)) { $Ctrl.TxtSpawnY.Text = '120' }
        [System.Windows.Controls.Canvas]::SetLeft($Ctrl.PinSpawnMap, $pt.X - 6)
        [System.Windows.Controls.Canvas]::SetTop($Ctrl.PinSpawnMap, $pt.Y - 6)
        $Ctrl.PinSpawnMap.Visibility = 'Visible'
        $Ctrl.RbLocMap.IsChecked = $true
        $Ctrl.TxtSpawnStatus.Text = "Map target set to X=$wx, Y=$($Ctrl.TxtSpawnY.Text), Z=$wz"
    } catch {
        Write-CrashLog -Context 'ImgSpawnMap.Click' -ErrorObject $_
    }
})
$Ctrl.BtnSpawnItem.Add_Click({
    try {
        $sel = $Ctrl.GridSpawnItems.SelectedItem
        if ($null -eq $sel) { $Ctrl.TxtSpawnStatus.Text = 'Select an item from the catalog first.'; return }
        $amt = 1
        if (-not [int]::TryParse($Ctrl.TxtSpawnAmount.Text.Trim(), [ref]$amt) -or $amt -lt 1) { $amt = 1 }
        Invoke-SpawnSingleItem -Shortname $sel.shortname -Amount $amt | Out-Null
    } catch {
        Write-CrashLog -Context 'BtnSpawnItem' -ErrorObject $_
    }
})
$Ctrl.BtnKitStarter.Add_Click({
    try {
        foreach ($k in @(@('stonehatchet',1),@('stone.pickaxe',1),@('bow.hunting',1),@('arrow.wooden',24),@('bandage',4),@('wood',1000))) {
            if (-not (Invoke-SpawnSingleItem -Shortname $k[0] -Amount $k[1])) { break }
        }
    } catch { Write-CrashLog -Context 'BtnKitStarter' -ErrorObject $_ }
})
$Ctrl.BtnKitBuilding.Add_Click({
    try {
        foreach ($k in @(@('building.planner',1),@('hammer',1),@('cupboard.tool',1),@('wood',5000),@('stones',5000),@('metal.fragments',2000))) {
            if (-not (Invoke-SpawnSingleItem -Shortname $k[0] -Amount $k[1])) { break }
        }
    } catch { Write-CrashLog -Context 'BtnKitBuilding' -ErrorObject $_ }
})
$Ctrl.BtnKitRaid.Add_Click({
    try {
        foreach ($k in @(@('rifle.ak',1),@('ammo.rifle',128),@('syringe.medical',6),@('explosive.timed',4),@('metal.facemask',1),@('metal.plate.torso',1))) {
            if (-not (Invoke-SpawnSingleItem -Shortname $k[0] -Amount $k[1])) { break }
        }
    } catch { Write-CrashLog -Context 'BtnKitRaid' -ErrorObject $_ }
})


# ============================================================================
# UI REFRESH TIMERS
# ============================================================================
$Script:LogTimer = New-Object System.Windows.Threading.DispatcherTimer
$Script:LogTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$Script:LogTimer.Add_Tick({
    try {
        $sbInst = New-Object System.Text.StringBuilder
        $line = $null
        while ($Script:InstallState.LogQueue.TryDequeue([ref]$line)) {
            [void]$sbInst.AppendLine($line)
        }
        if ($sbInst.Length -gt 0) {
            $Ctrl.TxtInstallLog.AppendText($sbInst.ToString())
            $Ctrl.TxtInstallLog.ScrollToEnd()
        }
        $repItem = $null
        while ($Script:RconState.ReplyQueue.TryDequeue([ref]$repItem)) {
            if ($null -ne $repItem -and $Script:PendingCommandLabels.ContainsKey($repItem.Id)) {
                $lbl = [string]$Script:PendingCommandLabels[$repItem.Id]
                $Script:PendingCommandLabels.Remove($repItem.Id)
                $msgOut = [string]$repItem.Message
                if ($lbl -eq 'Description readback') {
                    Complete-DescriptionCheck -Reply $msgOut
                    continue
                }
                if ($msgOut.Length -gt 130) { $msgOut = $msgOut.Substring(0, 130) + '...' }
                Set-Footer "$lbl -> $msgOut"
                if ($lbl -like 'Give *' -or $lbl -like 'Drop *' -or $lbl -like 'Map Drop *') {
                    $Ctrl.TxtSpawnStatus.Text = "Server reply: $msgOut"
                }
                if ($lbl -like 'Spawn *') {
                    $Ctrl.TxtVehStatus.Text = "Server reply: $msgOut"
                }
            }
        }
        if ($null -ne $Script:DescriptionCheck -and ((Get-Date) - [DateTime]$Script:DescriptionCheck.StartedAt).TotalSeconds -gt 10) {
            $Script:DescriptionCheck = $null
            $descTimeout = 'Description saved locally, but the server did not confirm the live change. Check the Console & Players tab.'
            Set-ServerInfoStatus $descTimeout
            Set-Footer $descTimeout
        }
        Update-SpawnerMapPending
        Update-VehTerrainPending
        if ($null -ne $Ctrl.ImgSpawnMap.Source -and $null -eq $Ctrl.ImgVehMap.Source) { $Ctrl.ImgVehMap.Source = $Ctrl.ImgSpawnMap.Source; $Ctrl.TxtVehMapHint.Visibility = 'Collapsed' }
        if ($Script:MapPreviewState.Completed) {
        $Script:MapPreviewState.Completed = $false
        $mapRes = $Script:MapPreviewState.Result
        Dispose-ActiveMapWorker
        Apply-MapPreviewResult -Res $mapRes
    }

    if ($Script:InstallState.Completed) {
            $Script:InstallState.Completed = $false
            $Ctrl.TxtInstallerStatus.Text = $Script:InstallState.StatusText
            if ($null -ne $Script:ActiveInstallPS) {
                try { $Script:ActiveInstallPS.EndInvoke($Script:ActiveInstallAsync) } catch { }
                try { $Script:ActiveInstallPS.Dispose() } catch { }
                try { $Script:ActiveInstallRS.Dispose() } catch { }
                $Script:ActiveInstallPS = $null
                $Script:ActiveInstallRS = $null
            }
            Refresh-PluginsGrid
            if (@($Script:SpawnCatalog).Count -eq 0 -or -not (Test-Path (Join-Path $Script:BaseDir 'items.json'))) {
                Load-ItemCatalog
            }
            Set-Footer "$($Script:InstallState.LastAction): $($Script:InstallState.StatusText)"
        }

        $sbCon = New-Object System.Text.StringBuilder
        $cline = $null
        $count = 0
        while ($count -lt 100 -and $Script:RconState.LogQueue.TryDequeue([ref]$cline)) {
            [void]$sbCon.AppendLine($cline)
            $count++
        }
        if ($sbCon.Length -gt 0) {
            if ($Ctrl.TxtConsoleLog.Text.Length -gt 120000) {
                $Ctrl.TxtConsoleLog.Text = $Ctrl.TxtConsoleLog.Text.Substring($Ctrl.TxtConsoleLog.Text.Length - 60000)
            }
            $Ctrl.TxtConsoleLog.AppendText($sbCon.ToString())
            $Ctrl.TxtConsoleLog.ScrollToEnd()
        }
    } catch {
        Write-CrashLog -Context 'LogTimer.Tick' -ErrorObject $_
    }
})

$Script:StatusTimer = New-Object System.Windows.Threading.DispatcherTimer
$Script:StatusTimer.Interval = [TimeSpan]::FromMilliseconds(1500)
$Script:StatusTimer.Add_Tick({
    try {
        $serverDir = Resolve-ManagerPath $Script:Settings.ServerDir
        $fw = Get-DetectedFramework -ServerDir $serverDir
        $Ctrl.TxtFrameworkBadge.Text = "Framework: $fw"
        $Ctrl.TxtModTabFramework.Text = $fw

        $proc = Get-RustServerProcess
        if ($null -ne $proc) {
            $Script:RconState.ServerRunning = $true
            $Ctrl.TxtStatusBadge.Text = 'RUNNING'
            $Ctrl.BadgeStatus.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#166534')
            $Ctrl.BtnStartServer.IsEnabled = $false
            $Ctrl.BtnStopServer.IsEnabled = $true
            $Ctrl.BtnRestartServer.IsEnabled = $true

            $startTime = try { $proc.StartTime } catch { $Script:ServerStartTime }
            $upStr = if ($startTime) {
                $ts = (Get-Date) - $startTime
                '{0:D2}:{1:D2}:{2:D2}' -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds
            } else { '--' }
            $Ctrl.TxtPidUptime.Text = "PID: $($proc.Id)  |  Uptime: $upStr"
            $memMb = [math]::Round($proc.WorkingSet64 / 1MB, 0)
            $Ctrl.TxtStatMemory.Text = "$memMb MB"
        } else {
            $Script:RconState.ServerRunning = $false
            $Script:RconState.ServerInfo = $null
            $Script:RconState.PlayerList = @()
            $Ctrl.TxtStatusBadge.Text = 'STOPPED'
            $Ctrl.BadgeStatus.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#374151')
            $Ctrl.BtnStartServer.IsEnabled = $true
            $Ctrl.BtnStopServer.IsEnabled = $false
            $Ctrl.BtnRestartServer.IsEnabled = $false
            $Ctrl.TxtPidUptime.Text = 'PID: --  |  Uptime: --'
            $Ctrl.TxtStatPlayers.Text = "0 / $($Script:Settings.MaxPlayers)"
            $Ctrl.TxtStatFps.Text = '--'
            $Ctrl.TxtStatEntities.Text = '--'
            $Ctrl.TxtStatMemory.Text = '-- MB'
        }

        if ($Script:RconState.Connected) {
            $Ctrl.TxtRconBadge.Text = 'WebRCON: Connected'
            $Ctrl.TxtRconBadge.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#22C55E')
            $info = $Script:RconState.ServerInfo
            if ($null -ne $info -and -not ($info -is [System.Array])) {
                $playersVal    = Get-SafeProp $info 'Players' 0
                $maxPlayersVal = Get-SafeProp $info 'MaxPlayers' $Script:Settings.MaxPlayers
                $fpsVal        = Get-SafeProp $info 'Framerate' '--'
                $entVal        = Get-SafeProp $info 'EntityCount' $null
                $memVal        = Get-SafeProp $info 'Memory' $null
                $Ctrl.TxtStatPlayers.Text  = "$playersVal / $maxPlayersVal"
                $Ctrl.TxtStatFps.Text      = if ($fpsVal -is [double] -or $fpsVal -is [float] -or $fpsVal -is [decimal]) { [string][math]::Round([double]$fpsVal, 0) } else { [string]$fpsVal }
                $Ctrl.TxtStatEntities.Text = if ($null -ne $entVal) { ('{0:N0}' -f [int]$entVal) } else { '--' }
                if ($null -ne $memVal -and [double]$memVal -gt 0) { $Ctrl.TxtStatMemory.Text = "$memVal MB" }
            }
            $plist = $Script:RconState.PlayerList
            $rows = New-Object System.Collections.ArrayList
            if ($null -ne $plist) {
                $iter = if ($plist -is [System.Array]) { $plist } else { @($plist) }
                foreach ($p in $iter) {
                    if ($null -eq $p -or ($p -is [System.Array])) { continue }
                    $steamId = [string](Get-SafeProp $p 'SteamID' '')
                    $dispName = [string](Get-SafeProp $p 'DisplayName' '')
                    if ([string]::IsNullOrWhiteSpace($steamId) -and [string]::IsNullOrWhiteSpace($dispName)) { continue }
                    $rawSec = Get-SafeProp $p 'ConnectedSeconds' 0
                    $sec = try { [int]$rawSec } catch { 0 }
                    if ($sec -lt 0) { $sec = 0 }
                    $connTs = [TimeSpan]::FromSeconds($sec)
                    $rawHealth = Get-SafeProp $p 'Health' 0
                    $healthVal = try { [math]::Round([double]$rawHealth, 0) } catch { 0 }
                    $pingVal = [string](Get-SafeProp $p 'Ping' '0')
                    [void]$rows.Add([pscustomobject]@{
                        SteamID     = $steamId
                        DisplayName = $dispName
                        Ping        = $pingVal
                        Health      = $healthVal
                        Connected   = ('{0:D2}:{1:D2}:{2:D2}' -f [int]$connTs.TotalHours, $connTs.Minutes, $connTs.Seconds)
                    })
                }
            }
            $Ctrl.GridPlayers.ItemsSource = $rows
            Update-SpawnTargetCombo -PlayerObjects ($plist)
            Update-VehicleTargetCombo
        } else {
            if ($Script:RconState.ServerRunning) {
                $Ctrl.TxtRconBadge.Text = 'WebRCON: Connecting...'
                $Ctrl.TxtRconBadge.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#F59E0B')
            } else {
                $Ctrl.TxtRconBadge.Text = 'WebRCON: Disconnected'
                $Ctrl.TxtRconBadge.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#9CA3AF')
            }
            if ($null -ne $Ctrl.GridPlayers.ItemsSource) {
                $Ctrl.GridPlayers.ItemsSource = $null
            }
            Update-SpawnTargetCombo -PlayerObjects @()
            Update-VehicleTargetCombo
        }
    } catch {
        Write-CrashLog -Context 'StatusTimer.Tick' -ErrorObject $_
    }
})

# ============================================================================
# INITIALIZE & SHOW
# ============================================================================
Populate-SettingsUI
Initialize-NetworkMode
Populate-VerifiedSeedsCombo
Update-MapModeButtons
Refresh-PluginsGrid
try { Load-ItemCatalog } catch { Write-CrashLog -Context 'Startup.Load-ItemCatalog' -ErrorObject $_ }
try { Update-SpawnTargetCombo -PlayerObjects @() } catch { Write-CrashLog -Context 'Startup.Update-SpawnTargetCombo' -ErrorObject $_ }


# ============================================================================
# VEHICLES & ANIMALS SPAWNER + RESPAWN COOLDOWN
# ============================================================================
$Script:VehicleCatalog = @(
    [pscustomobject]@{ Name = 'Horse (ridable)';              Prefab = 'ridablehorse';               Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Rowboat';                       Prefab = 'rowboat';                     Category = 'Vehicle'; Terrain = 'Water'; Lift = 0.5 }
    [pscustomobject]@{ Name = 'RHIB';                          Prefab = 'rhib';                        Category = 'Vehicle'; Terrain = 'Water'; Lift = 0.5 }
    [pscustomobject]@{ Name = 'Kayak';                         Prefab = 'kayak';                       Category = 'Vehicle'; Terrain = 'Water'; Lift = 0.5 }
    [pscustomobject]@{ Name = 'Solo Submarine';                Prefab = 'submarinesolo.entity';        Category = 'Vehicle'; Terrain = 'Water'; Lift = 0.0 }
    [pscustomobject]@{ Name = 'Duo Submarine';                 Prefab = 'submarineduo.entity';         Category = 'Vehicle'; Terrain = 'Water'; Lift = 0.0 }
    [pscustomobject]@{ Name = 'Tugboat';                       Prefab = 'tugboat';                     Category = 'Vehicle'; Terrain = 'Water'; Lift = 0.5 }
    [pscustomobject]@{ Name = 'PT Boat';                       Prefab = 'ptboat';                      Category = 'Vehicle'; Terrain = 'Water'; Lift = 0.5 }
    [pscustomobject]@{ Name = 'Diver Propulsion Vehicle';      Prefab = 'dpv.deployed';                Category = 'Vehicle'; Terrain = 'Water'; Lift = 0.0 }
    [pscustomobject]@{ Name = 'Minicopter';                    Prefab = 'minicopter.entity';           Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.5 }
    [pscustomobject]@{ Name = 'Scrap Transport Helicopter';    Prefab = 'scraptransporthelicopter';    Category = 'Vehicle'; Terrain = 'Land';  Lift = 2.0 }
    [pscustomobject]@{ Name = 'Attack Helicopter';             Prefab = 'attackhelicopter.entity';     Category = 'Vehicle'; Terrain = 'Land';  Lift = 2.0 }
    [pscustomobject]@{ Name = 'Hot Air Balloon';               Prefab = 'hotairballoon';               Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.5 }
    [pscustomobject]@{ Name = 'Modular Car (2 modules)';       Prefab = '2module_car_spawned.entity';  Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Modular Car (3 modules)';       Prefab = '3module_car_spawned.entity';  Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Modular Car (4 modules)';       Prefab = '4module_car_spawned.entity';  Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Motorbike';                     Prefab = 'motorbike';                   Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Motorbike with Sidecar';        Prefab = 'motorbike_sidecar';           Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Pedal Bike';                    Prefab = 'pedalbike';                   Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Pedal Trike';                   Prefab = 'pedaltrike';                  Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Snowmobile';                    Prefab = 'snowmobile';                  Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Tomaha Snowmobile';             Prefab = 'tomahasnowmobile';            Category = 'Vehicle'; Terrain = 'Land';  Lift = 1.0 }
    [pscustomobject]@{ Name = 'Bear';                          Prefab = 'bear';                        Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Polar Bear';                    Prefab = 'polarbear';                   Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Wolf';                          Prefab = 'wolf2';                       Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Boar';                          Prefab = 'boar';                        Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Stag';                          Prefab = 'stag';                        Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Chicken';                       Prefab = 'chicken';                     Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Shark';                         Prefab = 'simpleshark';                 Category = 'Animal';  Terrain = 'Water'; Lift = -1.5 }
    [pscustomobject]@{ Name = 'Panther';                       Prefab = 'panther';                     Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Tiger';                         Prefab = 'tiger';                       Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Crocodile';                     Prefab = 'crocodile';                   Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Snake';                         Prefab = 'snake.entity';                Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Cow';                           Prefab = 'cow';                         Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Bull';                          Prefab = 'bull';                        Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Sheep';                         Prefab = 'sheep';                       Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
    [pscustomobject]@{ Name = 'Rabbit';                        Prefab = 'rabbit';                      Category = 'Animal';  Terrain = 'Land';  Lift = 0.5 }
)
$Script:VehHistory = New-Object System.Collections.ArrayList
$Script:VehLastPlayerSig = $null
$Script:VehTerrain = @{ Seed = [long]0; Size = 0; Height = $null; Water = $null; Res = 0; LoadedAt = [DateTime]::MinValue }
$Script:VehMapRequestedAt = [DateTime]::MinValue

function Filter-VehicleCatalog {
    try {
        $q = ([string]$Ctrl.TxtVehSearch.Text).Trim().ToLowerInvariant()
        $cat = [string]$Ctrl.CmbVehCategory.SelectedItem
        $rows = @($Script:VehicleCatalog | Where-Object {
            ($cat -eq '' -or $cat -eq 'All' -or $_.Category -eq $cat) -and
            ($q -eq '' -or $_.Name.ToLowerInvariant().Contains($q) -or $_.Prefab.ToLowerInvariant().Contains($q))
        })
        $Ctrl.GridVehicles.ItemsSource = $rows
        $Ctrl.TxtVehCount.Text = "$($rows.Count) of $(@($Script:VehicleCatalog).Count)"
    } catch { Write-CrashLog -Context 'Filter-VehicleCatalog' -ErrorObject $_ }
}

function Update-VehicleTargetCombo {
    try {
        $src = $Ctrl.CmbSpawnTarget.ItemsSource
        if ($null -eq $src) { return }
        $entries = @($src | Where-Object { $_.Mode -ne 'ALL' })
        $sig = (@($entries | ForEach-Object { "$($_.SteamID)|$($_.X),$($_.Y),$($_.Z)" }) -join ';')
        if ($sig -eq $Script:VehLastPlayerSig -and $Ctrl.CmbVehTarget.Items.Count -gt 0) { return }
        $prev = $Ctrl.CmbVehTarget.SelectedItem
        $prevKey = if ($null -ne $prev) { [string]$prev.SteamID } else { '' }
        $Script:VehLastPlayerSig = $sig
        $Ctrl.CmbVehTarget.DisplayMemberPath = 'Label'
        $Ctrl.CmbVehTarget.ItemsSource = $entries
        $picked = $null
        if ($prevKey) { foreach ($e in $entries) { if ($e.Mode -eq 'PLAYER' -and [string]$e.SteamID -eq $prevKey) { $picked = $e; break } } }
        if ($null -eq $picked -and $entries.Count -gt 0) { $picked = $entries[0] }
        $Ctrl.CmbVehTarget.SelectedItem = $picked
    } catch { Write-CrashLog -Context 'Update-VehicleTargetCombo' -ErrorObject $_ }
}

function Get-VehTerrainDir {
    return (Join-Path $env:USERPROFILE 'AppData\LocalLow\Facepunch Studios LTD\Rust')
}

function Import-VehTerrainData {
    # Reads heightmap.raw / watermap.raw exported by the server (data.export). 16-bit signed, 2049x2049, row = Z (south first).
    try {
        $p = Get-LiveMapParams
        $dir = Get-VehTerrainDir
        $hp = Join-Path $dir 'heightmap.raw'
        $wp = Join-Path $dir 'watermap.raw'
        if (-not (Test-Path -LiteralPath $hp)) { return $false }
        $hb = [IO.File]::ReadAllBytes($hp)
        $res = [int][math]::Round([math]::Sqrt($hb.Length / 2))
        if (($res * $res * 2) -ne $hb.Length) { return $false }
        $Script:VehTerrain.Height = $hb
        $Script:VehTerrain.Res = $res
        if (Test-Path -LiteralPath $wp) {
            $wb = [IO.File]::ReadAllBytes($wp)
            if ($wb.Length -eq $hb.Length) { $Script:VehTerrain.Water = $wb } else { $Script:VehTerrain.Water = $null }
        }
        $Script:VehTerrain.Seed = [long]$p.Seed
        $Script:VehTerrain.Size = [int]$p.WorldSize
        $Script:VehTerrain.LoadedAt = (Get-Item -LiteralPath $hp).LastWriteTime
        return $true
    } catch {
        Write-CrashLog -Context 'Import-VehTerrainData' -ErrorObject $_
        return $false
    }
}

function Request-VehTerrainExport {
    param([switch]$Force)
    try {
        if (-not $Script:RconState.Connected) { return }
        $hp = Join-Path (Get-VehTerrainDir) 'heightmap.raw'
        $stale = $true
        if (Test-Path -LiteralPath $hp) {
            $age = ((Get-Date) - (Get-Item -LiteralPath $hp).LastWriteTime).TotalMinutes
            if ($age -lt 30) { $stale = $false }
        }
        if ($Force -or $stale -or $null -eq $Script:VehTerrain.Height) {
            if (((Get-Date) - [DateTime]$Script:VehMapRequestedAt).TotalSeconds -lt 8) { return }
            $Script:VehMapRequestedAt = Get-Date
            Send-RconCommand -Command 'data.export heightmap' | Out-Null
            Send-RconCommand -Command 'data.export watermap' | Out-Null
        } else {
            [void](Import-VehTerrainData)
        }
    } catch { Write-CrashLog -Context 'Request-VehTerrainExport' -ErrorObject $_ }
}

function Update-VehTerrainPending {
    try {
        if ($Script:VehMapRequestedAt -eq [DateTime]::MinValue) { return }
        $hp = Join-Path (Get-VehTerrainDir) 'heightmap.raw'
        if (Test-Path -LiteralPath $hp) {
            $lw = (Get-Item -LiteralPath $hp).LastWriteTime
            if ($lw -ge ([DateTime]$Script:VehMapRequestedAt).AddSeconds(-1) -and $lw -ne [DateTime]$Script:VehTerrain.LoadedAt) {
                if (Import-VehTerrainData) {
                    $Script:VehMapRequestedAt = [DateTime]::MinValue
                    Update-VehTerrainInfo
                }
            }
        }
        if ($Script:VehMapRequestedAt -ne [DateTime]::MinValue -and ((Get-Date) - [DateTime]$Script:VehMapRequestedAt).TotalSeconds -gt 30) {
            $Script:VehMapRequestedAt = [DateTime]::MinValue
            [void](Import-VehTerrainData)
        }
    } catch { Write-CrashLog -Context 'Update-VehTerrainPending' -ErrorObject $_ }
}

function Get-VehTerrainSample {
    param([double]$X, [double]$Z)
    if ($null -eq $Script:VehTerrain.Height) { [void](Import-VehTerrainData) }
    if ($null -eq $Script:VehTerrain.Height) { return $null }
    $res = [int]$Script:VehTerrain.Res
    $size = [double]$Script:VehTerrain.Size
    if ($size -lt 1000) { $size = 3000.0 }
    $fx = ($X + $size / 2.0) / $size * ($res - 1)
    $fz = ($Z + $size / 2.0) / $size * ($res - 1)
    $ix = [int][math]::Round($fx); $iz = [int][math]::Round($fz)
    if ($ix -lt 0) { $ix = 0 }; if ($ix -gt $res - 1) { $ix = $res - 1 }
    if ($iz -lt 0) { $iz = 0 }; if ($iz -gt $res - 1) { $iz = $res - 1 }
    $off = (($iz * $res) + $ix) * 2
    $hv = [BitConverter]::ToInt16([byte[]]$Script:VehTerrain.Height, $off)
    $ground = ($hv / 32767.0) * 1000.0 - 500.0
    $water = $null
    if ($null -ne $Script:VehTerrain.Water) {
        $wv = [BitConverter]::ToInt16([byte[]]$Script:VehTerrain.Water, $off)
        if ($wv -ne 0) { $water = ($wv / 32767.0) * 1000.0 - 500.0 }
    }
    $inWater = $false
    $surface = $ground
    if ($null -ne $water -and $water -gt ($ground + 0.3)) {
        $inWater = $true
        $surface = $water
    } elseif ($ground -lt -0.5) {
        $inWater = $true
        $surface = 0.0
    }
    return @{ Ground = $ground; Water = $water; InWater = $inWater; Surface = $surface }
}

function Get-VehSpawnY {
    param($Sample, $Entry, [double]$FallbackY)
    $lift = [double]$Entry.Lift
    if ($null -eq $Sample) { return ($FallbackY + [math]::Max($lift, 1.0)) }
    if ([string]$Entry.Terrain -eq 'Water') {
        if ($Sample.InWater) {
            $pf = [string]$Entry.Prefab
            if ($pf -like 'submarine*' -or $pf -eq 'simpleshark' -or $pf -eq 'dpv.deployed') {
                $y = [double]$Sample.Surface - 1.5
                if ($y -lt ([double]$Sample.Ground + 0.5)) { $y = [double]$Sample.Ground + 0.5 }
                return $y
            }
            return ([double]$Sample.Surface + 0.5)
        }
        return ([double]$Sample.Ground + 1.0)
    }
    $base = [double]$Sample.Ground
    if ($Sample.InWater -and [double]$Sample.Surface -gt $base) { $base = [double]$Sample.Surface }
    return ($base + $lift)
}

function Update-VehTerrainInfo {
    try {
        $x = 0.0; $z = 0.0
        if (-not [double]::TryParse($Ctrl.TxtVehX.Text.Trim(), [ref]$x)) { return }
        if (-not [double]::TryParse($Ctrl.TxtVehZ.Text.Trim(), [ref]$z)) { return }
        $s = Get-VehTerrainSample -X $x -Z $z
        if ($null -eq $s) { $Ctrl.TxtVehTerrainInfo.Text = 'Terrain height not loaded yet. It loads from the server a few seconds after opening this tab.'; return }
        $kind = if ($s.InWater) { 'WATER' } else { 'land' }
        $Ctrl.TxtVehY.Text = [string][math]::Round([double]$s.Surface, 1)
        $Ctrl.TxtVehTerrainInfo.Text = "X=$x, Z=$z is $kind. Ground height $([math]::Round([double]$s.Ground,1)) m, surface $([math]::Round([double]$s.Surface,1)) m."
    } catch { Write-CrashLog -Context 'Update-VehTerrainInfo' -ErrorObject $_ }
}

function Sync-VehicleMapImage {
    try {
        Sync-SpawnerMapImage
        if ($null -ne $Ctrl.ImgSpawnMap.Source) {
            $Ctrl.ImgVehMap.Source = $Ctrl.ImgSpawnMap.Source
            $Ctrl.TxtVehMapHint.Visibility = 'Collapsed'
        } else {
            $Ctrl.TxtVehMapHint.Text = [string]$Ctrl.TxtSpawnMapHint.Text
            $Ctrl.TxtVehMapHint.Visibility = 'Visible'
        }
    } catch { Write-CrashLog -Context 'Sync-VehicleMapImage' -ErrorObject $_ }
}

function Add-VehHistoryEntry {
    param([string]$Entry)
    $ts = (Get-Date).ToString('HH:mm:ss')
    $Script:VehHistory.Insert(0, "[$ts] $Entry")
    while ($Script:VehHistory.Count -gt 25) { $Script:VehHistory.RemoveAt($Script:VehHistory.Count - 1) }
    $Ctrl.LstVehHistory.ItemsSource = $null
    $Ctrl.LstVehHistory.ItemsSource = @($Script:VehHistory)
}

function Invoke-SpawnVehicle {
    try {
        $sel = $Ctrl.GridVehicles.SelectedItem
        if ($null -eq $sel) { $Ctrl.TxtVehStatus.Text = 'Select a vehicle or animal from the list first.'; return }
        if (-not $Script:RconState.Connected) { $Ctrl.TxtVehStatus.Text = 'WebRCON is not connected. Start the server first.'; return }
        $warn = ''
        $where = ''
        if ($Ctrl.RbVehNearPlayer.IsChecked) {
            $t = $Ctrl.CmbVehTarget.SelectedItem
            if ($null -eq $t -or $t.Mode -ne 'PLAYER') { $Ctrl.TxtVehStatus.Text = 'No online player selected. Pick a player or use the map location.'; return }
            $x = [double]$t.X + 5.0
            $z = [double]$t.Z
            $sample = Get-VehTerrainSample -X $x -Z $z
            $y = Get-VehSpawnY -Sample $sample -Entry $sel -FallbackY ([double]$t.Y)
            if ($null -ne $sample -and [string]$sel.Terrain -eq 'Water' -and -not $sample.InWater) { $warn = " Warning: that spot next to $($t.DisplayName) is land, and $($sel.Name) needs water." }
            if ($null -ne $sample -and [string]$sel.Terrain -eq 'Land' -and $sample.InWater) { $warn = " Note: that spot next to $($t.DisplayName) is water." }
            $where = "near $($t.DisplayName)"
        } else {
            $x = 0.0; $z = 0.0
            if (-not [double]::TryParse($Ctrl.TxtVehX.Text.Trim(), [ref]$x) -or -not [double]::TryParse($Ctrl.TxtVehZ.Text.Trim(), [ref]$z)) { $Ctrl.TxtVehStatus.Text = 'Enter valid X and Z, or click the map.'; return }
            $sample = Get-VehTerrainSample -X $x -Z $z
            $y = Get-VehSpawnY -Sample $sample -Entry $sel -FallbackY 0.0
            if ($null -eq $sample) { $y = 120.0; $warn = ' Terrain height unavailable, spawned from the sky so it falls into place.' }
            elseif ([string]$sel.Terrain -eq 'Water' -and -not $sample.InWater) { $warn = " Warning: that map spot is land, and $($sel.Name) needs water." }
            elseif ([string]$sel.Terrain -eq 'Land' -and $sample.InWater) { $warn = " Note: that map spot is water." }
            $where = 'at map location'
        }
        $posStr = '{0},{1},{2}' -f [math]::Round($x, 1), [math]::Round($y, 1), [math]::Round($z, 1)
        $cmd = 'entity.spawn ' + $sel.Prefab + ' "' + $posStr + '"'
        Send-RconCommand -Command $cmd -FooterLabel "Spawn $($sel.Name)" | Out-Null
        Add-VehHistoryEntry "$($sel.Name) [$($sel.Prefab)] $where ($posStr)"
        $Ctrl.TxtVehStatus.Text = "Sent: $cmd $where.$warn"
    } catch {
        Write-CrashLog -Context 'Invoke-SpawnVehicle' -ErrorObject $_
        try { $Ctrl.TxtVehStatus.Text = "Spawn failed: $($_.Exception.Message)" } catch { }
    }
}

function Set-NoRespawnCooldown {
    param([bool]$Enabled)
    try {
        $Script:Settings.NoRespawnCooldown = $Enabled
        [void](Save-Settings)
        Write-ServerCfg
        $v = if ($Enabled) { '-10000' } else { '0' }
        if ($Script:RconState.Connected) {
            Send-RconCommand -Command "server.respawntimeadditionbag $v" -FooterLabel 'Bag cooldown' | Out-Null
            Send-RconCommand -Command "server.respawntimeadditionbed $v" -FooterLabel 'Bed cooldown' | Out-Null
        }
        if ($Enabled) {
            $Ctrl.TxtRespawnStatus.Text = 'No respawn cooldown is ON: new bag/bed cooldowns are zero. Saved to server.cfg. A cooldown already counting down keeps running until it ends. To clear your own timers now, press F1 in game and type debug.resetsleepingbagtimers.'
        } else {
            $Ctrl.TxtRespawnStatus.Text = 'Normal respawn cooldowns restored. Vanilla reset command: press F1 in game and type debug.resetsleepingbagtimers (resets your own bags and beds).'
        }
        Set-Footer $(if ($Enabled) { 'No respawn cooldown enabled and saved.' } else { 'Respawn cooldown restored to normal and saved.' })
    } catch {
        Write-CrashLog -Context 'Set-NoRespawnCooldown' -ErrorObject $_
    }
}

function Initialize-VehicleTab {
    try {
        $Ctrl.CmbVehCategory.ItemsSource = @('All', 'Vehicle', 'Animal')
        $Ctrl.CmbVehCategory.SelectedIndex = 0
        Filter-VehicleCatalog
        Update-VehicleTargetCombo
        $on = $false
        $prop = $Script:Settings.NoRespawnCooldown
        if ($null -ne $prop) { $on = [bool]$prop }
        $Ctrl.ChkNoRespawnCooldown.IsChecked = $on
        if ($on) { $Ctrl.TxtRespawnStatus.Text = 'No respawn cooldown is ON: new bag/bed cooldowns are zero. Saved to server.cfg. To clear your own timers now, press F1 in game and type debug.resetsleepingbagtimers.' }
    } catch { Write-CrashLog -Context 'Initialize-VehicleTab' -ErrorObject $_ }
}


$Ctrl.TxtVehSearch.Add_TextChanged({ Filter-VehicleCatalog })
$Ctrl.CmbVehCategory.Add_SelectionChanged({ Filter-VehicleCatalog })
$Ctrl.GridVehicles.Add_SelectionChanged({
    try {
        $sel = $Ctrl.GridVehicles.SelectedItem
        if ($null -ne $sel) {
            $need = if ($sel.Terrain -eq 'Water') { 'needs water' } else { 'land' }
            $Ctrl.TxtVehSelected.Text = "$($sel.Name)  [$($sel.Prefab)]  ($need)"
        }
    } catch { Write-CrashLog -Context 'GridVehicles.SelectionChanged' -ErrorObject $_ }
})
$Ctrl.BtnVehSpawn.Add_Click({ Invoke-SpawnVehicle })
$Ctrl.GridVehicles.Add_MouseDoubleClick({ Invoke-SpawnVehicle })
$Ctrl.BtnVehSyncMap.Add_Click({
    try { Sync-SpawnerMapImage -Force; Sync-VehicleMapImage; Request-VehTerrainExport -Force } catch { Write-CrashLog -Context 'BtnVehSyncMap' -ErrorObject $_ }
})
$Ctrl.ImgVehMap.Add_MouseLeftButtonDown({
    param($s, $e)
    try {
        $w = $Ctrl.ImgVehMap.ActualWidth
        $h = $Ctrl.ImgVehMap.ActualHeight
        if ($w -le 1 -or $h -le 1) { return }
        $pt = $e.GetPosition($Ctrl.ImgVehMap)
        $ws = [double]$Script:Settings.WorldSize
        if ($ws -lt 1000) { $ws = 3000.0 }
        if ([string]$Script:SpawnMapInfo.Source -eq 'rendermap' -and [int]$Script:SpawnMapInfo.PixelWidth -gt 0) {
            $pxImg = ($pt.X / $w) * [double]$Script:SpawnMapInfo.PixelWidth
            $pyImg = ($pt.Y / $h) * [double]$Script:SpawnMapInfo.PixelHeight
            $wx = [math]::Round($pxImg - ([double]$Script:SpawnMapInfo.PixelWidth / 2.0), 1)
            $wz = [math]::Round(([double]$Script:SpawnMapInfo.PixelHeight / 2.0) - $pyImg, 1)
        } else {
            $wx = [math]::Round((($pt.X / $w) - 0.5) * $ws, 1)
            $wz = [math]::Round((0.5 - ($pt.Y / $h)) * $ws, 1)
        }
        $Ctrl.TxtVehX.Text = [string]$wx
        $Ctrl.TxtVehZ.Text = [string]$wz
        [System.Windows.Controls.Canvas]::SetLeft($Ctrl.PinVehMap, $pt.X - 6)
        [System.Windows.Controls.Canvas]::SetTop($Ctrl.PinVehMap, $pt.Y - 6)
        $Ctrl.PinVehMap.Visibility = 'Visible'
        $Ctrl.RbVehMap.IsChecked = $true
        Update-VehTerrainInfo
        $Ctrl.TxtVehStatus.Text = "Map target set to X=$wx, Z=$wz. " + [string]$Ctrl.TxtVehTerrainInfo.Text
    } catch { Write-CrashLog -Context 'ImgVehMap.Click' -ErrorObject $_ }
})
$Ctrl.TxtVehX.Add_LostFocus({ Update-VehTerrainInfo })
$Ctrl.TxtVehZ.Add_LostFocus({ Update-VehTerrainInfo })
$Ctrl.ChkNoRespawnCooldown.Add_Click({
    try { Set-NoRespawnCooldown -Enabled ([bool]$Ctrl.ChkNoRespawnCooldown.IsChecked) } catch { Write-CrashLog -Context 'ChkNoRespawnCooldown' -ErrorObject $_ }
})
$Ctrl.BtnResetRespawnTimers.Add_Click({
    try {
        $msg = 'Vanilla Rust has no RCON command that clears bed or sleeping bag timers. debug.resetsleepingbagtimers only resets the bags of the player who types it, so it fails from the manager. In game, press F1 and type: debug.resetsleepingbagtimers'
        $Ctrl.TxtRespawnStatus.Text = $msg
        Set-Footer $msg
    } catch { Write-CrashLog -Context 'BtnResetRespawnTimers' -ErrorObject $_ }
})

Initialize-VehicleTab


if ($HeadlessTest) {
        $catCount = if ($null -ne $Ctrl.GridSpawnItems.ItemsSource) { @($Ctrl.GridSpawnItems.ItemsSource).Count } else { 0 }
    Write-Output "HEADLESS_WPF_OK: Loaded $($controlNames.Count) controls, Framework=$(Get-DetectedFramework -ServerDir (Resolve-ManagerPath $Script:Settings.ServerDir)), CatalogRows=$catCount, CatalogTotal=$(@($Script:SpawnCatalog).Count)"
    $Window.Close()
    exit 0
}

$Window.Add_Closing({
    $Script:LogTimer.Stop()
    $Script:StatusTimer.Stop()
    $Script:MapDebounceTimer.Stop()
    Dispose-ActiveMapWorker
    if ($null -ne $Script:MapPreviewPopout) {
        try { $Script:MapPreviewPopout.Close() } catch { }
    }
    $Script:RconState.StopRequested = $true
    if ($null -ne $Script:RconPowerShell) {
        try { $Script:RconPowerShell.Stop() } catch { }
        try { $Script:RconPowerShell.Dispose() } catch { }
    }
    if ($null -ne $Script:RconRunspace) {
        try { $Script:RconRunspace.Close() } catch { }
        try { $Script:RconRunspace.Dispose() } catch { }
    }
})

$Window.Dispatcher.add_UnhandledException({
    param($sender, $e)
    Write-CrashLog -Context 'WPF.DispatcherUnhandledException' -ErrorObject $e.Exception
    try { Set-Footer "Recovered from UI error (logged to manager-crash.log): $($e.Exception.Message)" } catch { }
    $e.Handled = $true
})

Start-WebRconWorker
$Script:LogTimer.Start()
$Script:StatusTimer.Start()
Start-MapPreviewLoad

try {
    [void]$Window.ShowDialog()
} catch {
    Write-CrashLog -Context 'Window.ShowDialog' -ErrorObject $_
    throw
}
