#requires -Version 5.1
<#
  今日任务 —— 桌面悬浮小部件
  · 双击任务文字可直接编辑，右侧 × 删除
  · 右键窗口 -> 更多操作（置顶 / 每日自动重置 / 打开数据文件 / 清空已完成 / 退出）
  · 数据保存在 data\tasks.json，窗口位置也会记住
#>

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# 让窗口按真实像素渲染（高分屏下文字才清晰）
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class DpiHelper {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
}
'@
    [void][DpiHelper]::SetProcessDpiAwarenessContext([IntPtr](-4))
} catch { }

# 前台窗口采样：拿当前在用哪个程序、有没有在挂机
try {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public class UsageHelper {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool QueryFullProcessImageName(IntPtr h, uint flags, StringBuilder exeName, ref uint size);

    [StructLayout(LayoutKind.Sequential)]
    struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

    static readonly Dictionary<string, string> nameCache = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
    static readonly Dictionary<uint, string> pidCache = new Dictionary<uint, string>();

    public static uint IdleSeconds() {
        LASTINPUTINFO li = new LASTINPUTINFO();
        li.cbSize = (uint)Marshal.SizeOf(li);
        if (!GetLastInputInfo(ref li)) return 0;
        uint now = (uint)Environment.TickCount;
        return (now - li.dwTime) / 1000;
    }

    public static string CurrentApp() {
        try {
            IntPtr h = GetForegroundWindow();
            if (h == IntPtr.Zero) return null;
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            if (pid == 0) return null;

            if (pidCache.Count > 800) pidCache.Clear();

            string cached;
            if (!pidCache.TryGetValue(pid, out cached)) {
                cached = Describe(pid);
                pidCache[pid] = cached;
            }
            if (string.IsNullOrEmpty(cached)) return null;
            return pid + "|" + cached;
        } catch { return null; }
    }

    static string Describe(uint pid) {
        IntPtr h = OpenProcess(0x1000, false, pid); // PROCESS_QUERY_LIMITED_INFORMATION
        if (h == IntPtr.Zero) return "系统进程|";
        try {
            var sb = new StringBuilder(1024);
            uint size = 1024;
            if (!QueryFullProcessImageName(h, 0, sb, ref size)) return "系统进程|";
            string path = sb.ToString();
            return Friendly(path) + "|" + path;
        } finally { CloseHandle(h); }
    }

    static string Friendly(string path) {
        string cached;
        if (nameCache.TryGetValue(path, out cached)) return cached;

        string name = null;
        try {
            var vi = FileVersionInfo.GetVersionInfo(path);
            if (!string.IsNullOrWhiteSpace(vi.FileDescription)) name = vi.FileDescription.Trim();
        } catch { }

        if (string.IsNullOrEmpty(name) || name.Length > 40) {
            name = System.IO.Path.GetFileNameWithoutExtension(path);
        }
        nameCache[path] = name;
        return name;
    }
}
'@
} catch { }

# ---------------------------------------------------------------- 基础路径 & 单实例
$AppDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$DataDir = Join-Path $AppDir 'data'
$DataFile = Join-Path $DataDir 'tasks.json'

$mutex = New-Object System.Threading.Mutex($false, 'Local\TodayTasksWidget')
if (-not $mutex.WaitOne(0)) {
    # 已经有一个实例在跑：把它叫出来，而不是默默退出
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class ExistingWin {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    public static void Wake(string title) {
        IntPtr h = FindWindow(null, title);
        if (h != IntPtr.Zero) { ShowWindow(h, 5); SetForegroundWindow(h); }
    }
}
'@
        [ExistingWin]::Wake('今日任务')
        Start-Sleep -Milliseconds 400
    } catch { }
    exit
}

function Brush([string]$hex) {
    $c = [Windows.Media.ColorConverter]::ConvertFromString($hex)
    $b = New-Object Windows.Media.SolidColorBrush
    $b.Color = $c
    return $b
}

# ---------------------------------------------------------------- 状态
$script:State = @{
    resetDate = (Get-Date).ToString('yyyy-MM-dd')
    autoReset = $true
    pinned    = $true
    left      = $null
    top       = $null
    bg        = ''
    bgOpacity = 0.7
    quoteDate = ''
    quoteIdx  = -1
    view      = 'tasks'
    remindMinutes = 90
    usageCollapsed = $false
    tasks     = New-Object System.Collections.ArrayList
}

if (Test-Path -LiteralPath $DataFile) {
    try {
        $j = Get-Content -LiteralPath $DataFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j) {
            if ($j.PSObject.Properties.Name -contains 'resetDate' -and $j.resetDate) { $State.resetDate = [string]$j.resetDate }
            if ($j.PSObject.Properties.Name -contains 'autoReset') { $State.autoReset = [bool]$j.autoReset }
            if ($j.PSObject.Properties.Name -contains 'pinned')   { $State.pinned    = [bool]$j.pinned }
            if ($j.PSObject.Properties.Name -contains 'bg')       { $State.bg        = [string]$j.bg }
            if ($j.PSObject.Properties.Name -contains 'bgOpacity' -and $j.bgOpacity) { $State.bgOpacity = [double]$j.bgOpacity }
            if ($j.PSObject.Properties.Name -contains 'quoteDate') { $State.quoteDate = [string]$j.quoteDate }
            if ($j.PSObject.Properties.Name -contains 'quoteIdx')  { $State.quoteIdx  = [int]$j.quoteIdx }
            if ($j.PSObject.Properties.Name -contains 'view')      { $State.view      = [string]$j.view }
            if ($j.PSObject.Properties.Name -contains 'remindMinutes' -and $null -ne $j.remindMinutes) { $State.remindMinutes = [double]$j.remindMinutes }
            if ($j.PSObject.Properties.Name -contains 'usageCollapsed') { $State.usageCollapsed = [bool]$j.usageCollapsed }
            if ($j.PSObject.Properties.Name -contains 'left')     { $State.left      = $j.left }
            if ($j.PSObject.Properties.Name -contains 'top')      { $State.top       = $j.top }
            foreach ($t in @($j.tasks)) {
                if (-not $t) { continue }
                [void]$State.tasks.Add(@{ text = [string]$t.text; done = [bool]$t.done })
            }
        }
    } catch {
        # 数据文件损坏时不阻塞启动
    }
}

function Save-State {
    try {
        if (-not (Test-Path -LiteralPath $DataDir)) {
            New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
        }
        $saveLeft = $State.left
        $saveTop = $State.top
        if ($win) {
            $saveLeft = [math]::Round($win.Left, 0)
            $saveTop = [math]::Round($win.Top, 0)
        }
        $obj = [ordered]@{
            resetDate = $State.resetDate
            autoReset = $State.autoReset
            pinned    = $State.pinned
            left      = $saveLeft
            top       = $saveTop
            bg        = $State.bg
            bgOpacity = $State.bgOpacity
            quoteDate = $State.quoteDate
            quoteIdx  = $State.quoteIdx
            view      = $State.view
            remindMinutes = $State.remindMinutes
            usageCollapsed = $State.usageCollapsed
            tasks     = @($State.tasks | ForEach-Object { [ordered]@{ text = $_.text; done = [bool]$_.done } })
        }
        $obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $DataFile -Encoding UTF8
    } catch {
        # 保存失败不弹窗打断使用
    }
}

# ---------------------------------------------------------------- 用时统计
$UsageFile = Join-Path $DataDir 'usage.json'
$script:Usage = @{ days = @{}; paths = @{} }   # days: 日期 -> @{apps; hours}；paths: 程序名 -> exe 路径
$script:UsageDirty = $false
$script:lastTick = Get-Date
$script:tickCount = 0
$script:focusApp = ''
$script:focusSince = Get-Date
$script:remindedFor = ''

function Today-Key { return (Get-Date).ToString('yyyy-MM-dd') }

function New-DayLog {
    return @{ apps = @{}; hours = (New-Object 'double[]' 24) }
}

function Get-DayLog([string]$key) {
    if (-not $script:Usage.days.ContainsKey($key)) {
        $script:Usage.days[$key] = New-DayLog
    }
    return $script:Usage.days[$key]
}

if (Test-Path -LiteralPath $UsageFile) {
    try {
        $u = Get-Content -LiteralPath $UsageFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($u) {
            if (($u.PSObject.Properties.Name -contains 'paths') -and $u.paths) {
                foreach ($pp in $u.paths.PSObject.Properties) { $script:Usage.paths[$pp.Name] = [string]$pp.Value }
            }
            if (($u.PSObject.Properties.Name -contains 'days') -and $u.days) {
                foreach ($p in $u.days.PSObject.Properties) {
                    $d = New-DayLog
                    if ($p.Value.apps) {
                        foreach ($a in $p.Value.apps.PSObject.Properties) {
                            $d.apps[$a.Name] = [double]$a.Value
                        }
                    }
                    if ($p.Value.hours) {
                        $i = 0
                        foreach ($v in @($p.Value.hours)) {
                            if ($i -lt 24) { $d.hours[$i] = [double]$v }
                            $i++
                        }
                    }
                    $script:Usage.days[$p.Name] = $d
                }
            } elseif (($u.PSObject.Properties.Name -contains 'date') -and $u.date) {
                # 兼容最早的单日格式
                $d = New-DayLog
                if ($u.apps) {
                    foreach ($a in $u.apps.PSObject.Properties) { $d.apps[$a.Name] = [double]$a.Value }
                }
                $script:Usage.days[[string]$u.date] = $d
            }
        }
    } catch { }
}

function Save-Usage {
    try {
        if (-not (Test-Path -LiteralPath $DataDir)) {
            New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
        }
        $keys = @($script:Usage.days.Keys | Sort-Object)
        if ($keys.Count -gt 7) { $keys = $keys[($keys.Count - 7)..($keys.Count - 1)] }

        $out = [ordered]@{}
        foreach ($k in $keys) {
            $d = $script:Usage.days[$k]
            $out[$k] = [ordered]@{ apps = $d.apps; hours = @($d.hours) }
        }
        [ordered]@{ days = $out; paths = $script:Usage.paths } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $UsageFile -Encoding UTF8

        foreach ($k in @($script:Usage.days.Keys)) {
            if ($keys -notcontains $k) { $script:Usage.days.Remove($k) }
        }
        $script:UsageDirty = $false
    } catch { }
}

# ---------------------------------------------------------------- 界面
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="今日任务"
        Width="312"
        SizeToContent="Height"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        ShowInTaskbar="False"
        ShowActivated="False"
        ResizeMode="NoResize"
        FontFamily="Microsoft YaHei UI"
        UseLayoutRounding="True"
        SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Display">
  <Window.Resources>
    <LinearGradientBrush x:Key="CardBg" StartPoint="0,0" EndPoint="0.75,1">
      <GradientStop Color="#F22B3350" Offset="0"/>
      <GradientStop Color="#F2181E2E" Offset="0.52"/>
      <GradientStop Color="#F20C0F17" Offset="1"/>
    </LinearGradientBrush>

    <Style x:Key="TaskCheck" TargetType="CheckBox">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <Border x:Name="box" Width="18" Height="18" CornerRadius="6"
                    BorderThickness="1.3" BorderBrush="#4DFFFFFF" Background="#0DFFFFFF">
              <TextBlock x:Name="tick" Text="&#x2713;" FontSize="11" FontWeight="Bold"
                         Foreground="#FFFFFFFF" Visibility="Collapsed"
                         HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-1,0,0"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="box" Property="BorderBrush" Value="#9C8FB6FF"/>
                <Setter TargetName="box" Property="Background" Value="#1AFFFFFF"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="box" Property="Background" Value="#FF5B8DEF"/>
                <Setter TargetName="box" Property="BorderBrush" Value="#FF7BA6FF"/>
                <Setter TargetName="tick" Property="Visibility" Value="Visible"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="IconButton" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Foreground" Value="#7093A2BB"/>
      <Setter Property="FontSize" Value="11.5"/>
      <Setter Property="Width" Value="24"/>
      <Setter Property="Height" Value="24"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="Transparent" CornerRadius="7">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="#1CFFFFFF"/>
                <Setter Property="Foreground" Value="#FFF2F5FA"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Border x:Name="RootBorder" CornerRadius="16" Background="{StaticResource CardBg}"
          BorderBrush="#24FFFFFF" BorderThickness="1">
    <Border.Effect>
      <DropShadowEffect BlurRadius="26" ShadowDepth="4" Direction="270" Opacity="0.45" Color="#FF000000"/>
    </Border.Effect>
    <Border.RenderTransform>
      <TranslateTransform x:Name="PopTransform" Y="7"/>
    </Border.RenderTransform>
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <!-- 背景水印（校徽），靠右放置，让左侧文字区保持干净 -->
      <Border x:Name="BgLayer" Grid.Row="0" Grid.RowSpan="7" CornerRadius="16"
              Opacity="0.7" IsHitTestVisible="False" Visibility="Collapsed">
        <Border.Background>
          <ImageBrush x:Name="BgBrush" Stretch="Uniform" AlignmentX="Right" AlignmentY="Bottom"
                      Viewport="0.5,0.34,0.5,0.66" ViewportUnits="RelativeToBoundingBox"/>
        </Border.Background>
        <Border.Effect>
          <BlurEffect Radius="1.2"/>
        </Border.Effect>
      </Border>

      <!-- 上下渐变遮罩：护住标题栏和页脚的可读性 -->
      <Border Grid.Row="0" Grid.RowSpan="7" CornerRadius="16" IsHitTestVisible="False">
        <Border.Background>
          <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
            <GradientStop Color="#D9141823" Offset="0"/>
            <GradientStop Color="#66141823" Offset="0.16"/>
            <GradientStop Color="#00141823" Offset="0.4"/>
            <GradientStop Color="#3310131C" Offset="0.72"/>
            <GradientStop Color="#B310131C" Offset="1"/>
          </LinearGradientBrush>
        </Border.Background>
      </Border>

      <!-- 顶部一丝高光 -->
      <Border Grid.Row="0" Grid.RowSpan="7" Height="1" VerticalAlignment="Top" Margin="20,0,20,0"
              IsHitTestVisible="False">
        <Border.Background>
          <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
            <GradientStop Color="#00FFFFFF" Offset="0"/>
            <GradientStop Color="#42FFFFFF" Offset="0.42"/>
            <GradientStop Color="#00FFFFFF" Offset="1"/>
          </LinearGradientBrush>
        </Border.Background>
      </Border>

      <!-- 标题栏（可拖动） -->
      <Grid x:Name="Header" Grid.Row="0" Background="Transparent" Margin="16,13,10,7">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <TextBlock Text="今日任务" FontSize="13" FontWeight="SemiBold" Foreground="#FFF4F7FD" VerticalAlignment="Center"/>
        <Border x:Name="CountBadge" Grid.Column="1" VerticalAlignment="Center" Margin="7,0,0,1" CornerRadius="6"
                Padding="6,1,6,2" Background="#307BA6FF">
          <TextBlock x:Name="CountText" Text="0" FontSize="9.5" FontWeight="SemiBold" Foreground="#FFBBD2FF"/>
        </Border>
        <TextBlock x:Name="DateText" Grid.Column="2" VerticalAlignment="Center" HorizontalAlignment="Right"
                   FontSize="10" Foreground="#78A0AEC4" Margin="0,1,9,0"/>
        <StackPanel Grid.Column="3" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="PinButton" Style="{StaticResource IconButton}" Content="&#x25B2;" ToolTip="置顶开关"/>
          <Button x:Name="MenuButton" Style="{StaticResource IconButton}" Content="&#x22EF;" FontSize="15" ToolTip="更多操作"/>
          <Button x:Name="CloseButton" Style="{StaticResource IconButton}" Content="&#x2715;" FontSize="10" ToolTip="隐藏到托盘"/>
        </StackPanel>
      </Grid>

      <!-- 考试倒计时 -->
      <StackPanel x:Name="ExamBar" Grid.Row="1" Orientation="Horizontal" Margin="14,0,14,7" Visibility="Collapsed"/>

      <!-- 久坐提醒 -->
      <Border x:Name="RemindBar" Grid.Row="2" Margin="13,0,13,6" CornerRadius="9"
              Background="#33C08A4E" BorderBrush="#40C08A4E" BorderThickness="1" Visibility="Collapsed">
        <Grid Margin="9,6,8,6">
          <TextBlock x:Name="RemindText" FontSize="10.5" Foreground="#FFF2C68F" TextWrapping="Wrap" Margin="0,0,14,0"/>
          <Border x:Name="RemindClose" Width="22" Height="20" Background="#00FFFFFF" CornerRadius="5"
                  HorizontalAlignment="Right" VerticalAlignment="Top" Cursor="Hand" ToolTip="知道了">
            <TextBlock Text="&#x2715;" FontSize="9" Foreground="#CCF2C68F"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
        </Grid>
      </Border>

      <!-- 输入框 -->
      <Border x:Name="AddBorder" Grid.Row="3" CornerRadius="10" Background="#0CFFFFFF"
              BorderBrush="#1CFFFFFF" BorderThickness="1" Margin="13,2,13,9">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <TextBlock Text="+" FontSize="13" Foreground="#5C7E8CA6" VerticalAlignment="Center" Margin="10,0,0,1"/>
          <Grid Grid.Column="1" Margin="8,0,9,0">
            <TextBox x:Name="AddBox" Background="Transparent" BorderThickness="0" Foreground="#FFEDF1F8"
                     CaretBrush="#FF8FB6FF" SelectionBrush="#665B8DEF" FontSize="12.5"
                     Padding="0,7,0,7" VerticalContentAlignment="Center" MaxLength="200"/>
            <TextBlock x:Name="AddHint" Text="写一件今天要做的事，回车添加" Foreground="#4D93A2BB" FontSize="12"
                       VerticalAlignment="Center" IsHitTestVisible="False"/>
          </Grid>
        </Grid>
      </Border>

      <!-- 任务列表 -->
      <ScrollViewer x:Name="ListScroll" Grid.Row="4" VerticalScrollBarVisibility="Hidden"
                    MaxHeight="430" Margin="8,0,8,0" Focusable="False">
        <StackPanel>
          <StackPanel x:Name="TaskList" Margin="0,0,0,4"/>

          <!-- 今日用时 -->
          <Border Height="1" Background="#12FFFFFF" Margin="8,2,8,0"/>
          <Grid x:Name="UsageHeader" Margin="9,8,9,6" Cursor="Hand" Background="#00FFFFFF" ToolTip="点击收起 / 展开">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <TextBlock Text="今日用时" FontSize="13" FontWeight="SemiBold" Foreground="#FFF4F7FD"/>
              <TextBlock x:Name="UsageChevron" Text="&#x25BE;" FontSize="9" Foreground="#7E93A2BB"
                         Margin="6,2,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <TextBlock x:Name="UsageTotal" Text="" FontSize="10.5" Foreground="#8FA0B8"
                       Background="#00FFFFFF" Padding="4,2,0,2"
                       HorizontalAlignment="Right" VerticalAlignment="Center"/>
          </Grid>
          <StackPanel x:Name="UsageList" Margin="0,0,0,2"/>
        </StackPanel>
      </ScrollViewer>

      <!-- 每日一句 -->
      <Border x:Name="QuoteRow" Grid.Row="5" Margin="15,4,15,2" Visibility="Collapsed"
              Cursor="Hand" ToolTip="点击换一句" Background="Transparent">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Border Width="2" CornerRadius="1" Margin="0,1,9,1">
            <Border.Background>
              <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                <GradientStop Color="#CC7BA6FF" Offset="0"/>
                <GradientStop Color="#267BA6FF" Offset="1"/>
              </LinearGradientBrush>
            </Border.Background>
          </Border>
          <StackPanel Grid.Column="1">
            <TextBlock x:Name="QuoteText" FontFamily="KaiTi, 楷体, Microsoft YaHei UI" FontSize="11.5"
                       Foreground="#BB94A8C0" TextWrapping="Wrap"
                       LineHeight="18" LineStackingStrategy="BlockLineHeight"><Run x:Name="QuoteRun"/><LineBreak/><Run x:Name="AuthorRun" FontSize="9.5" Foreground="#8F94A8C0"/></TextBlock>
          </StackPanel>
        </Grid>
      </Border>

      <!-- 底部：进度条 + 状态 -->
      <Border Grid.Row="6" BorderThickness="0,1,0,0" BorderBrush="#12FFFFFF" Padding="15,9,15,11">
        <StackPanel>
          <Border x:Name="ProgressHost" Height="2" Margin="0,0,0,8" CornerRadius="1" Background="#16FFFFFF">
            <Grid x:Name="ProgressBar">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="1*"/>
                <ColumnDefinition Width="3*"/>
              </Grid.ColumnDefinitions>
              <Border x:Name="ProgressFill" Grid.Column="0" CornerRadius="1" Visibility="Collapsed">
                <Border.Background>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                    <GradientStop Color="#FF6E9BF7" Offset="0"/>
                    <GradientStop Color="#FFBDD2FF" Offset="1"/>
                  </LinearGradientBrush>
                </Border.Background>
              </Border>
            </Grid>
          </Border>
          <TextBlock x:Name="FooterText" Text="" FontSize="10" Foreground="#6B93A2BB"/>
        </StackPanel>
      </Border>
    </Grid>
  </Border>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$win = [Windows.Markup.XamlReader]::Load($reader)

$RootBorder = $win.FindName('RootBorder')
$Header     = $win.FindName('Header')
$CountText  = $win.FindName('CountText')
$DateText   = $win.FindName('DateText')
$PinButton  = $win.FindName('PinButton')
$MenuButton = $win.FindName('MenuButton')
$CloseBtn   = $win.FindName('CloseButton')
$AddBox     = $win.FindName('AddBox')
$AddHint    = $win.FindName('AddHint')
$TaskList   = $win.FindName('TaskList')
$ListScroll = $win.FindName('ListScroll')
$FooterText = $win.FindName('FooterText')
$BgLayer    = $win.FindName('BgLayer')
$BgBrush    = $win.FindName('BgBrush')
$AddBorder  = $win.FindName('AddBorder')
$ProgressBar  = $win.FindName('ProgressBar')
$ProgressFill = $win.FindName('ProgressFill')
$PopTransform = $win.FindName('PopTransform')
$QuoteRow      = $win.FindName('QuoteRow')
$QuoteText     = $win.FindName('QuoteText')
$QuoteRun      = $win.FindName('QuoteRun')
$AuthorRun     = $win.FindName('AuthorRun')
$UsageList     = $win.FindName('UsageList')
$UsageTotal    = $win.FindName('UsageTotal')
$UsageHeader   = $win.FindName('UsageHeader')
$UsageChevron  = $win.FindName('UsageChevron')
$ExamBar       = $win.FindName('ExamBar')
$RemindBar     = $win.FindName('RemindBar')
$RemindText    = $win.FindName('RemindText')
$RemindClose   = $win.FindName('RemindClose')

$CountBadge    = $win.FindName('CountBadge')
$ProgressHost  = $win.FindName('ProgressHost')

# 行 hover 用的画刷
$script:rowTint  = Brush '#00FFFFFF'
$script:rowHover = Brush '#12FFFFFF'

# 任务文字投影：压在校徽上也能看清
$script:textShadow = New-Object Windows.Media.Effects.DropShadowEffect
$script:textShadow.BlurRadius = 5
$script:textShadow.ShadowDepth = 0
$script:textShadow.Direction = 270
$script:textShadow.Opacity = 0.9
$script:textShadow.Color = [Windows.Media.Color]::FromArgb(255, 0, 0, 0)
$script:textShadow.Freeze()

# 背景图（校徽等）：存路径，找不到就留空
function Apply-Background([string]$path) {    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) {
        $BgBrush.ImageSource = $null
        $BgLayer.Visibility = 'Collapsed'
        return
    }
    try {
        $bi = New-Object Windows.Media.Imaging.BitmapImage
        $bi.BeginInit()
        $bi.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bi.UriSource = New-Object System.Uri($path)
        $bi.EndInit()
        $bi.Freeze()
        $BgBrush.ImageSource = $bi
        $BgLayer.Visibility = 'Visible'
    } catch {
        $BgBrush.ImageSource = $null
        $BgLayer.Visibility = 'Collapsed'
    }
}

# 背景浓淡档位
$script:bgOpacityStops = @(0.35, 0.55, 0.7)
function Opacity-Label([double]$v) {
    if ($v -lt 0.42) { return '淡' }
    if ($v -lt 0.68) { return '中' }
    return '浓'
}

function Remind-Label([double]$v) {
    if ($v -le 0) { return '关' }
    return ([string][int]$v) + ' 分钟'
}

# 每日一句：从 quotes.json 读取，按日期固定一句，点一下换下一句
$script:Quotes = @()
$QuoteFile = Join-Path $AppDir 'quotes.json'
if (Test-Path -LiteralPath $QuoteFile) {
    try {
        $raw = Get-Content -LiteralPath $QuoteFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:Quotes = @($raw | Where-Object { $_.text })
    } catch { }
}

function Show-Quote {
    if ($script:Quotes.Count -eq 0) {
        $QuoteRow.Visibility = 'Collapsed'
        return
    }
    $today = (Get-Date).ToString('yyyy-MM-dd')
    if ($State.quoteDate -ne $today -or $State.quoteIdx -lt 0 -or $State.quoteIdx -ge $script:Quotes.Count) {
        $days = [int]((Get-Date).Date - [datetime]'2020-01-01').TotalDays
        $State.quoteIdx = (($days % $script:Quotes.Count) + $script:Quotes.Count) % $script:Quotes.Count
        $State.quoteDate = $today
        Save-State
    }
    $q = $script:Quotes[$State.quoteIdx]
    $QuoteRun.Text = [string]$q.text
    $AuthorRun.Text = '　—— ' + [string]$q.author
    $QuoteRow.Visibility = 'Visible'
}

# 复习计划：plan.json 里按日期列好当天要做的事，启动/跨天时自动补进清单
$script:Plan = @{}
$PlanFile = Join-Path $AppDir 'plan.json'
if (Test-Path -LiteralPath $PlanFile) {
    try {
        $pl = Get-Content -LiteralPath $PlanFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($pl) {
            foreach ($prop in $pl.PSObject.Properties) {
                $script:Plan[[string]$prop.Name] = @($prop.Value)
            }
        }
    } catch { }
}

function Import-TodayPlan {
    $today = (Get-Date).ToString('yyyy-MM-dd')
    if (-not $script:Plan.ContainsKey($today)) { return }
    $existing = @{}
    foreach ($t in $State.tasks) { $existing[[string]$t.text] = $true }

    $added = $false
    foreach ($item in $script:Plan[$today]) {
        $text = ([string]$item).Trim()
        if (-not $text) { continue }
        if ($existing.ContainsKey($text)) { continue }
        [void]$State.tasks.Add(@{ text = $text; done = $false })
        $existing[$text] = $true
        $added = $true
    }
    if ($added) {
        Save-State
        Render-Tasks
    }
}

# 考试倒计时：exams.json 里写 [{ "name": "线代期中", "date": "2026-11-26" }]
$script:Exams = @()
$ExamFile = Join-Path $AppDir 'exams.json'
if (Test-Path -LiteralPath $ExamFile) {
    try {
        $ex = Get-Content -LiteralPath $ExamFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:Exams = @($ex | Where-Object { $_.name -and $_.date })
    } catch { }
}

function Render-Exams {
    $ExamBar.Children.Clear()
    $today = (Get-Date).Date
    $shown = 0
    foreach ($e in @($script:Exams | Sort-Object { [datetime]$_.date })) {
        try { $d = ([datetime]$e.date).Date } catch { continue }
        if ($d -lt $today) { continue }
        if ($shown -ge 3) { break }

        $days = [int](($d - $today).TotalDays)

        $chip = New-Object Windows.Controls.Border
        $chip.CornerRadius = [Windows.CornerRadius]::new(6)
        $chip.Padding = [Windows.Thickness]::new(8, 2, 8, 3)
        $chip.Margin = [Windows.Thickness]::new(0, 0, 6, 0)
        if ($days -le 2) { $chip.Background = Brush '#4DFF8A8A' }
        elseif ($days -le 5) { $chip.Background = Brush '#33E0A458' }
        else { $chip.Background = Brush '#1F7BA6FF' }

        $tb = New-Object Windows.Controls.TextBlock
        $tb.FontSize = 10
        if ($days -eq 0) { $tb.Text = [string]$e.name + ' · 今天' }
        elseif ($days -eq 1) { $tb.Text = [string]$e.name + ' · 明天' }
        else { $tb.Text = [string]$e.name + ' ' + $days + ' 天' }
        if ($days -le 2) { $tb.Foreground = Brush '#FFFFB4B4' }
        elseif ($days -le 5) { $tb.Foreground = Brush '#FFF0C08A' }
        else { $tb.Foreground = Brush '#FFA9C4FF' }

        $chip.Child = $tb
        [void]$ExamBar.Children.Add($chip)
        $shown++
    }
    if ($shown -gt 0) { $ExamBar.Visibility = 'Visible' } else { $ExamBar.Visibility = 'Collapsed' }
}

# ---------------------------------------------------------------- 逻辑
function Render-Tasks {
    $TaskList.Children.Clear()

    if ($State.tasks.Count -eq 0) {
        $empty = New-Object Windows.Controls.StackPanel
        $empty.Margin = '0,12,0,16'
        $e1 = New-Object Windows.Controls.TextBlock
        $e1.Text = '今天还没有任务'
        $e1.FontSize = 11.5
        $e1.Foreground = Brush '#78A0AEC4'
        $e1.HorizontalAlignment = 'Center'
        [void]$empty.Children.Add($e1)
        $e2 = New-Object Windows.Controls.TextBlock
        $e2.Text = '在上面输入后按回车'
        $e2.FontSize = 10
        $e2.Foreground = Brush '#4D93A2BB'
        $e2.HorizontalAlignment = 'Center'
        $e2.Margin = '0,4,0,0'
        [void]$empty.Children.Add($e2)
        [void]$TaskList.Children.Add($empty)
    }

    foreach ($t in $State.tasks) {
        # 行容器：带圆角的 Border，才有 hover 高亮
        $rowBox = New-Object Windows.Controls.Border
        $rowBox.CornerRadius = [Windows.CornerRadius]::new(8)
        $rowBox.Background = $script:rowTint
        $rowBox.Padding = [Windows.Thickness]::new(8, 4, 2, 4)
        $rowBox.Margin = [Windows.Thickness]::new(0, 1, 0, 1)

        $row = New-Object Windows.Controls.Grid
        foreach ($kind in @('Auto', 'Star', 'Auto')) {
            $cd = New-Object Windows.Controls.ColumnDefinition
            if ($kind -eq 'Auto') { $cd.Width = [Windows.GridLength]::Auto }
            else { $cd.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star) }
            [void]$row.ColumnDefinitions.Add($cd)
        }

        $cb = New-Object Windows.Controls.CheckBox
        $cb.Style = $win.FindResource('TaskCheck')
        $cb.IsChecked = [bool]$t.done
        $cb.Tag = $t
        $cb.Margin = '0,0,10,0'
        $cb.VerticalAlignment = 'Center'
        $cb.ToolTip = '标记完成'
        $cb.Add_Click({
            param($s, $e)
            $s.Tag.done = [bool]$s.IsChecked
            Save-State
            Render-Tasks
        })

        $txt = New-Object Windows.Controls.TextBlock
        $txt.Text = [string]$t.text
        $txt.FontSize = 12.5
        $txt.TextWrapping = 'Wrap'
        $txt.VerticalAlignment = 'Center'
        $txt.Margin = '0,2,4,2'
        $txt.Cursor = 'Hand'
        $txt.Tag = $t
        $txt.ToolTip = '双击编辑'
        $txt.Effect = $script:textShadow
        if ($t.done) {
            $txt.TextDecorations = [Windows.TextDecorations]::Strikethrough
            $txt.Foreground = Brush '#5A8FA0B8'
        } else {
            $txt.Foreground = Brush '#FFE9EDF6'
        }
        $txt.Add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2) {
                $e.Handled = $true
                Begin-Edit $s
            }
        })

        $del = New-Object Windows.Controls.TextBlock
        $del.Text = [char]0x00D7
        $del.FontSize = 13
        $del.Foreground = Brush '#FF8FA0B8'
        $del.VerticalAlignment = 'Center'
        $del.Margin = '4,0,0,0'
        $del.Padding = [Windows.Thickness]::new(7, 1, 7, 2)
        $del.Background = Brush '#00FFFFFF'
        $del.Cursor = 'Hand'
        $del.Tag = $t
        $del.ToolTip = '删除'
        $del.Opacity = 0
        $del.Add_MouseEnter({ param($s, $e) $s.Foreground = Brush '#FFFF8A8A' })
        $del.Add_MouseLeave({ param($s, $e) $s.Foreground = Brush '#FF8FA0B8' })
        $del.Add_MouseLeftButtonUp({
            param($s, $e)
            $e.Handled = $true
            [void]$State.tasks.Remove($s.Tag)
            Save-State
            Render-Tasks
        })

        [void]$row.Children.Add($cb)
        [void]$row.Children.Add($txt)
        [Windows.Controls.Grid]::SetColumn($txt, 1)
        [void]$row.Children.Add($del)
        [Windows.Controls.Grid]::SetColumn($del, 2)

        $rowBox.Child = $row
        $rowBox.Tag = @{ del = $del }
        $rowBox.Add_MouseEnter({
            param($s, $e)
            $s.Background = $script:rowHover
            $s.Tag.del.Opacity = 0.6
        })
        $rowBox.Add_MouseLeave({
            param($s, $e)
            $s.Background = $script:rowTint
            $s.Tag.del.Opacity = 0
        })

        [void]$TaskList.Children.Add($rowBox)
    }

    $total = $State.tasks.Count
    $done = 0
    foreach ($t in $State.tasks) { if ($t.done) { $done++ } }
    $left = $total - $done

    $CountText.Text = [string]$left

    # 进度条
    if ($total -gt 0) {
        $d = [double]$done
        $l = [double]$left
        if ($d -le 0) { $d = 0.0001 }
        if ($l -le 0) { $l = 0.0001 }
        $ProgressBar.ColumnDefinitions[0].Width = [Windows.GridLength]::new($d, [Windows.GridUnitType]::Star)
        $ProgressBar.ColumnDefinitions[1].Width = [Windows.GridLength]::new($l, [Windows.GridUnitType]::Star)
        $ProgressFill.Visibility = 'Visible'
    } else {
        $ProgressBar.ColumnDefinitions[0].Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        $ProgressBar.ColumnDefinitions[1].Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        $ProgressFill.Visibility = 'Collapsed'
    }

    if ($total -eq 0) {
        $FooterText.Text = '右键窗口可查看更多操作'
    } elseif ($left -eq 0) {
        $FooterText.Text = '今天的任务都完成了'
    } else {
        $FooterText.Text = "完成 $done / $total"
    }
}

function Format-Duration([double]$sec) {
    if ($sec -lt 60) { return '不到 1 分' }
    $m = [int][math]::Round($sec / 60)
    if ($m -lt 60) { return "$m 分" }
    $h = [int][math]::Floor($m / 60)
    $mm = $m % 60
    if ($mm -eq 0) { return "$h 小时" }
    return "$h 时 $mm 分"
}

function Format-Short([double]$sec) {
    if ($sec -lt 3600) { return ([string][int][math]::Round($sec / 60)) + '分' }
    return ([string][math]::Round($sec / 3600, 1)) + '时'
}

$script:iconCache = @{}
$script:iconQueue = New-Object System.Collections.Queue
$script:idleAccum = 0
$script:iconsDir = Join-Path $DataDir 'icons'

function Get-IconKey([string]$name) {
    $k = $name -replace '[\\/:*?"<>|]', '_'
    $k = $k.Trim()
    if ($k.Length -gt 50) { $k = $k.Substring(0, 50) }
    return $k
}

function Save-IconPng([string]$name, $img) {
    try {
        if (-not (Test-Path -LiteralPath $script:iconsDir)) {
            New-Item -ItemType Directory -Path $script:iconsDir -Force | Out-Null
        }
        $file = Join-Path $script:iconsDir ((Get-IconKey $name) + '.png')
        $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($img))
        $fs = [System.IO.File]::Create($file)
        try { $enc.Save($fs) } finally { $fs.Close() }
    } catch { }
}

function Load-IconPng([string]$name) {
    try {
        $file = Join-Path $script:iconsDir ((Get-IconKey $name) + '.png')
        if (-not (Test-Path -LiteralPath $file)) { return $null }
        $bi = New-Object Windows.Media.Imaging.BitmapImage
        $bi.BeginInit()
        $bi.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bi.UriSource = New-Object System.Uri($file)
        $bi.EndInit()
        $bi.Freeze()
        return $bi
    } catch { return $null }
}

function Extract-IconFromExe([string]$path) {
    try {
        if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return $null }
        $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($path)
        if (-not $ico) { return $null }
        $src = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
            $ico.Handle,
            [System.Windows.Int32Rect]::Empty,
            [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
        $src.Freeze()
        $ico.Dispose()
        return $src
    } catch { return $null }
}

# 图标优先用磁盘缓存（data\icons\*.png），这样程序卸载、升级、改名后图标都还在
function Get-AppIcon([string]$name, [string]$path) {
    if ($script:iconCache.ContainsKey($name)) { return $script:iconCache[$name] }

    $img = Load-IconPng $name
    if (-not $img) {
        $img = Extract-IconFromExe $path
        if ($img) { Save-IconPng $name $img }
    }
    $script:iconCache[$name] = $img
    return $img
}

function Get-AppName([string]$path) {
    try {
        $n = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($path).FileDescription
        if (-not [string]::IsNullOrWhiteSpace($n)) { return $n.Trim() }
    } catch { }
    return [System.IO.Path]::GetFileNameWithoutExtension($path)
}

function Add-PathCandidate([string]$name, [string]$path) {
    if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($path)) { return }
    $path = $path.Trim().Trim('"')
    if ($path -like '*,*') { $path = ($path -split ',')[0].Trim().Trim('"') }
    if (-not $path.ToLower().EndsWith('.exe')) { return }
    if (-not (Test-Path -LiteralPath $path)) { return }
    if (-not $script:Usage.paths.ContainsKey($name)) {
        $script:Usage.paths[$name] = $path
        $script:UsageDirty = $true
    }
}

# 启动时把能想到的地方都扫一遍：正在跑的进程 / 开始菜单快捷方式 /
# 卸载列表里登记的程序 / 桌面和下载里的一次性 exe。
# 目的：一次把名字->路径>图标都存下来，之后即便程序关掉、卸掉也还能显示。
function Sync-AppPaths {
    # 1) 正在运行的进程
    try {
        foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) {
            try {
                $path = $p.Path
                if ([string]::IsNullOrWhiteSpace($path)) { continue }
                Add-PathCandidate (Get-AppName $path) $path
            } catch { }
        }
    } catch { }

    # 2) 卸载列表（覆盖装了但没在跑的程序）
    try {
        $roots = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )
        foreach ($entry in (Get-ItemProperty $roots -ErrorAction SilentlyContinue)) {
            try {
                $icon = $entry.DisplayIcon
                if ([string]::IsNullOrWhiteSpace($icon)) { continue }
                $exe = ($icon -split ',')[0].Trim().Trim('"')
                if (-not (Test-Path -LiteralPath $exe)) { continue }
                Add-PathCandidate (Get-AppName $exe) $exe
            } catch { }
        }
    } catch { }

    # 3) 开始菜单快捷方式
    try {
        $ws = New-Object -ComObject WScript.Shell
        $dirs = @(
            (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'),
            (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs')
        )
        foreach ($d in $dirs) {
            if (-not (Test-Path -LiteralPath $d)) { continue }
            foreach ($lnk in (Get-ChildItem -LiteralPath $d -Filter '*.lnk' -Recurse -ErrorAction SilentlyContinue)) {
                try {
                    $target = $ws.CreateShortcut($lnk.FullName).TargetPath
                    if ($target -and $target.ToLower().EndsWith('.exe') -and (Test-Path -LiteralPath $target)) {
                        Add-PathCandidate (Get-AppName $target) $target
                    }
                } catch { }
            }
        }
    } catch { }

    # 4) 桌面 / 下载 / 临时目录里的一次性程序（比如安装包）
    try {
        $dirs = @("$env:USERPROFILE\Desktop", "$env:USERPROFILE\Downloads", $env:TEMP)
        foreach ($d in $dirs) {
            if (-not (Test-Path -LiteralPath $d)) { continue }
            foreach ($f in (Get-ChildItem -LiteralPath $d -Filter '*.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 300)) {
                try { Add-PathCandidate (Get-AppName $f.FullName) $f.FullName } catch { }
            }
        }
    } catch { }

    # 把出现过的程序图标都落成 png，以后不再依赖 exe
    try {
        $names = @{}
        foreach ($d in $script:Usage.days.Values) {
            foreach ($n in $d.apps.Keys) { if ($n -ne '桌面') { $names[$n] = $true } }
        }
        foreach ($n in @($names.Keys)) {
            $png = Join-Path $script:iconsDir ((Get-IconKey $n) + '.png')
            if (Test-Path -LiteralPath $png) { continue }
            $p = ''
            if ($script:Usage.paths.ContainsKey($n)) { $p = [string]$script:Usage.paths[$n] }
            $img = Extract-IconFromExe $p
            if ($img) { Save-IconPng $n $img }
        }
    } catch { }

    # 剩下的程序丢进队列，后台每 3 秒补几个，把图标全存下来
    try {
        $script:iconQueue.Clear()
        foreach ($n in @($script:Usage.paths.Keys)) {
            $png = Join-Path $script:iconsDir ((Get-IconKey $n) + '.png')
            if (-not (Test-Path -LiteralPath $png)) { $script:iconQueue.Enqueue($n) }
        }
    } catch { }

    if ($script:UsageDirty) { Save-Usage }
}

# 每次取几个补图标，避免启动时卡一下
function Process-IconQueue([int]$max = 10) {
    $done = 0
    try {
        while ($script:iconQueue.Count -gt 0 -and $done -lt $max) {
            $n = [string]$script:iconQueue.Dequeue()
            $png = Join-Path $script:iconsDir ((Get-IconKey $n) + '.png')
            if (Test-Path -LiteralPath $png) { $done++; continue }
            $p = ''
            if ($script:Usage.paths.ContainsKey($n)) { $p = [string]$script:Usage.paths[$n] }
            $img = Extract-IconFromExe $p
            if ($img) {
                Save-IconPng $n $img
                $script:iconCache.Remove($n)
            }
            $done++
        }
    } catch { }
}


function Render-Usage {
    $UsageList.Children.Clear()
    $day = Get-DayLog (Today-Key)

    $total = 0.0
    foreach ($v in $day.apps.Values) { $total += [double]$v }
    $UsageTotal.Text = '共 ' + (Format-Duration $total)

    # 今日游戏时长：超过 3 小时标红。视频平台（B站等）不计入，用户主要用来看课
    $funGame = 0.0
    $gameKeys = @('cs2', 'counter-strike', 'steam', '完美世界', 'wegame', 'epicgames', 'league of legends',
                  'valorant', 'dota', 'apex', 'pubg', '绝地求生', '原神', 'genshin', '鸣潮', '崩坏', '星穹',
                  '永劫', '命运方舟', 'minecraft', 'roblox', 'battle.net', 'ubisoft', 'ea app',
                  'uu加速', '迅游', 'nba2k', 'fifa', '双人成行', 'palworld')
    foreach ($ap in $day.apps.GetEnumerator()) {
        $an = ([string]$ap.Key).ToLowerInvariant()
        foreach ($p in $gameKeys) {
            if ($an.Contains($p)) { $funGame += [double]$ap.Value; break }
        }
    }
    if ($funGame -ge 60) {
        $funLine = New-Object Windows.Controls.TextBlock
        $funLine.FontSize = 10
        $funLine.Margin = [Windows.Thickness]::new(9, 2, 9, 3)
        if ($funGame -gt 10800) {
            $funLine.Text = ('今日游戏 {0:0.0}h 超了' -f ($funGame / 3600))
            $funLine.Foreground = Brush '#FF7A6E'
        } else {
            $funLine.Text = ('今日游戏 {0:0.0}h' -f ($funGame / 3600))
            $funLine.Foreground = Brush '#7FA0BB'
        }
        [void]$UsageList.Children.Add($funLine)
    }

    $items = @($day.apps.GetEnumerator() | Sort-Object { $_.Value } -Descending | Select-Object -First 6)

    if ($items.Count -eq 0) {
        $hint = New-Object Windows.Controls.TextBlock
        $hint.Text = '用一会儿才有数据'
        $hint.FontSize = 10
        $hint.Foreground = Brush '#4D93A2BB'
        $hint.Margin = '9,2,9,10'
        [void]$UsageList.Children.Add($hint)
        return
    }

    $max = [double]$items[0].Value
    if ($max -lt 1) { $max = 1 }

    foreach ($it in $items) {
        $name = [string]$it.Key
        $secs = [double]$it.Value

        $rowBox = New-Object Windows.Controls.Border
        $rowBox.CornerRadius = [Windows.CornerRadius]::new(7)
        $rowBox.Background = Brush '#0AFFFFFF'
        $rowBox.Margin = [Windows.Thickness]::new(0, 1, 0, 1)

        $layers = New-Object Windows.Controls.Grid

        $barGrid = New-Object Windows.Controls.Grid
        $c1 = New-Object Windows.Controls.ColumnDefinition
        $c1.Width = [Windows.GridLength]::new($secs, [Windows.GridUnitType]::Star)
        $c2 = New-Object Windows.Controls.ColumnDefinition
        $c2.Width = [Windows.GridLength]::new([math]::Max($max - $secs, 0.0001), [Windows.GridUnitType]::Star)
        [void]$barGrid.ColumnDefinitions.Add($c1)
        [void]$barGrid.ColumnDefinitions.Add($c2)
        $bar = New-Object Windows.Controls.Border
        $bar.CornerRadius = [Windows.CornerRadius]::new(7)
        $bar.Background = Brush '#1C7BA6FF'
        [Windows.Controls.Grid]::SetColumn($bar, 0)
        [void]$barGrid.Children.Add($bar)
        [void]$layers.Children.Add($barGrid)

        $content = New-Object Windows.Controls.Grid
        $content.Margin = [Windows.Thickness]::new(7, 4, 9, 4)
        foreach ($kind in @('Auto', 'Star', 'Auto')) {
            $cd = New-Object Windows.Controls.ColumnDefinition
            if ($kind -eq 'Auto') { $cd.Width = [Windows.GridLength]::Auto }
            else { $cd.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star) }
            [void]$content.ColumnDefinitions.Add($cd)
        }

        $path = ''
        if ($script:Usage.paths.ContainsKey($name)) { $path = [string]$script:Usage.paths[$name] }
        $icon = Get-AppIcon $name $path

        $av = New-Object Windows.Controls.Border
        $av.VerticalAlignment = 'Center'
        if ($name -eq '桌面') {
            # 桌面没有对应图标，留个等宽空位保持对齐
            $av.Width = 17
            $av.Height = 17
            $av.Background = Brush '#00FFFFFF'
        } elseif ($icon) {
            $av.Width = 18
            $av.Height = 18
            $img = New-Object Windows.Controls.Image
            $img.Source = $icon
            $img.Width = 16
            $img.Height = 16
            $img.Stretch = 'Uniform'
            $av.Child = $img
        } else {
            # 取不到图标（或没有 exe 路径）时留空位，保持左对齐
            $av.Width = 17
            $av.Height = 17
            $av.Background = Brush '#00FFFFFF'
        }

        $txtName = New-Object Windows.Controls.TextBlock
        $txtName.Text = $name
        $txtName.FontSize = 11
        $txtName.Foreground = Brush '#FFE1E7F2'
        $txtName.VerticalAlignment = 'Center'
        $txtName.TextTrimming = 'CharacterEllipsis'
        $txtName.Margin = [Windows.Thickness]::new(7, 0, 8, 0)

        $txtTime = New-Object Windows.Controls.TextBlock
        $txtTime.Text = Format-Duration $secs
        $txtTime.FontSize = 10
        $txtTime.Foreground = Brush '#8FA0B8'
        $txtTime.VerticalAlignment = 'Center'

        [void]$content.Children.Add($av)
        [void]$content.Children.Add($txtName)
        [Windows.Controls.Grid]::SetColumn($txtName, 1)
        [void]$content.Children.Add($txtTime)
        [Windows.Controls.Grid]::SetColumn($txtTime, 2)

        [void]$layers.Children.Add($content)
        $rowBox.Child = $layers
        [void]$UsageList.Children.Add($rowBox)
    }
}

function Show-Remind([string]$app, [int]$limitMin) {
    $RemindText.Text = "已经在「$app」连着用了 $limitMin 分钟，起身走两步，看看远处。"
    $RemindBar.Visibility = 'Visible'
    try {
        $script:tray.ShowBalloonTip(4000, '该歇一下了', "连续使用「$app」已 $limitMin 分钟", 'None')
    } catch { }
}

function Track-Tick {
    $now = Get-Date
    $delta = ($now - $script:lastTick).TotalSeconds
    $script:lastTick = $now
    if ($delta -le 0 -or $delta -gt 30) { $delta = 3 }

    $hour = (Get-Date).Hour

    # 挂机：记到「桌面」名下，但一次挂机最多记 15 分钟，免得整夜都算
    if ([UsageHelper]::IdleSeconds() -ge 300) {
        if ($script:idleAccum -lt 900) {
            $day0 = Get-DayLog (Today-Key)
            if (-not $day0.apps.ContainsKey('桌面')) { $day0.apps['桌面'] = 0.0 }
            $day0.apps['桌面'] = [double]$day0.apps['桌面'] + $delta
            $day0.hours[$hour] = [double]$day0.hours[$hour] + $delta
            $script:idleAccum += $delta
            $script:UsageDirty = $true
        }
        $script:focusApp = ''
        return
    }
    $script:idleAccum = 0

    $raw = [UsageHelper]::CurrentApp()
    if (-not $raw) { return }
    $parts = $raw -split '\|', 3
    if ($parts.Count -lt 2) { return }
    if ([int]$parts[0] -eq $PID) { return }

    $name = [string]$parts[1]
    if ($parts.Count -ge 3 -and $parts[2]) {
        if (-not $script:Usage.paths.ContainsKey($name)) { $script:Usage.paths[$name] = [string]$parts[2] }
    }

    $day = Get-DayLog (Today-Key)
    if (-not $day.apps.ContainsKey($name)) { $day.apps[$name] = 0.0 }
    $day.apps[$name] = [double]$day.apps[$name] + $delta

    $day.hours[$hour] = [double]$day.hours[$hour] + $delta
    $script:UsageDirty = $true

    # 久坐提醒
    if ($name -ne $script:focusApp) {
        $script:focusApp = $name
        $script:focusSince = $now
        $script:remindedFor = ''
    } else {
        $limit = [double]$State.remindMinutes
        if ($limit -gt 0 -and $script:remindedFor -ne $name) {
            if (($now - $script:focusSince).TotalMinutes -ge $limit) {
                $script:remindedFor = $name
                Show-Remind $name ([int]$limit)
            }
        }
    }
}

# ---------------------------------------------------------------- 统计窗口
$statsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="用时统计" Width="356" SizeToContent="Height" WindowStyle="None"
        AllowsTransparency="True" Background="Transparent" ShowInTaskbar="False"
        ShowActivated="False" ResizeMode="NoResize" FontFamily="Microsoft YaHei UI"
        UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Border CornerRadius="14" BorderBrush="#24FFFFFF" BorderThickness="1">
    <Border.Background>
      <LinearGradientBrush StartPoint="0,0" EndPoint="0.8,1">
        <GradientStop Color="#F22B3350" Offset="0"/>
        <GradientStop Color="#F2151A28" Offset="0.6"/>
        <GradientStop Color="#F20B0E15" Offset="1"/>
      </LinearGradientBrush>
    </Border.Background>
    <Border.Effect>
      <DropShadowEffect BlurRadius="24" ShadowDepth="4" Direction="270" Opacity="0.45" Color="#FF000000"/>
    </Border.Effect>
    <StackPanel>
      <Grid x:Name="StatsHeader" Background="Transparent" Margin="16,12,12,10">
        <TextBlock Text="用时统计" FontSize="13" FontWeight="SemiBold" Foreground="#FFF4F7FD" VerticalAlignment="Center"/>
        <Border x:Name="StatsClose" Width="26" Height="24" Background="#00FFFFFF" CornerRadius="6"
                HorizontalAlignment="Right" VerticalAlignment="Center" Cursor="Hand" ToolTip="关闭（Esc）">
          <TextBlock Text="&#x2715;" FontSize="10" Foreground="#A0AEC4"
                     HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
      </Grid>
      <Border Height="1" Background="#12FFFFFF" Margin="16,0,16,2"/>
      <TextBlock Text="近 7 天" FontSize="10" Foreground="#7E93A2BB" Margin="16,10,16,8"/>
      <Grid x:Name="WeekChart" Height="104" Margin="16,0,16,0"/>
      <Grid x:Name="WeekLabels" Height="16" Margin="16,4,16,14"/>
      <Border Height="1" Background="#12FFFFFF" Margin="16,0,16,2"/>
      <TextBlock Text="今日每小时" FontSize="10" Foreground="#7E93A2BB" Margin="16,10,16,8"/>
      <Grid x:Name="HourChart" Height="46" Margin="16,0,16,0"/>
      <Grid x:Name="HourLabels" Height="16" Margin="16,4,16,14"/>
    </StackPanel>
  </Border>
</Window>
'@

function Render-Stats {
    $WeekChart.Children.Clear()
    $WeekLabels.Children.Clear()
    $WeekChart.ColumnDefinitions.Clear()
    $WeekLabels.ColumnDefinitions.Clear()

    $today = (Get-Date).Date
    $data = @()
    $maxTotal = 1.0
    for ($i = 6; $i -ge 0; $i--) {
        $d = $today.AddDays(-$i)
        $k = $d.ToString('yyyy-MM-dd')
        $sum = 0.0
        if ($script:Usage.days.ContainsKey($k)) {
            foreach ($v in $script:Usage.days[$k].apps.Values) { $sum += [double]$v }
        }
        $data += @{ date = $d; total = $sum }
        if ($sum -gt $maxTotal) { $maxTotal = $sum }
    }

    $wd = @('周日', '周一', '周二', '周三', '周四', '周五', '周六')
    for ($i = 0; $i -lt 7; $i++) {
        $cd = New-Object Windows.Controls.ColumnDefinition
        $cd.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        [void]$WeekChart.ColumnDefinitions.Add($cd)
        $cl = New-Object Windows.Controls.ColumnDefinition
        $cl.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        [void]$WeekLabels.ColumnDefinitions.Add($cl)

        $item = $data[$i]
        $isToday = ($item.date -eq $today)

        $sp = New-Object Windows.Controls.StackPanel
        $sp.VerticalAlignment = 'Bottom'
        $sp.Margin = [Windows.Thickness]::new(3, 0, 3, 0)

        $val = New-Object Windows.Controls.TextBlock
        if ($item.total -ge 3600) { $val.Text = [string][math]::Round($item.total / 3600, 1) + 'h' }
        elseif ($item.total -ge 60) { $val.Text = [string][int][math]::Round($item.total / 60) + 'm' }
        else { $val.Text = '' }
        $val.FontSize = 8
        $val.HorizontalAlignment = 'Center'
        $val.Margin = [Windows.Thickness]::new(0, 0, 0, 3)
        $val.Foreground = Brush '#7E93A2BB'

        $bar = New-Object Windows.Controls.Border
        $bar.CornerRadius = [Windows.CornerRadius]::new(3)
        $ratio = [math]::Min(1.0, $item.total / $maxTotal)
        $bar.Height = [math]::Max(3.0, $ratio * 78)
        if ($isToday) { $bar.Background = Brush '#FF6E9BF7' }
        elseif ($item.total -le 0) { $bar.Background = Brush '#16FFFFFF' }
        else { $bar.Background = Brush '#8C6E9BF7' }

        [void]$sp.Children.Add($val)
        [void]$sp.Children.Add($bar)
        [Windows.Controls.Grid]::SetColumn($sp, $i)
        [void]$WeekChart.Children.Add($sp)

        $lb = New-Object Windows.Controls.TextBlock
        $lb.Text = $wd[[int]$item.date.DayOfWeek]
        $lb.FontSize = 8.5
        $lb.HorizontalAlignment = 'Center'
        if ($isToday) { $lb.Foreground = Brush '#FFB9CFFF'; $lb.FontWeight = 'SemiBold' }
        else { $lb.Foreground = Brush '#6B93A2BB' }
        [Windows.Controls.Grid]::SetColumn($lb, $i)
        [void]$WeekLabels.Children.Add($lb)
    }

    # 今日每小时
    $HourChart.Children.Clear()
    $HourLabels.Children.Clear()
    $HourChart.ColumnDefinitions.Clear()
    $HourLabels.ColumnDefinitions.Clear()

    $day = Get-DayLog (Today-Key)
    $maxHour = 1.0
    for ($h = 0; $h -lt 24; $h++) {
        if ($day.hours[$h] -gt $maxHour) { $maxHour = [double]$day.hours[$h] }
    }

    for ($h = 0; $h -lt 24; $h++) {
        $cd = New-Object Windows.Controls.ColumnDefinition
        $cd.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        [void]$HourChart.ColumnDefinitions.Add($cd)
        $cl = New-Object Windows.Controls.ColumnDefinition
        $cl.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        [void]$HourLabels.ColumnDefinitions.Add($cl)

        $cell = New-Object Windows.Controls.Border
        $cell.CornerRadius = [Windows.CornerRadius]::new(3)
        $cell.Margin = [Windows.Thickness]::new(1.5, 0, 1.5, 0)
        $cell.VerticalAlignment = 'Stretch'
        $ratio = [math]::Min(1.0, [double]$day.hours[$h] / $maxHour)
        $alpha = [int](0x12 + $ratio * 0xD8)
        if ($alpha -gt 255) { $alpha = 255 }
        $cell.Background = Brush ('#' + $alpha.ToString('X2') + '7BA6FF')
        if ($h -eq (Get-Date).Hour) {
            $cell.BorderBrush = Brush '#B38FB6FF'
            $cell.BorderThickness = [Windows.Thickness]::new(1)
        }
        [Windows.Controls.Grid]::SetColumn($cell, $h)
        [void]$HourChart.Children.Add($cell)

        if ($h % 6 -eq 0) {
            $lb = New-Object Windows.Controls.TextBlock
            $lb.Text = [string]$h
            $lb.FontSize = 8
            $lb.Foreground = Brush '#5C93A2BB'
            [Windows.Controls.Grid]::SetColumn($lb, $h)
            [void]$HourLabels.Children.Add($lb)
        }
    }
}

function Show-Stats {
    if (-not $script:statsWin) { return }
    Render-Stats
    $wa = [System.Windows.SystemParameters]::WorkArea
    $w = 356
    $l = [double]$win.Left - $w - 12
    if ($l -lt $wa.Left + 8) { $l = [double]$win.Left + 330 }
    if ($l + $w -gt $wa.Right) { $l = $wa.Right - $w - 8 }
    if ($l -lt $wa.Left + 8) { $l = $wa.Left + 8 }
    $t = [double]$win.Top
    if ($t + 400 -gt $wa.Bottom) { $t = $wa.Bottom - 420 }
    if ($t -lt $wa.Top + 8) { $t = $wa.Top + 8 }

    $script:statsWin.Left = $l
    $script:statsWin.Top = $t
    $script:statsWin.Topmost = $false
    $script:statsWin.Show()
    $script:statsWin.Topmost = $true
    $script:statsWin.Activate()
}

function Begin-Edit($textBlock) {    $task = $textBlock.Tag
    $row = $textBlock.Parent
    if (-not $row -or -not $task) { return }

    $box = New-Object Windows.Controls.TextBox
    $box.Text = [string]$task.text
    $box.Tag = $task
    $box.FontSize = 12.5
    $box.Padding = '0'
    $box.BorderThickness = '0'
    $box.Background = Brush '#1FFFFFFF'
    $box.Foreground = Brush '#FFFFFFFF'
    $box.CaretBrush = Brush '#FFFFFFFF'
    $box.SelectionBrush = Brush '#665B8DEF'
    $box.Margin = $textBlock.Margin
    $box.VerticalContentAlignment = 'Center'
    [Windows.Controls.Grid]::SetColumn($box, 1)

    [void]$row.Children.Remove($textBlock)
    [void]$row.Children.Add($box)

    $box.Add_LostFocus({ param($s, $e) Commit-Edit $s })
    $box.Add_KeyDown({
        param($s, $e)
        if ($e.Key -eq 'Enter') {
            Commit-Edit $s
            $e.Handled = $true
        } elseif ($e.Key -eq 'Escape') {
            $e.Handled = $true
            Render-Tasks
        }
    })

    [void]$box.Focus()
    $box.SelectAll()
}

function Commit-Edit($box) {
    $task = $box.Tag
    if (-not $task) { return }
    $box.Tag = $null  # 防止二次提交
    $text = ([string]$box.Text).Trim()
    if ($text) {
        $task.text = $text
    } else {
        [void]$State.tasks.Remove($task)
    }
    Save-State
    Render-Tasks
}

function Add-Task {
    $text = $AddBox.Text.Trim()
    if (-not $text) { return }
    [void]$State.tasks.Add(@{ text = $text; done = $false })
    $AddBox.Text = ''
    Save-State
    Render-Tasks
    [void]$AddBox.Focus()
}

function Check-Rollover {
    $today = (Get-Date).ToString('yyyy-MM-dd')
    if ($State.quoteDate -ne $today) { Show-Quote }
    Render-Exams
    if (-not $script:Usage.days.ContainsKey($today)) {
        [void](Get-DayLog $today)
        Save-Usage
        Render-Usage
    }
    if ($State.autoReset -and $State.resetDate -ne $today) {
        $State.resetDate = $today

        # 出自 plan.json 的任务按天重建：先清掉旧的计划任务，再导入今天的
        $planTexts = @{}
        foreach ($k in $script:Plan.Keys) {
            foreach ($v in $script:Plan[$k]) { $planTexts[([string]$v).Trim()] = $true }
        }
        if ($planTexts.Count -gt 0) {
            $kept = New-Object System.Collections.ArrayList
            foreach ($t in $State.tasks) {
                if (-not $planTexts.ContainsKey(([string]$t.text).Trim())) { [void]$kept.Add($t) }
            }
            $State.tasks = $kept
        }

        foreach ($t in $State.tasks) { $t.done = $false }
        Save-State
        Import-TodayPlan
        Render-Tasks
    }
}

function Clamp-Window {
    try {
        $wa = [System.Windows.SystemParameters]::WorkArea
        $w = [double]$win.ActualWidth
        $h = [double]$win.ActualHeight
        if ($w -le 0 -or $h -le 0) { return }
        $l = [double]$win.Left
        $t = [double]$win.Top
        if ($l + $w -gt $wa.Right) { $l = $wa.Right - $w }
        if ($l -lt $wa.Left) { $l = $wa.Left }
        if ($t + $h -gt $wa.Bottom) { $t = $wa.Bottom - $h }
        if ($t -lt $wa.Top) { $t = $wa.Top }
        if ($l -ne $win.Left) { $win.Left = $l }
        if ($t -ne $win.Top) { $win.Top = $t }
    } catch { }
}

# 松手时如果靠近屏幕边缘就吸附过去，留 16px 边距
function Snap-Window {
    try {
        $wa = [System.Windows.SystemParameters]::WorkArea
        $m = 16
        $w = [double]$win.ActualWidth
        $h = [double]$win.ActualHeight
        if ($w -le 0 -or $h -le 0) { return }
        $l = [double]$win.Left
        $t = [double]$win.Top

        if ($l -lt $wa.Left + 48) { $l = $wa.Left + $m }
        elseif (($wa.Right - ($l + $w)) -lt 48) { $l = $wa.Right - $w - $m }

        if ($t -lt $wa.Top + 48) { $t = $wa.Top + $m }
        elseif (($wa.Bottom - ($t + $h)) -lt 48) { $t = $wa.Bottom - $h - $m }

        $win.Left = $l
        $win.Top = $t
        Clamp-Window
    } catch { }
}

function Dock-Window([string]$pos) {
    try {
        $wa = [System.Windows.SystemParameters]::WorkArea
        $m = 16
        $w = [double]$win.ActualWidth
        $h = [double]$win.ActualHeight
        if ($w -le 0 -or $h -le 0) { $w = 312; $h = 420 }

        switch ($pos) {
            'tr' { $win.Left = $wa.Right - $w - $m; $win.Top = $wa.Top + $m }
            'br' { $win.Left = $wa.Right - $w - $m; $win.Top = $wa.Bottom - $h - $m }
            'tl' { $win.Left = $wa.Left + $m;    $win.Top = $wa.Top + $m }
            'bl' { $win.Left = $wa.Left + $m;    $win.Top = $wa.Bottom - $h - $m }
            'rm' { $win.Left = $wa.Right - $w - $m; $win.Top = [math]::Round(($wa.Top + $wa.Bottom - $h) / 2) }
            'lm' { $win.Left = $wa.Left + $m;       $win.Top = [math]::Round(($wa.Top + $wa.Bottom - $h) / 2) }
        }
        Clamp-Window
        Save-State
    } catch { }
}

function Apply-UsageCollapse {
    if ($State.usageCollapsed) {
        $UsageList.Visibility = 'Collapsed'
        $UsageChevron.Text = [string][char]0x25B8
    } else {
        $UsageList.Visibility = 'Visible'
        $UsageChevron.Text = [string][char]0x25BE
    }
}

function Update-PinVisual {    $win.Topmost = [bool]$State.pinned
    if ($State.pinned) {
        $PinButton.Foreground = Brush '#FF6FA8FF'
        $PinButton.ToolTip = '置顶：开'
    } else {
        $PinButton.Foreground = Brush '#7AFFFFFF'
        $PinButton.ToolTip = '置顶：关'
    }
}

# ---------------------------------------------------------------- 事件
$Header.Add_MouseLeftButtonDown({
    param($s, $e)
    try { $win.DragMove() } catch { }
})
$Header.Add_MouseLeftButtonUp({ param($s, $e) Snap-Window; Save-State })

$AddBox.Add_TextChanged({
    param($s, $e)
    if ($s.Text.Length -gt 0) { $AddHint.Visibility = 'Collapsed' } else { $AddHint.Visibility = 'Visible' }
})
$AddBox.Add_GotFocus({
    param($s, $e)
    $AddBorder.BorderBrush = Brush '#668FB6FF'
    $AddBorder.Background = Brush '#14FFFFFF'
})
$AddBox.Add_LostFocus({
    param($s, $e)
    $AddBorder.BorderBrush = Brush '#1CFFFFFF'
    $AddBorder.Background = Brush '#0CFFFFFF'
})
$AddBox.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq 'Enter') {
        $e.Handled = $true
        Add-Task
    }
})

# 点「今日用时」标题收起 / 展开
$UsageHeader.Add_MouseLeftButtonUp({
    param($s, $e)
    $State.usageCollapsed = -not $State.usageCollapsed
    Apply-UsageCollapse
    Save-State
    Start-Sleep -Milliseconds 60
    Clamp-Window
})

# 点右侧「共 X 时 Y 分」直接打开统计窗口
$UsageTotal.Cursor = 'Hand'
$UsageTotal.ToolTip = '点击查看近 7 天统计'
$UsageTotal.Add_MouseLeftButtonUp({
    param($s, $e)
    $e.Handled = $true
    Show-Stats
})

# 内容变高变矮时别跑出屏幕
$win.Add_SizeChanged({ param($s, $e) Clamp-Window })

$PinButton.Add_Click({
    param($s, $e)
    $State.pinned = -not $State.pinned
    Update-PinVisual
    Save-State
})

$CloseBtn.Add_Click({
    param($s, $e)
    Save-State
    $win.Hide()
    try { $script:tray.ShowBalloonTip(2500, '今日任务', '小部件已收进托盘，双击图标即可恢复', 'None') } catch { }
})

# 点引用块换一句
$QuoteRow.Add_MouseLeftButtonUp({
    param($s, $e)
    if ($script:Quotes.Count -le 1) { return }
    $State.quoteIdx = ($State.quoteIdx + 1) % $script:Quotes.Count
    $State.quoteDate = (Get-Date).ToString('yyyy-MM-dd')
    Save-State
    Show-Quote
})

# 关掉久坐提醒条
$RemindClose.Add_MouseLeftButtonUp({ param($s, $e) $RemindBar.Visibility = 'Collapsed' })


# ---------------------------------------------------------------- 右键菜单
$menu = New-Object Windows.Controls.ContextMenu
$menu.Background = Brush '#FF23242B'
$menu.Foreground = Brush '#FFE9EDF6'
$menu.BorderBrush = Brush '#33FFFFFF'

function Add-MenuItem([string]$header, [scriptblock]$action, [switch]$checkable, [bool]$checked = $false) {
    $mi = New-Object Windows.Controls.MenuItem
    $mi.Header = $header
    $mi.Foreground = Brush '#FFE9EDF6'
    if ($checkable) {
        $mi.IsCheckable = $true
        $mi.IsChecked = $checked
    }
    if ($action) { $mi.Add_Click($action) }
    [void]$menu.Items.Add($mi)
    return $mi
}

function Add-MenuSeparator {
    [void]$menu.Items.Add((New-Object Windows.Controls.Separator))
}

[void](Add-MenuItem '写一件新任务' { $win.Activate(); [void]$AddBox.Focus() })
[void](Add-MenuItem '载入今日计划' { Import-TodayPlan })
[void](Add-MenuItem '换一句' {
    if ($script:Quotes.Count -le 1) { return }
    $State.quoteIdx = ($State.quoteIdx + 1) % $script:Quotes.Count
    $State.quoteDate = (Get-Date).ToString('yyyy-MM-dd')
    Save-State
    Show-Quote
})
[void](Add-MenuItem '用时统计…' { Show-Stats })
$miRemind = Add-MenuItem ('久坐提醒：' + (Remind-Label $State.remindMinutes)) {
    param($s, $e)
    $stops = @(0, 60, 90, 120)
    $cur = [double]$State.remindMinutes
    $idx = 0
    for ($i = 0; $i -lt $stops.Count; $i++) { if ([math]::Abs($stops[$i] - $cur) -lt 1) { $idx = $i } }
    $idx = ($idx + 1) % $stops.Count
    $State.remindMinutes = $stops[$idx]
    $script:remindedFor = ''
    $s.Header = '久坐提醒：' + (Remind-Label $State.remindMinutes)
    Save-State
}
[void](Add-MenuItem '选择背景图片…' {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = '选择背景图片'
    $dlg.Filter = '图片文件|*.png;*.jpg;*.jpeg;*.bmp;*.gif|所有文件|*.*'
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $State.bg = $dlg.FileName
        Apply-Background $State.bg
        Save-State
    }
})
[void](Add-MenuItem ('背景浓淡：' + (Opacity-Label $State.bgOpacity)) {
    param($s, $e)
    $cur = [double]$State.bgOpacity
    $idx = 0
    for ($i = 0; $i -lt $bgOpacityStops.Count; $i++) {
        if ([math]::Abs($bgOpacityStops[$i] - $cur) -lt 0.02) { $idx = $i }
    }
    $idx = ($idx + 1) % $bgOpacityStops.Count
    $State.bgOpacity = $bgOpacityStops[$idx]
    $BgLayer.Opacity = $State.bgOpacity
    $s.Header = '背景浓淡：' + (Opacity-Label $State.bgOpacity)
    Save-State
})
[void](Add-MenuItem '移除背景图片' {
    $State.bg = '-'
    Apply-Background ''
    Save-State
})
Add-MenuSeparator

$miAuto = Add-MenuItem '每天自动重置完成状态' { param($s, $e) $State.autoReset = [bool]$s.IsChecked; $State.resetDate = (Get-Date).ToString('yyyy-MM-dd'); Save-State } -checkable -checked $State.autoReset
$miPin  = Add-MenuItem '窗口置顶' {
    param($s, $e)
    $State.pinned = [bool]$s.IsChecked
    Update-PinVisual
    Save-State
} -checkable -checked $State.pinned

[void](Add-MenuItem '停靠到右上角' { Dock-Window 'tr' })
[void](Add-MenuItem '停靠到右下角' { Dock-Window 'br' })
[void](Add-MenuItem '停靠到左侧居中' { Dock-Window 'lm' })
[void](Add-MenuItem '停靠到右侧居中' { Dock-Window 'rm' })

[void](Add-MenuItem '清空已完成' {
    $kept = New-Object System.Collections.ArrayList
    foreach ($t in $State.tasks) { if (-not $t.done) { [void]$kept.Add($t) } }
    $State.tasks = $kept
    Save-State
    Render-Tasks
})
[void](Add-MenuItem '打开数据文件' {
    Save-State
    Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $DataFile + '"')
})
Add-MenuSeparator
[void](Add-MenuItem '隐藏到托盘' { Save-State; $win.Hide() })
[void](Add-MenuItem '退出' {
    $script:exiting = $true
    Save-State
    try { $script:tray.Visible = $false; $script:tray.Dispose() } catch { }
    $win.Close()
})

$RootBorder.ContextMenu = $menu

$MenuButton.Add_Click({
    param($s, $e)
    $menu.PlacementTarget = $MenuButton
    $menu.Placement = [Windows.Controls.Primitives.PlacementMode]::Bottom
    $menu.IsOpen = $true
})

# ---------------------------------------------------------------- 托盘
$script:tray = New-Object System.Windows.Forms.NotifyIcon
$trayIconPath = Join-Path $AppDir 'app.ico'
if (Test-Path -LiteralPath $trayIconPath) {
    try { $script:tray.Icon = New-Object System.Drawing.Icon($trayIconPath) } catch { $script:tray.Icon = [System.Drawing.SystemIcons]::Application }
} else {
    $script:tray.Icon = [System.Drawing.SystemIcons]::Application
}
$script:tray.Text = '今日任务'
$trayMenu = New-Object System.Windows.Forms.ContextMenu
$miShow = New-Object System.Windows.Forms.MenuItem('显示小部件')
$miShow.Add_Click({ $win.Show(); $win.Activate() })
$miQuit = New-Object System.Windows.Forms.MenuItem('退出')
$miQuit.Add_Click({ $script:exiting = $true; Save-State; $script:tray.Visible = $false; $script:tray.Dispose(); $win.Close() })
[void]$trayMenu.MenuItems.Add($miShow)
[void]$trayMenu.MenuItems.Add($miQuit)
$script:tray.ContextMenu = $trayMenu
$script:tray.Add_MouseDoubleClick({
    param($s, $e)
    $win.Show()
    $win.Activate()
})
$script:tray.Visible = $true

# ---------------------------------------------------------------- 初始化
$wa = [System.Windows.SystemParameters]::WorkArea
$winWidth = 308

if ($null -ne $State.left -and $null -ne $State.top) {
    $l = [double]$State.left
    $t = [double]$State.top
} else {
    $l = $wa.Right - $winWidth - 48
    $t = $wa.Top + 96
}
if ($l + $winWidth -gt $wa.Right) { $l = $wa.Right - $winWidth - 20 }
if ($l -lt $wa.Left) { $l = $wa.Left + 20 }
if ($t -lt $wa.Top) { $t = $wa.Top + 20 }
if ($t -gt $wa.Bottom - 160) { $t = $wa.Bottom - 320 }
$win.Left = $l
$win.Top = $t

$weekNames = @('周日', '周一', '周二', '周三', '周四', '周五', '周六')
$now = Get-Date
$DateText.Text = '{0}月{1}日 {2}' -f $now.Month, $now.Day, $weekNames[[int]$now.DayOfWeek]

if ($State.autoReset -and $State.resetDate -ne $now.ToString('yyyy-MM-dd')) {
    $State.resetDate = $now.ToString('yyyy-MM-dd')

    # 和跨天逻辑一致：先清掉旧日期的计划任务，再导入今天的
    $planTexts = @{}
    foreach ($k in $script:Plan.Keys) {
        foreach ($v in $script:Plan[$k]) { $planTexts[([string]$v).Trim()] = $true }
    }
    if ($planTexts.Count -gt 0) {
        $kept = New-Object System.Collections.ArrayList
        foreach ($t in $State.tasks) {
            if (-not $planTexts.ContainsKey(([string]$t.text).Trim())) { [void]$kept.Add($t) }
        }
        $State.tasks = $kept
    }

    foreach ($t in $State.tasks) { $t.done = $false }
    Save-State
}

Update-PinVisual

# 背景图：优先用记住的路径，否则用文件夹里的 background.png/jpg
# bg = '-' 表示用户主动移除了背景，不再自动找默认图
$bgToUse = $State.bg
if ($bgToUse -eq '-') {
    $bgToUse = ''
} elseif ([string]::IsNullOrWhiteSpace($bgToUse)) {
    foreach ($ext in @('.png', '.jpg', '.jpeg', '.bmp')) {
        $cand = Join-Path $AppDir ('background' + $ext)
        if (Test-Path -LiteralPath $cand) { $bgToUse = $cand; break }
    }
}
Apply-Background $bgToUse
$BgLayer.Opacity = [double]$State.bgOpacity

Show-Quote

Render-Tasks
Import-TodayPlan
Render-Exams
Render-Usage
Apply-UsageCollapse

# 统计窗口：先建好，按需显示
$reader2 = New-Object System.Xml.XmlNodeReader ([xml]$statsXaml)
$script:statsWin = [Windows.Markup.XamlReader]::Load($reader2)
$script:statsWin.Topmost = $true
$script:statsWin.Add_Closing({ param($s, $e) $s.Hide(); $e.Cancel = $true })
$script:statsWin.FindName('StatsClose').Add_MouseLeftButtonDown({
    param($s, $e)
    $e.Handled = $true
    $script:statsWin.Hide()
})
$script:statsWin.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $s.Hide(); $e.Handled = $true } })
$script:statsWin.FindName('StatsHeader').Add_MouseLeftButtonDown({ param($s, $e) try { $script:statsWin.DragMove() } catch { } })

$WeekChart  = $script:statsWin.FindName('WeekChart')
$WeekLabels = $script:statsWin.FindName('WeekLabels')
$HourChart  = $script:statsWin.FindName('HourChart')
$HourLabels = $script:statsWin.FindName('HourLabels')

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(30)
$timer.Add_Tick({ Check-Rollover })
$timer.Start()

# 每 3 秒采一次前台窗口；每 30 秒落盘一次；用时页可见时每 15 秒刷新
$usageTimer = New-Object Windows.Threading.DispatcherTimer
$usageTimer.Interval = [TimeSpan]::FromSeconds(3)
$usageTimer.Add_Tick({
    Track-Tick
    $script:tickCount++
    if ($script:UsageDirty -and ($script:tickCount % 10 -eq 0)) { Save-Usage }
    Process-IconQueue 10
    if ($script:tickCount % 5 -eq 0) { Render-Usage }
    if ($script:statsWin -and $script:statsWin.IsVisible -and ($script:tickCount % 20 -eq 0)) { Render-Stats }
})
$usageTimer.Start()

$win.Add_Closing({
    param($s, $e)
    Save-State
    Save-Usage
    try { $script:tray.Visible = $false; $script:tray.Dispose() } catch { }
})

# 出现时淡入 + 轻微上浮
$win.Add_Loaded({
    param($s, $e)
    try {
        $ease1 = New-Object Windows.Media.Animation.CubicEase
        $ease1.EasingMode = [Windows.Media.Animation.EasingMode]::EaseOut
        $fade = New-Object Windows.Media.Animation.DoubleAnimation(0.0, 1.0, [Windows.Duration]::new([TimeSpan]::FromMilliseconds(260)))
        $fade.EasingFunction = $ease1

        $ease2 = New-Object Windows.Media.Animation.CubicEase
        $ease2.EasingMode = [Windows.Media.Animation.EasingMode]::EaseOut
        $move = New-Object Windows.Media.Animation.DoubleAnimation(7.0, 0.0, [Windows.Duration]::new([TimeSpan]::FromMilliseconds(300)))
        $move.EasingFunction = $ease2

        $win.BeginAnimation([Windows.Window]::OpacityProperty, $fade)
        $PopTransform.BeginAnimation([Windows.Media.TranslateTransform]::YProperty, $move)
    } catch { }

    # 补齐历史记录的 exe 路径，让图标立刻显示
    try {
        Sync-AppPaths
        Render-Usage
    } catch { }
})

# 用 Application.Run 而不是 ShowDialog：ShowDialog 下窗口一旦 Hide() 就会直接结束进程
$app = New-Object Windows.Application
$app.ShutdownMode = [Windows.ShutdownMode]::OnLastWindowClose
[void]$app.Run($win)
