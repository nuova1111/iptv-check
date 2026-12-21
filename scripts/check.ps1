# IPTV source daily checker (GitHub Actions, pwsh 7 / ubuntu)
# 1) download public m3u lists  2) parse + dedupe  3) live-test every url
# 4) write output/all.m3u (all playable) + output/curated.m3u (CCTV/卫视/港澳/台湾/国际) + output/summary.md

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$repoRoot = Split-Path -Parent $PSScriptRoot
$outDir = Join-Path $repoRoot 'output'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$UA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 15_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.4 Mobile/15E148 Safari/604.1'
$Throttle = 40
$TimeoutSec = 10

$sources = @(
  @{ n = 'iptvorg-cn';   u = 'https://iptv-org.github.io/iptv/countries/cn.m3u' },
  @{ n = 'iptvorg-hk';   u = 'https://iptv-org.github.io/iptv/countries/hk.m3u' },
  @{ n = 'iptvorg-tw';   u = 'https://iptv-org.github.io/iptv/countries/tw.m3u' },
  @{ n = 'iptvorg-zho';  u = 'https://iptv-org.github.io/iptv/languages/zho.m3u' },
  @{ n = 'iptvorg-news'; u = 'https://iptv-org.github.io/iptv/categories/news.m3u' },
  @{ n = 'vbskycn';      u = 'https://raw.githubusercontent.com/vbskycn/iptv/master/tv/iptv4.m3u' },
  @{ n = 'guovin';       u = 'https://raw.githubusercontent.com/Guovin/iptv-api/gd/output/result.m3u' },
  @{ n = 'ccsh';         u = 'https://raw.githubusercontent.com/CCSH/IPTV/refs/heads/main/live.m3u' },
  @{ n = 'yang1989';     u = 'https://raw.githubusercontent.com/YanG-1989/m3u/main/Gather.m3u' },
  @{ n = 'fanmingming';  u = 'https://live.fanmingming.com/tv/m3u/ipv6.m3u' }
)

function Get-Text([string]$url) {
  try {
    $r = Invoke-WebRequest -Uri $url -UserAgent $UA -TimeoutSec 40 -MaximumRedirection 5
    if ($r.Content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($r.Content) }
    return [string]$r.Content
  } catch {
    Write-Host ('  download failed: ' + $url + ' -> ' + $_.Exception.Message)
    return ''
  }
}

function Parse-M3U([string]$text) {
  $items = New-Object System.Collections.ArrayList
  $pending = $null
  foreach ($line in ([regex]::Split($text, '\r?\n'))) {
    $t = $line.Trim()
    if ($t -eq '') { continue }
    if ($t.StartsWith('#EXTINF')) {
      $name = ''
      $group = ''
      $logo = ''
      $idx = $t.LastIndexOf(',')
      if ($idx -ge 0) { $name = $t.Substring($idx + 1).Trim() }
      $m = [regex]::Match($t, 'group-title="([^"]*)"')
      if ($m.Success) { $group = $m.Groups[1].Value }
      $m2 = [regex]::Match($t, 'tvg-logo="([^"]*)"')
      if ($m2.Success) { $logo = $m2.Groups[1].Value }
      $pending = [pscustomobject]@{ Name = $name; Group = $group; Logo = $logo }
      continue
    }
    if ($t.StartsWith('#')) { continue }
    if ($pending) {
      [void]$items.Add([pscustomobject]@{ Name = $pending.Name; Group = $pending.Group; Logo = $pending.Logo; Url = $t })
      $pending = $null
    }
  }
  return $items
}

Write-Host '=== 1. collect ==='
$seen = New-Object 'System.Collections.Generic.HashSet[string]'
$cands = New-Object System.Collections.ArrayList
$srcStat = @{}
foreach ($s in $sources) {
  $txt = Get-Text $s.u
  $parsed = @(Parse-M3U $txt)
  $add = 0
  foreach ($p in $parsed) {
    if (-not $p.Url) { continue }
    if ($p.Url -notmatch '^https?://') { continue }
    if ($p.Url -match '\.php\?|live\.iill\.top|/douyu\.php|plugin://') { continue }
    if (-not $seen.Add($p.Url)) { continue }
    [void]$cands.Add([pscustomobject]@{ Name = $p.Name; Group = $p.Group; Logo = $p.Logo; Url = $p.Url; Src = $s.n })
    $add++
  }
  $srcStat[$s.n] = [pscustomobject]@{ parsed = $parsed.Count; added = $add }
  Write-Host ('{0,-14} parsed={1,6}  new={2,6}' -f $s.n, $parsed.Count, $add)
}
Write-Host ('total candidates: ' + $cands.Count)

Write-Host '=== 2. live test ==='
$results = @($cands | ForEach-Object -ThrottleLimit $Throttle -Parallel {
  $ua = $using:UA
  $to = $using:TimeoutSec
  $client = [System.Net.Http.HttpClient]::new()
  $client.Timeout = [TimeSpan]::FromSeconds($to)

  function Resolve-Ref([string]$base, [string]$rel) {
    if ($rel -match '^https?://') { return $rel }
    try { return ([Uri]::new([Uri]$base, $rel)).AbsoluteUri } catch { return $rel }
  }

  function Get-Head([string]$u) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
      $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $u)
      [void]$req.Headers.TryAddWithoutValidation('User-Agent', $ua)
      [void]$req.Headers.TryAddWithoutValidation('Range', 'bytes=0-2047')
      [void]$req.Headers.TryAddWithoutValidation('Accept', '*/*')
      $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
      $code = [int]$resp.StatusCode
      $ct = ''
      if ($resp.Content.Headers.ContentType) { $ct = [string]$resp.Content.Headers.ContentType }
      $body = ''
      if ($code -eq 200 -or $code -eq 206) {
        $st = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $buf = New-Object byte[] 2048
        $n = $st.ReadAsync($buf, 0, 2048).GetAwaiter().GetResult()
        if ($n -gt 0) { $body = [Text.Encoding]::UTF8.GetString($buf, 0, $n) }
        $st.Dispose()
      }
      $resp.Dispose()
      return [pscustomobject]@{ Code = $code; Type = $ct; Body = $body; Ms = [int]$sw.ElapsedMilliseconds }
    } catch {
      return [pscustomobject]@{ Code = -1; Type = ''; Body = ''; Ms = [int]$sw.ElapsedMilliseconds }
    }
  }

  $it = $_
  $ok = $false
  $res = ''
  $final = $it.Url
  $r = Get-Head $it.Url
  $ms = $r.Ms
  if ($r.Code -eq 200 -or $r.Code -eq 206) {
    if ($r.Body -match '#EXTM3U') {
      if ($r.Body -match 'RESOLUTION=(\d+x\d+)') { $res = $Matches[1] }
      if ($r.Body -match '#EXT-X-STREAM-INF') {
        $child = ''
        $ls = [regex]::Split($r.Body, '\r?\n')
        for ($i = 0; $i -lt $ls.Count; $i++) {
          if ($ls[$i] -match '#EXT-X-STREAM-INF') {
            for ($j = $i + 1; $j -lt $ls.Count; $j++) {
              $c = $ls[$j].Trim()
              if ($c -ne '' -and -not $c.StartsWith('#')) { $child = $c; break }
            }
            break
          }
        }
        if ($child -ne '') {
          $final = Resolve-Ref $it.Url $child
          $r2 = Get-Head $final
          $ms = $r.Ms + $r2.Ms
          if ($r2.Code -eq 200 -or $r2.Code -eq 206) {
            $ok = $true
            if ($r2.Body -match 'RESOLUTION=(\d+x\d+)') { $res = $Matches[1] }
          }
        } else {
          $ok = $true
        }
      } else {
        $ok = $true
      }
    } elseif ($r.Type -match 'video|mpegurl|octet-stream|mp2t|mp4') {
      $ok = $true
    }
  }
  [pscustomobject]@{
    Name = $it.Name; Group = $it.Group; Logo = $it.Logo; Src = $it.Src
    Url = $final; Orig = $it.Url; Ok = $ok; Code = $r.Code; Res = $res; Ms = $ms
  }
})
$okItems = @($results | Where-Object { $_.Ok -eq $true } | Sort-Object -Property Ms)
Write-Host ('tested=' + $results.Count + '  playable=' + $okItems.Count)

Write-Host '=== 3. build m3u ==='
function Clean-Name([string]$n) {
  if (-not $n) { return '未命名' }
  $t = [regex]::Replace($n, '[\(\（\[【].*?[\)\）\]】]', '')
  $t = [regex]::Replace($t, '[_\-]\s*[0-9]+\s*$', '')
  $t = $t.Trim()
  if ($t -eq '') { return '未命名' }
  return $t
}

function Get-CuratedGroup([string]$name, [string]$group) {
  $s = $name + ' ' + $group
  if ($s -match 'CCTV|cctv|央视|中央电视') { return '央视' }
  if ($s -match '卫视') { return '卫视' }
  if ($s -match '台湾|台灣|中天|民視|民视|東森|东森|三立|台視|台视|中視|中视|華視|华视|公視|公视|非凡|年代|緯來|纬来|TVBS|八大|龍華|龙华|靖天|寰宇|高點|高点|大愛|大爱|鏡電視|镜电视|好消息|華藏|新唐人|希望之聲|中廣') { return '台湾' }
  if ($s -match '香港|澳门|澳門|港澳|凤凰|鳳凰|翡翠|明珠|TVB|无綫|無綫|无线|ViuTV|HOY|Now|澳视|澳視|莲花|蓮花|港台|有線|有线|大公文匯|RTHK|港台電視') { return '港澳' }
  if ($s -match 'CNN|BBC|NHK|KBS|ABC|CBS|NBC|FOX|Sky News|Al Jazeera|DW|France 24|Bloomberg|CNBC|Discovery|National Geographic|CNA|Channel NewsAsia') { return '国际' }
  return ''
}

function Write-M3U($list, [string]$path) {
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('#EXTM3U')
  foreach ($it in $list) {
    $attrs = ''
    if ($it.Logo) { $attrs = $attrs + ' tvg-logo="' + $it.Logo + '"' }
    $attrs = $attrs + ' group-title="' + $it.G + '"'
    [void]$sb.AppendLine('#EXTINF:-1' + $attrs + ',' + $it.N)
    [void]$sb.AppendLine($it.U)
  }
  [IO.File]::WriteAllText($path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
}

# all
$allList = @()
$seenUrl = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($r0 in $okItems) {
  if (-not $seenUrl.Add($r0.Url)) { continue }
  $g = $r0.Group
  if (-not $g) { $g = '未分组' }
  $allList += [pscustomobject]@{ N = (Clean-Name $r0.Name); G = $g; U = $r0.Url; Logo = $r0.Logo }
}
Write-M3U $allList (Join-Path $outDir 'all.m3u')

# curated
$order = @('央视', '卫视', '港澳', '台湾', '国际')
$bucket = @{}
foreach ($r0 in $okItems) {
  $n = Clean-Name $r0.Name
  $g = Get-CuratedGroup $n $r0.Group
  if (-not $g) { continue }
  if (-not $bucket.ContainsKey($g)) { $bucket[$g] = New-Object System.Collections.ArrayList }
  $dup = $false
  foreach ($e in $bucket[$g]) { if ($e.N -eq $n) { $dup = $true; break } }
  if ($dup) { continue }
  [void]$bucket[$g].Add([pscustomobject]@{ N = $n; G = $g; U = $r0.Url; Logo = $r0.Logo })
}
$curList = @()
foreach ($g in $order) {
  if ($bucket.ContainsKey($g)) { $curList += $bucket[$g] }
}
Write-M3U $curList (Join-Path $outDir 'curated.m3u')
Write-Host ('curated channels: ' + $curList.Count)

# fast: 只留 2000ms 内应答的源，同频道取最快一条
$fastList = @()
$fastSeen = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($r0 in $okItems) {
  if ($r0.Ms -gt 2000) { continue }
  $n = Clean-Name $r0.Name
  $g = Get-CuratedGroup $n $r0.Group
  if (-not $g) { continue }
  if (-not $fastSeen.Add($n)) { continue }
  $fastList += [pscustomobject]@{ N = $n; G = $g; U = $r0.Url; Logo = $r0.Logo }
}
Write-M3U $fastList (Join-Path $outDir 'fast.m3u')
Write-Host ('fast channels (<=2000ms): ' + $fastList.Count)

$msAll = @($okItems | ForEach-Object { [int]$_.Ms } | Sort-Object)
$p50 = 0
$p90 = 0
if ($msAll.Count -gt 0) {
  $p50 = $msAll[[int]($msAll.Count * 0.5)]
  $p90 = $msAll[[int]($msAll.Count * 0.9)]
}
Write-Host ('latency p50=' + $p50 + 'ms  p90=' + $p90 + 'ms')

Write-Host '=== 4. summary ==='
$now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm') + ' UTC'
$sb2 = New-Object System.Text.StringBuilder
[void]$sb2.AppendLine('# IPTV check summary')
[void]$sb2.AppendLine('')
[void]$sb2.AppendLine('- run at: ' + $now)
[void]$sb2.AppendLine('- candidates tested: ' + $results.Count)
[void]$sb2.AppendLine('- playable: ' + $okItems.Count)
[void]$sb2.AppendLine('- all.m3u channels: ' + $allList.Count)
[void]$sb2.AppendLine('- curated.m3u channels: ' + $curList.Count)
[void]$sb2.AppendLine('- fast.m3u channels (<=2000ms): ' + $fastList.Count)
[void]$sb2.AppendLine('- latency of playable sources: p50 ' + $p50 + ' ms / p90 ' + $p90 + ' ms')
[void]$sb2.AppendLine('')
[void]$sb2.AppendLine('| source | parsed | new urls | playable |')
[void]$sb2.AppendLine('| --- | --- | --- | --- |')
foreach ($s in $sources) {
  $st = $srcStat[$s.n]
  $okc = @($okItems | Where-Object { $_.Src -eq $s.n }).Count
  [void]$sb2.AppendLine('| ' + $s.n + ' | ' + $st.parsed + ' | ' + $st.added + ' | ' + $okc + ' |')
}
[void]$sb2.AppendLine('')
[void]$sb2.AppendLine('Subscription (APTV / Kodi IPTV Simple Client):')
[void]$sb2.AppendLine('')
[void]$sb2.AppendLine('    https://raw.githubusercontent.com/nuova1111/iptv-check/main/output/fast.m3u')
[void]$sb2.AppendLine('    https://raw.githubusercontent.com/nuova1111/iptv-check/main/output/curated.m3u')
[void]$sb2.AppendLine('    https://raw.githubusercontent.com/nuova1111/iptv-check/main/output/all.m3u')
[IO.File]::WriteAllText((Join-Path $outDir 'summary.md'), $sb2.ToString(), (New-Object System.Text.UTF8Encoding($false)))

Write-Host 'done'
