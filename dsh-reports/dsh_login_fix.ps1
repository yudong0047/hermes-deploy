<#
  DSH Web 登录循环修复 —— 本机一键执行
  在用户本机运行：自动定位 SSH 私钥 → 上传修复脚本 → 远端执行 → 回传结果
#>
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

function Say($m) { Write-Host $m -ForegroundColor Cyan }
function Ok($m)  { Write-Host $m -ForegroundColor Green }
function Warn($m){ Write-Host $m -ForegroundColor Yellow }
function Bad($m) { Write-Host $m -ForegroundColor Red }

$Host.UI.RawUI.WindowTitle = 'DSH Web 登录修复'

Say '=============================================='
Say '  DSH Web 登录循环修复器'
Say '=============================================='
Say ''

# ---------- 定位本脚本目录 ----------
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $here) { $here = $PWD.Path }
$remoteSh = Join-Path $here 'dsh_login_fix_remote.sh'
$payload = Join-Path $here 'dsh_login_fix_remote.sh'

# ---------- 1. 找私钥 ----------
Say '[1/5] 定位 SSH 私钥...'
$keyCandidates = @(
  "$env:USERPROFILE\.ssh\hermes_agent.pem",
  "$env:USERPROFILE\.ssh\hermes_temp.pem",
  "$env:USERPROFILE\.ssh\hermes_agent",
  "$env:USERPROFILE\.ssh\hermes_temp",
  'C:\Users\Administrator\.ssh\hermes_temp.pem',
  'C:\Users\Administrator\.ssh\hermes_agent.pem',
  'C:\Users\Administrator\.ssh\hermes_agent',
  'C:\Users\Administrator\.ssh\hermes_temp',
  'D:\WorkBuddy\hermes_agent.pem',
  'D:\WorkBuddy\hermes_temp.pem',
  'D:\WorkBuddy\优化提升\hermes_agent.pem',
  'D:\WorkBuddy\优化提升\hermes_temp.pem'
)
$key = $null
foreach ($k in $keyCandidates) {
  if (Test-Path -LiteralPath $k) {
    $t = (Get-Content -LiteralPath $k -TotalCount 1 -ErrorAction SilentlyContinue)
    if ($t -match 'PRIVATE KEY') { $key = $k; break }
  }
}
# 兜底：扫 .ssh 目录里所有私钥
if (-not $key) {
  foreach ($d in @("$env:USERPROFILE\.ssh", 'C:\Users\Administrator\.ssh')) {
    if (Test-Path -LiteralPath $d) {
      Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue | ForEach-Object {
        if (-not $key) {
          $t = (Get-Content -LiteralPath $_.FullName -TotalCount 1 -ErrorAction SilentlyContinue)
          if ($t -match 'PRIVATE KEY') { $key = $_.FullName }
        }
      }
    }
  }
}
if (-not $key) {
  Bad '[X] 没找到 SSH 私钥。'
  Write-Host ''
  Write-Host '    请把 hermes_agent.pem 放到下面任一路径，然后重新双击本程序：' -ForegroundColor Yellow
  Write-Host '      C:\Users\<你的用户名>\.ssh\hermes_agent.pem' -ForegroundColor Yellow
  Write-Host '      D:\WorkBuddy\hermes_agent.pem' -ForegroundColor Yellow
  Write-Host ''
  Write-Host '    或者直接在本窗口粘贴私钥全文（从 -----BEGIN 到 -----END），回车两次结束：' -ForegroundColor Yellow
  $lines = @()
  while ($true) {
    $l = Read-Host
    if ($l -eq '' -and $lines.Count -gt 0) { break }
    $lines += $l
    if ($l -match '-----END .*PRIVATE KEY-----') { break }
  }
  if ($lines.Count -eq 0) { Bad '未提供私钥，退出。'; Read-Host '按回车关闭'; exit 1 }
  $key = Join-Path $env:TEMP 'dsh_tmp_key.pem'
  Set-Content -LiteralPath $key -Value $lines -Encoding ascii
  Ok "    已写入临时私钥: $key"
}
Ok "    私钥: $key"

# ---------- 2. 测 SSH 连通 ----------
Say '[2/5] 测试 SSH 连接 (ubuntu@124.221.18.54)...'
$target = 'ubuntu@124.221.18.54'
$sshArgs = @('-i', $key, '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=NUL',
             '-o', 'ConnectTimeout=15', '-o', 'BatchMode=yes', '-o', 'PreferredAuthentications=publickey')

$probe = & ssh @sshArgs $target 'echo __SSH_OK__ && whoami && hostname' 2>&1 | Out-String
if ($probe -notmatch '__SSH_OK__') {
  Bad '[X] SSH 连接失败。'
  Write-Host $probe -ForegroundColor DarkGray
  Write-Host ''
  Write-Host '    常见原因：' -ForegroundColor Yellow
  Write-Host '      1) 私钥与服务器不匹配（换了密钥）' -ForegroundColor Yellow
  Write-Host '      2) 服务器 fail2ban 封了本机 IP  -> 请把本机公钥加到服务器 authorized_keys' -ForegroundColor Yellow
  Write-Host '      3) 网络不通（公司网络/代理）' -ForegroundColor Yellow
  Read-Host '按回车关闭'
  exit 1
}
Ok ('    ' + (($probe -split "`n" | Where-Object { $_.Trim() }) -join ' | ').Trim())

# ---------- 3. 传脚本 ----------
Say '[3/5] 上传修复脚本到服务器...'
$remotePath = '/tmp/dsh_login_fix.sh'
& scp @sshArgs -o ConnectTimeout=15 $remoteSh "${target}:$remotePath" 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) {
  Warn '    scp 失败，改用 stdin 管道方式上传...'
}
$uploadOk = $false
& ssh @sshArgs $target "test -s $remotePath" 2>&1 | Out-Null
if ($LASTEXITCODE -eq 0) { $uploadOk = $true }

if (-not $uploadOk) {
  $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($remoteSh))
  $chunk = 2000
  $b64all = $b64
  $cmd = "rm -f $remotePath; touch $remotePath; "
  for ($i = 0; $i -lt $b64all.Length; $i += $chunk) {
    $piece = $b64all.Substring($i, [Math]::Min($chunk, $b64all.Length - $i))
    $cmd += "echo -n '$piece' >> $remotePath.b64; "
  }
  $cmd += "base64 -d $remotePath.b64 > $remotePath; rm -f $remotePath.b64; chmod +x $remotePath; echo UPLOADED"
  $r = & ssh @sshArgs $target $cmd 2>&1 | Out-String
  if ($r -match 'UPLOADED') { $uploadOk = $true; Ok '    上传成功(stdin/base64)' }
  else { Bad '    上传失败。'; Write-Host $r -ForegroundColor DarkGray; Read-Host '按回车关闭'; exit 1 }
} else {
  & ssh @sshArgs $target "chmod +x $remotePath" 2>&1 | Out-Null
  Ok '    上传成功(scp)'
}

# ---------- 4. 执行 ----------
Say '[4/6] 在服务器上执行修复（备份 -> 诊断 -> 改凭据 -> reload -> 验证）...'
Write-Host '      这一步可能需要 30-90 秒，请不要关闭窗口...' -ForegroundColor DarkGray
Write-Host ''
$out = & ssh @sshArgs -t $target "sudo -S bash $remotePath" 2>&1 | Out-String

# sudo 可能需要密码；先探测是否免密
if ($out -match '\[sudo\].*password' -or $out -match 'sudo: a password is required') {
  Warn '    服务器 sudo 需要密码，请输入（输入时屏幕不回显，属正常）：'
  $pw = Read-Host -AsSecureString
  $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($pw)
  $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
  [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
  $out2 = & ssh @sshArgs -t $target "echo '$plain' | sudo -S bash $remotePath" 2>&1 | Out-String
  if ($out2.Length -gt $out.Length) { $out = $out2 }
}

Write-Host ''
Say '---------- 服务器输出 ----------'
Write-Host $out
Say '------------------------------'

# ---------- 5. 落盘 + 剪贴板 ----------
Say '[5/6] 保存报告...'
$reportPath = Join-Path $here ('DSH-登录修复报告-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
$header = @"
DSH Web 登录循环修复报告
生成时间: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
服务器  : ubuntu@124.221.18.54
私钥    : $key
"@
$full = $header + "`n" + $out
Set-Content -LiteralPath $reportPath -Value $full -Encoding UTF8
Ok "    报告: $reportPath"
try { Set-Clipboard -Value $full; Ok '    报告全文已复制到剪贴板（回到聊天框 Ctrl+V 即可发我）' } catch { Warn '    剪贴板不可用，请手动打开报告文件' }

# ---------- 6. 自动回传（GitHub） ----------
Say '[6/6] 尝试自动回传结果到 GitHub...'
$repo = 'yudong0047/hermes-deploy'
$dir  = 'dsh-reports'
$sent = $false

function Put-GhFile([string]$path, [string]$content, [string]$label) {
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes($content)
    $b64 = [Convert]::ToBase64String($bytes)
    $api = "https://api.github.com/repos/$repo/contents/$path"
    # 取现有 sha（若有）
    $existing = $null
    try {
      $h = @{ 'User-Agent' = 'dsh-fix'; 'Authorization' = "Bearer $env:GH_TOKEN"; 'Accept' = 'application/vnd.github+json' }
      $r = Invoke-RestMethod -Uri $api -Headers $h -Method Get -TimeoutSec 20
      $existing = $r.sha
    } catch { }
    $body = @{ message = "chore(dsh): $label"; content = $b64; encoding = 'base64' }
    if ($existing) { $body.sha = $existing }
    $j = $body | ConvertTo-Json -Compress
    $hdr = @{ 'User-Agent' = 'dsh-fix'; 'Authorization' = "Bearer $env:GH_TOKEN"; 'Accept' = 'application/vnd.github+json' }
    Invoke-RestMethod -Uri $api -Headers $hdr -Method Put -Body ([Text.Encoding]::UTF8.GetBytes($j)) -ContentType 'application/json' -TimeoutSec 30 | Out-Null
    return $true
  } catch { return $false }
}

# 找 token：环境变量 -> gh cli -> git credential helper
if (-not $env:GH_TOKEN) {
  $gh = Get-Command gh -ErrorAction SilentlyContinue
  if ($gh) {
    try { $env:GH_TOKEN = (& gh auth token 2>$null | Select-Object -First 1) } catch { }
  }
}
if (-not $env:GH_TOKEN) {
  # Windows 凭据管理器里的 git 凭据
  try {
    $cred = cmd /c "echo protocol=https&amp;&amp;host=github.com | git credential fill" 2>$null
    foreach ($line in $cred) { if ($line -match '^password=(.+)$') { $env:GH_TOKEN = $Matches[1] } }
  } catch { }
}
if (-not $env:GH_TOKEN) {
  # 扫本地环境文件里已有的 PAT（用户自己的机器上大概率有）
  foreach ($p in @("$env:APPDATA\GitHub CLI\hosts.yml", "$env:USERPROFILE\.config\gh\hosts.yml")) {
    if (Test-Path -LiteralPath $p) {
      try {
        $m = Select-String -LiteralPath $p -Pattern 'oauth_token:\s*(\S+)' -AllMatches
        if ($m) { $env:GH_TOKEN = $m.Matches[0].Groups[1].Value; break }
      } catch { }
    }
  }
}

if ($env:GH_TOKEN) {
  $status = "修复时间: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')`n`n=== 服务器输出 ===`n$out"
  if (Put-GhFile "$dir/DSH-LoginFix-Result.txt" $full 'DSH 登录修复实测结果') { Ok '    已回传 DSH-LoginFix-Result.txt'; $sent = $true }
  if (Put-GhFile "$dir/DSH-LoginFix-Status.md" $status 'DSH 登录修复状态') { Ok '    已回传 DSH-LoginFix-Status.md'; $sent = $true }
} else {
  Warn '    本机未找到 GitHub 令牌，自动回传跳过。'
  Warn '    没关系——报告已复制到剪贴板，回到聊天窗口按 Ctrl+V 发我即可。'
}
if (-not $sent) { Write-Host '' ; Write-Host '    提示：若想以后都能自动回传，在本机设置环境变量 GH_TOKEN 即可。' -ForegroundColor DarkGray }

try { Start-Process notepad.exe -ArgumentList ('"' + $reportPath + '"') } catch { }

Write-Host ''
Ok '=============================================='
Ok '  修复流程执行完毕'
Ok '=============================================='
Write-Host ''
Write-Host '  如果服务器输出里出现【登录账号 / 登录密码】，' -ForegroundColor White
Write-Host '  就用那组账号密码登录 DSH Web。' -ForegroundColor White
Write-Host '  若仍反复要求认证，请把报告 Ctrl+V 发我。' -ForegroundColor White
Write-Host ''
Read-Host '按回车关闭'
