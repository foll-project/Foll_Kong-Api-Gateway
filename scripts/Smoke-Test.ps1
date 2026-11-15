param([switch]$StartServices, [string]$GatewayUrl = 'http://localhost:8000')
$ErrorActionPreference = 'Stop'
$taskGatewayRoot = Split-Path -Parent $PSScriptRoot
$taskRoot = Split-Path -Parent $taskGatewayRoot
$taskProcesses = [Collections.Generic.List[object]]::new()
$taskOrigin = 'http://localhost:5173'
$taskChecks = 0

function Assert-TaskCondition([bool]$Condition, [string]$Description) {
    if (-not $Condition) { throw "FAIL: $Description" }
    $script:taskChecks++
    Write-Output "PASS: $Description"
}

function Invoke-TaskRequest([string]$Path, [string]$Method = 'Get', [hashtable]$Headers = @{}, [string]$Body = '') {
    $taskArguments = @{ Uri = $GatewayUrl.TrimEnd('/') + $Path; Method = $Method; Headers = $Headers; TimeoutSec = 15; UseBasicParsing = $true }
    if ($Body) { $taskArguments.Body = $Body; $taskArguments.ContentType = 'application/json' }
    try {
        $taskResponse = Invoke-WebRequest @taskArguments
        return [pscustomobject]@{ Status = [int]$taskResponse.StatusCode; Headers = $taskResponse.Headers; Content = $taskResponse.Content }
    } catch {
        $taskResponse = $_.Exception.Response
        if (-not $taskResponse) { throw }
        return [pscustomobject]@{ Status = [int]$taskResponse.StatusCode; Headers = $taskResponse.Headers; Content = '' }
    }
}

function Test-TaskPort([int]$Port) {
    $taskClient = [Net.Sockets.TcpClient]::new()
    try { return $taskClient.ConnectAsync('127.0.0.1', $Port).Wait(250) -and $taskClient.Connected }
    catch { return $false }
    finally { $taskClient.Dispose() }
}

function New-TaskJwt {
    function ConvertTo-TaskBase64Url([byte[]]$Value) { [Convert]::ToBase64String($Value).TrimEnd('=').Replace('+','-').Replace('/','_') }
    $taskConfig = [IO.File]::ReadAllText((Join-Path $taskRoot 'Foll_Microservicio-IAM/appsettings.json')) | ConvertFrom-Json
    $taskHeader = ConvertTo-TaskBase64Url ([Text.Encoding]::UTF8.GetBytes('{"alg":"HS256","typ":"JWT"}'))
    $taskPayload = ConvertTo-TaskBase64Url ([Text.Encoding]::UTF8.GetBytes(('{"userId":"7","firstName":"Gateway","lastName":"Smoke","exp":' + [DateTimeOffset]::UtcNow.AddMinutes(5).ToUnixTimeSeconds() + '}')))
    $taskHmac = [Security.Cryptography.HMACSHA256]::new([Text.Encoding]::ASCII.GetBytes($taskConfig.JwtSettings.Secret))
    try { $taskSignature = ConvertTo-TaskBase64Url ($taskHmac.ComputeHash([Text.Encoding]::ASCII.GetBytes("$taskHeader.$taskPayload"))) }
    finally { $taskHmac.Dispose() }
    return "$taskHeader.$taskPayload.$taskSignature"
}

try {
    $taskServices = @(
        @{ Name = 'IAM'; Port = 5047; Dll = 'bin/Debug/net8.0/Foll-IAM.dll' },
        @{ Name = 'Care'; Port = 5245; Dll = 'bin/Debug/net8.0/Foll-Care.dll' },
        @{ Name = 'EmergencyAnalytics'; Port = 5255; Dll = 'bin/Debug/net10.0/Foll-EmergencyAnalytics.dll' },
        @{ Name = 'DeviceManagment'; Port = 5256; Dll = 'bin/Debug/net10.0/Foll-DeviceManagment.dll' },
        @{ Name = 'NotificationCommunication'; Port = 5257; Dll = 'bin/Debug/net10.0/Foll-NotificationCommunication.dll' }
    )
    foreach ($taskService in $taskServices) {
        if (Test-TaskPort $taskService.Port) { continue }
        if (-not $StartServices) { throw "No responde $($taskService.Name). Ejecute su perfil http o use -StartServices para una prueba temporal sin workers." }
        $taskDirectory = Join-Path $taskRoot ('Foll_Microservicio-' + $taskService.Name)
        $taskDll = Join-Path $taskDirectory $taskService.Dll
        if (-not (Test-Path -LiteralPath $taskDll)) { throw "Compile $($taskService.Name) antes de ejecutar esta prueba." }
        $taskLogDirectory = Join-Path $PSScriptRoot '.smoke-logs'
        $null = New-Item -ItemType Directory -Force -Path $taskLogDirectory
        $taskLog = Join-Path $taskLogDirectory ($taskService.Name + '-' + [guid]::NewGuid().ToString('N') + '.log')
        $taskErrorLog = $taskLog + '.err'
        $taskArgs = @('"' + $taskDll + '"', "--urls=http://localhost:$($taskService.Port)", '--environment=Development',
            '--IntegrationMessaging:Enabled=false', '--IntegrationConsumers:Enabled=false', '--Outbox:Enabled=false',
            '--Inbox:Enabled=false', '--Telemetry:Enabled=false', '--Mqtt:Enabled=false', '--DeviceMonitoring:Enabled=false',
            '--EmergencyAnalyticsMqtt:Enabled=false', '--ApplyMigrationsOnStartup=false', '--Swagger:Enabled=true')
        $taskProcess = Start-Process -FilePath dotnet -ArgumentList $taskArgs -WorkingDirectory $taskDirectory -WindowStyle Hidden `
            -RedirectStandardOutput $taskLog -RedirectStandardError $taskErrorLog -PassThru
        $taskProcesses.Add([pscustomobject]@{ Process = $taskProcess; Log = $taskLog; ErrorLog = $taskErrorLog })
        $taskReady = $false
        for ($taskAttempt = 0; $taskAttempt -lt 80; $taskAttempt++) {
            if ($taskProcess.HasExited) { throw "$($taskService.Name) terminó antes de iniciar." }
            if (Test-TaskPort $taskService.Port) { $taskReady = $true; break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $taskReady) { throw "No inició $($taskService.Name)." }
    }

    $taskProtected = @('/api/iam/users/1', '/api/care/patients/1', '/api/patients/1/caregivers/qr', '/api/devices/1/status',
        '/api/emergency/incidents/1', '/api/notifications', '/api/device-managment/debug/events')
    foreach ($taskPath in $taskProtected) {
        $taskMethod = if ($taskPath.EndsWith('/qr')) { 'Post' } else { 'Get' }
        $taskResponse = Invoke-TaskRequest $taskPath $taskMethod
        Assert-TaskCondition ($taskResponse.Status -eq 401) "Ruta pública protegida y alcanzable: $taskPath"
    }

    foreach ($taskOriginCase in @('http://localhost:5173','http://127.0.0.1:5173','http://localhost:3000','http://127.0.0.1:3000',
        'http://localhost:4200','http://127.0.0.1:4200','https://foll-frontend.vercel.app')) {
        $taskResponse = Invoke-TaskRequest '/api/iam/auth/login' 'Options' @{ Origin = $taskOriginCase; 'Access-Control-Request-Method' = 'POST'; 'Access-Control-Request-Headers' = 'authorization,content-type' }
        Assert-TaskCondition ($taskResponse.Status -ge 200 -and $taskResponse.Status -lt 300 -and $taskResponse.Headers['Access-Control-Allow-Origin'] -eq $taskOriginCase `
            -and $taskResponse.Headers['Access-Control-Allow-Credentials'] -eq 'true') "Preflight CORS: $taskOriginCase"
    }
    $taskResponse = Invoke-TaskRequest '/api/iam/auth/login' 'Options' @{ Origin = 'https://unapproved.invalid'; 'Access-Control-Request-Method' = 'POST' }
    Assert-TaskCondition (-not $taskResponse.Headers['Access-Control-Allow-Origin']) 'CORS no autoriza un origen fuera de la lista'

    foreach ($taskPath in @('/internal/patients/1/emergency-access','/internal/devices/1/assignment',
        '/internal/emergency/incidents/by-key/00000000-0000-0000-0000-000000000001','/internal/iam/users/1/notification-recipient',
        '/health/live','/swagger/v1/swagger.json')) {
        Assert-TaskCondition ((Invoke-TaskRequest $taskPath).Status -eq 404) "Ruta interna o de infraestructura no publicada: $taskPath"
    }
    Assert-TaskCondition ((Invoke-TaskRequest '/api/iam/auth/login' 'Post' @{} '{').Status -eq 400) 'Login llega a IAM conservando el cuerpo HTTP'

    $taskJwt = New-TaskJwt
    $taskHeaders = @{ Authorization = 'Bearer ' + $taskJwt; Origin = $taskOrigin }
    $taskResponse = Invoke-TaskRequest '/api/care/patients/-1' 'Get' $taskHeaders
    Assert-TaskCondition ($taskResponse.Status -eq 404) 'Kong reenvía el JWT validado a Care'
    $taskResponse = Invoke-TaskRequest '/api/emergency/incidents/active/patient/-1' 'Get' $taskHeaders
    Assert-TaskCondition ($taskResponse.Status -eq 400) 'Kong reenvía el JWT validado a Emergency'
    $taskResponse = Invoke-TaskRequest '/api/devices/patient/-1' 'Get' $taskHeaders
    Assert-TaskCondition ($taskResponse.Status -eq 400) 'Kong reenvía el JWT validado a Devices'
    $taskResponse = Invoke-TaskRequest '/api/notifications/-1' 'Get' $taskHeaders
    Assert-TaskCondition ($taskResponse.Status -eq 404) 'Kong reenvía el JWT validado a Notifications'
    Assert-TaskCondition ($taskResponse.Headers['Access-Control-Allow-Origin'] -eq $taskOrigin) 'CORS de la respuesta autenticada no duplica el origen'
    $taskResponse = Invoke-TaskRequest '/api/emergency/public-location/gateway-smoke-invalid-token'
    Assert-TaskCondition ($taskResponse.Status -eq 404) 'Ubicación pública llega a Notifications sin exigir JWT de usuario'

    Assert-TaskCondition ((Invoke-TaskRequest '/hubs/notifications/negotiate?negotiateVersion=1' 'Post').Status -eq 401) 'SignalR rechaza conexiones sin JWT'
    $taskResponse = Invoke-TaskRequest '/hubs/notifications/negotiate' 'Options' @{ Origin = $taskOrigin; 'Access-Control-Request-Method' = 'POST'; 'Access-Control-Request-Headers' = 'authorization,x-signalr-user-agent' }
    Assert-TaskCondition ($taskResponse.Status -ge 200 -and $taskResponse.Status -lt 300 `
        -and $taskResponse.Headers['Access-Control-Allow-Headers'] -match 'X-SignalR-User-Agent') 'Preflight de SignalR permite sus encabezados'
    $taskNegotiation = Invoke-TaskRequest '/hubs/notifications/negotiate?negotiateVersion=1' 'Post' $taskHeaders
    Assert-TaskCondition ($taskNegotiation.Status -eq 200) 'SignalR negocia por el gateway con JWT'
    $taskNegotiationBody = $taskNegotiation.Content | ConvertFrom-Json
    $taskWebSocketBase = $GatewayUrl.TrimEnd('/') -replace '^http', 'ws'
    $taskSocket = [Net.WebSockets.ClientWebSocket]::new()
    $taskCancel = [Threading.CancellationTokenSource]::new(10000)
    try {
        $taskSocket.Options.SetRequestHeader('Origin', $taskOrigin)
        $taskSocket.ConnectAsync([Uri]("$taskWebSocketBase/hubs/notifications?id=" + [Uri]::EscapeDataString($taskNegotiationBody.connectionToken) `
            + '&access_token=' + [Uri]::EscapeDataString($taskJwt)), $taskCancel.Token).GetAwaiter().GetResult() | Out-Null
        $taskHandshake = [Text.Encoding]::UTF8.GetBytes('{"protocol":"json","version":1}' + [char]30)
        $taskSocket.SendAsync([ArraySegment[byte]]::new($taskHandshake), [Net.WebSockets.WebSocketMessageType]::Text, $true, $taskCancel.Token).GetAwaiter().GetResult() | Out-Null
        $taskBuffer = [byte[]]::new(1024)
        $taskRead = $taskSocket.ReceiveAsync([ArraySegment[byte]]::new($taskBuffer), $taskCancel.Token).GetAwaiter().GetResult()
        Assert-TaskCondition ([Text.Encoding]::UTF8.GetString($taskBuffer,0,$taskRead.Count).StartsWith('{}')) 'SignalR completa el handshake WebSocket a través de Kong'
    } finally { $taskSocket.Abort(); $taskSocket.Dispose(); $taskCancel.Dispose() }
    $taskConfig = [IO.File]::ReadAllText((Join-Path $taskRoot 'Foll_Microservicio-NotificationCommunication/appsettings.json')) | ConvertFrom-Json
    Assert-TaskCondition ($taskConfig.Notifications.PublicBaseUrl.TrimEnd('/') -eq $GatewayUrl.TrimEnd('/')) 'Los enlaces nuevos de Notifications utilizan la base del gateway'
    Write-Output "$taskChecks comprobaciones correctas. No se procesaron eventos ni se escribieron datos de negocio."
} finally {
    foreach ($taskItem in $taskProcesses) {
        if (-not $taskItem.Process.HasExited) { Stop-Process -Id $taskItem.Process.Id -Force }
        $null = $taskItem.Process.WaitForExit(5000)
        $taskItem.Process.Dispose()
        foreach ($taskLogPath in @($taskItem.Log,$taskItem.ErrorLog)) {
            for ($taskAttempt = 0; $taskAttempt -lt 10; $taskAttempt++) {
                try { Remove-Item -LiteralPath $taskLogPath -ErrorAction Stop; break }
                catch { if (-not (Test-Path -LiteralPath $taskLogPath)) { break }; Start-Sleep -Milliseconds 100 }
            }
        }
    }
}
