# SafeLedger 공개 주소 읽기 전용 점검 (2026-12-07) · 5분 간격 72회(6시간) · GET만 · 결과는 같은 폴더 CSV
param([int]$Rounds = 72, [int]$IntervalSec = 300)
$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$csv = Join-Path $dir ('safeledger_public_watch_' + (Get-Date -Format 'yyyyMMdd_HHmm') + '.csv')
'round,ts_kst,ts_utc,target,http,ms,detail' | Out-File -FilePath $csv -Encoding utf8
$targets = @('https://safeledger.kr/', 'https://www.safeledger.kr/', 'https://safeledger.kr/api/build', 'https://safeledger.kr/api/actuator/health')
for ($i = 1; $i -le $Rounds; $i++) {
  $t0 = Get-Date
  foreach ($u in $targets) {
    $now = Get-Date; $sw = [Diagnostics.Stopwatch]::StartNew(); $code = 0; $detail = ''
    try {
      $r = Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 20 -MaximumRedirection 0 -Headers @{ 'Cache-Control' = 'no-cache' }
      $code = [int]$r.StatusCode
      if ($u -like '*api/build') { $j = $r.Content | ConvertFrom-Json; $detail = "rev=$($j.rev) bootedAt=$($j.bootedAt)" }
      elseif ($u -like '*health') { if ($r.RawContent -match '"status":"(\w+)"') { $detail = "status=$($Matches[1])" } else { $detail = 'status=?' } }
      else { $detail = "bytes=$($r.RawContentLength)" }
    } catch {
      if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } else { $code = -1 }
      $detail = ($_.Exception.Message -replace '[\r\n,]', ' ')
    }
    $sw.Stop()
    "$i,$($now.ToString('yyyy-MM-dd HH:mm:ss')),$($now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')),$u,$code,$($sw.ElapsedMilliseconds),$detail" | Out-File -FilePath $csv -Append -Encoding utf8
  }
  if ($i -lt $Rounds) { $left = $IntervalSec - ((Get-Date) - $t0).TotalSeconds; if ($left -gt 0) { Start-Sleep -Seconds ([int]$left) } }
}
"done $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Out-File -FilePath ($csv + '.done') -Encoding utf8
