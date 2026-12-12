# Local server for the Two Hands shop (no Node/Python needed).
#   powershell -ExecutionPolicy Bypass -File handmade-shop\serve.ps1 [-Port 8765]
#
# Serves the shop's static files and two small endpoints used for order emails:
#   GET  /api/email-status   -> is SMTP configured?
#   POST /api/send-email     -> send one email through the SMTP account in smtp.json
#
# Email setup: copy smtp.example.json to smtp.json (same folder) and fill it in.
# smtp.json is read on every send, so edits apply without restarting. It is never served.
param([int]$Port = 8765)

$root = $PSScriptRoot
$origin = "http://localhost:$Port"
# Only these file types are served, so smtp.json and scripts can never be downloaded.
$types = @{ '.html'='text/html; charset=utf-8'; '.js'='text/javascript'; '.css'='text/css'; '.svg'='image/svg+xml'; '.png'='image/png'; '.jpg'='image/jpeg'; '.ico'='image/x-icon' }
$maxBody = 1MB

function Send-Json($res, [int]$code, $obj) {
  $bytes = [Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Compress))
  $res.StatusCode = $code
  $res.ContentType = 'application/json; charset=utf-8'
  $res.ContentLength64 = $bytes.Length
  $res.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Get-SmtpConfig {
  $p = Join-Path $root 'smtp.json'
  if (-not (Test-Path $p)) { return $null }
  $c = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json
  if (-not $c.host -or -not $c.fromEmail -or -not $c.port) { return $null }
  return $c
}

function Test-Email([string]$s) {
  if (-not $s -or $s.Length -gt 254 -or $s -match '[\r\n,;<>]') { return $false }
  try { $null = [System.Net.Mail.MailAddress]::new($s); return $true } catch { return $false }
}

function Invoke-Api($req, $res, [string]$path) {
  # Block cross-site requests: a page on another site could otherwise make this
  # server send mail from your account. The custom header forces a CORS preflight,
  # which this server never approves.
  $o = $req.Headers['Origin']
  if ($req.Headers['X-TwoHands'] -ne '1' -or ($o -and $o -ne $origin)) {
    Send-Json $res 403 @{ ok = $false; error = 'Forbidden' }; return
  }

  if ($path -eq 'api/email-status' -and $req.HttpMethod -eq 'GET') {
    $c = Get-SmtpConfig
    if ($c) { Send-Json $res 200 @{ configured = $true; from = "$($c.fromName) <$($c.fromEmail)>" } }
    else    { Send-Json $res 200 @{ configured = $false } }
    return
  }

  if ($path -eq 'api/send-email' -and $req.HttpMethod -eq 'POST') {
    if ($req.ContentLength64 -gt $maxBody) { Send-Json $res 413 @{ ok = $false; error = 'The email is too large.' }; return }
    $c = Get-SmtpConfig
    if (-not $c) { Send-Json $res 503 @{ ok = $false; error = 'Email is not set up. Create handmade-shop\smtp.json from smtp.example.json.' }; return }

    $reader = [IO.StreamReader]::new($req.InputStream, [Text.Encoding]::UTF8)
    try { $m = $reader.ReadToEnd() | ConvertFrom-Json } catch { Send-Json $res 400 @{ ok = $false; error = 'The request was not valid JSON.' }; return }
    finally { $reader.Dispose() }

    if (-not (Test-Email $m.to)) { Send-Json $res 400 @{ ok = $false; error = "'$($m.to)' is not a valid email address." }; return }
    if (-not $m.html) { Send-Json $res 400 @{ ok = $false; error = 'The email has no content.' }; return }
    $subject = ([string]$m.subject -replace '[\r\n]+', ' ')
    if ($subject.Length -gt 200) { $subject = $subject.Substring(0, 200) }

    $msg = [System.Net.Mail.MailMessage]::new()
    $client = $null
    try {
      $fromName = if ($c.fromName) { [string]$c.fromName } else { 'Two Hands' }
      $msg.From = [System.Net.Mail.MailAddress]::new([string]$c.fromEmail, $fromName)
      $msg.To.Add([string]$m.to)
      if (Test-Email $m.replyTo) { $msg.ReplyToList.Add([string]$m.replyTo) }
      $msg.Subject = $subject
      $msg.SubjectEncoding = [Text.Encoding]::UTF8
      $msg.BodyEncoding = [Text.Encoding]::UTF8
      $msg.Body = if ($m.text) { [string]$m.text } else { 'Please view this email in an HTML-capable mail app.' }
      $html = [System.Net.Mail.AlternateView]::CreateAlternateViewFromString([string]$m.html, [Text.Encoding]::UTF8, 'text/html')
      $msg.AlternateViews.Add($html)

      $client = [System.Net.Mail.SmtpClient]::new([string]$c.host, [int]$c.port)
      $client.EnableSsl = [bool]$c.useSsl
      $client.Timeout = 20000
      if ($c.username) { $client.Credentials = [System.Net.NetworkCredential]::new([string]$c.username, [string]$c.password) }
      $client.Send($msg)
      Write-Host "Email sent to $($m.to): $subject"
      Send-Json $res 200 @{ ok = $true }
    } catch {
      $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
      Write-Host "Email to $($m.to) failed: $($e.Message)"
      Send-Json $res 502 @{ ok = $false; error = "The mail server didn't accept the email: $($e.Message)" }
    } finally {
      $msg.Dispose(); if ($client) { $client.Dispose() }
    }
    return
  }

  Send-Json $res 404 @{ ok = $false; error = 'Not found' }
}

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("$origin/")
$listener.Start()
Write-Host "Serving $root at $origin/"
if (Get-SmtpConfig) { Write-Host 'Order emails: SMTP is set up.' } else { Write-Host 'Order emails: not set up (no smtp.json). Emails will be saved in the studio outbox but not sent.' }
try {
  while ($listener.IsListening) {
    $ctx = $listener.GetContext()
    $req = $ctx.Request
    $res = $ctx.Response
    try {
      $path = [Uri]::UnescapeDataString($req.Url.AbsolutePath.TrimStart('/'))
      if ($path.StartsWith('api/')) { Invoke-Api $req $res $path; continue }
      if ([string]::IsNullOrEmpty($path)) { $path = 'index.html' }
      $full = [IO.Path]::GetFullPath((Join-Path $root $path))
      $ext = [IO.Path]::GetExtension($full).ToLower()
      if ($full.StartsWith($root) -and $types.ContainsKey($ext) -and (Test-Path $full -PathType Leaf)) {
        $bytes = [IO.File]::ReadAllBytes($full)
        $res.ContentType = $types[$ext]
        $res.ContentLength64 = $bytes.Length
        $res.OutputStream.Write($bytes, 0, $bytes.Length)
      } else { $res.StatusCode = 404 }
    } catch { Write-Host "Request failed: $_"; try { $res.StatusCode = 500 } catch {} }
    finally { $res.Close() }
  }
} finally { $listener.Stop() }
