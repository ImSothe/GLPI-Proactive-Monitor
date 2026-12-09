# Pruebas de punta a punta: ejecuta GlpiMonitor.ps1 completo (proceso aparte, como la tarea programada)
# contra un GLPI falso local (tests/fake_glpi.py, solo 127.0.0.1). Necesita Python 3.
# Escenario: una copia de seguridad desactualizada que luego se recupera.

BeforeAll {
    $agent = (Resolve-Path (Join-Path $PSScriptRoot '..\windows\GlpiMonitor.ps1')).Path
    $engine = (Get-Process -Id $PID).Path   # el mismo motor que ejecuta los tests (5.1 en CI)
    $dir = Join-Path $TestDrive 'agent'
    $cfgPath = Join-Path $dir 'config.json'
    $bkFile = Join-Path $TestDrive 'bk\nightly.bak'
    $reqLog = Join-Path $TestDrive 'requests.jsonl'
    $portFile = Join-Path $TestDrive 'port'
    New-Item -ItemType Directory -Path $dir, (Split-Path $bkFile) -Force | Out-Null
    Set-Content -Path $bkFile -Value 'backup data'
    (Get-Item $bkFile).LastWriteTime = (Get-Date).AddHours(-48)

    $py = Get-Command python, python3 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $py) { throw 'Las pruebas E2E necesitan Python 3 en el PATH' }
    $server = Start-Process -FilePath $py.Source -PassThru -WindowStyle Hidden -ArgumentList @(
        "`"$(Join-Path $PSScriptRoot 'fake_glpi.py')`"", "`"$reqLog`"", "`"$portFile`"")
    for ($i = 0; $i -lt 100 -and -not (Test-Path $portFile); $i++) { Start-Sleep -Milliseconds 100 }
    if (-not (Test-Path $portFile)) { throw 'El GLPI falso no arrancó' }
    $base = "http://127.0.0.1:$(Get-Content $portFile)/apirest.php"

    function Write-Config {
        param([string]$Url = $base, [string]$AppToken = 'app', [int]$MaxTickets = 5)
        $cfg = @{
            Glpi         = @{ Url = $Url; AppToken = $AppToken; UserToken = 'user'; GroupsIdAssign = 3 }
            ComputerName = 'PC-E2E'
            Disk         = @{ Enabled = $false }
            Services     = @{ Names = @() }
            Reboot       = @{ Enabled = $false }
            Backups      = @(@{ Name = 'Nightly'; Type = 'File'; Path = (Join-Path (Split-Path $bkFile) '*.bak'); MaxAgeHours = 26 })
            Behaviour    = @{ FollowupEveryHours = 24; NotifyRecovery = $true; MaxTicketsPerRun = $MaxTickets }
        }
        [IO.File]::WriteAllText($cfgPath, (ConvertTo-Json $cfg -Depth 5), (New-Object Text.UTF8Encoding $false))
    }
    function Invoke-Agent {
        param([string[]]$Arguments = @(), [string]$Config = $cfgPath)
        Remove-Item $reqLog -ErrorAction SilentlyContinue
        $out = & $engine -NoProfile -ExecutionPolicy Bypass -File $agent -ConfigPath $Config @Arguments 2>&1 | Out-String
        [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
    }
    function Get-Request([string]$Method, [string]$Path) {
        if (-not (Test-Path $reqLog)) { return }
        Get-Content $reqLog -Encoding UTF8 | ForEach-Object { ConvertFrom-Json $_ } |
            Where-Object { (-not $Method -or $_.method -eq $Method) -and (-not $Path -or $_.path -eq $Path) }
    }
    function Get-AgentState { Get-Content (Join-Path $dir 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json }
    function Get-OpenCheckCount { @((Get-AgentState).checks.PSObject.Properties).Count }

    Write-Config
}

AfterAll {
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force }
}

Describe 'GlpiMonitor.ps1 de punta a punta' {
    It 'config inexistente → código 2' {
        (Invoke-Agent -Config (Join-Path $TestDrive 'no-existe.json')).Code | Should -Be 2
    }
    It 'URL http:// no local → código 2 sin contactar con GLPI' {
        Write-Config -Url 'http://glpi.example.com/apirest.php'
        (Invoke-Agent).Code | Should -Be 2
        Get-Request | Should -BeNullOrEmpty
        Write-Config
    }
    It '-TestConnection con App-Token incorrecto → código 2' {
        Write-Config -AppToken 'mal'
        (Invoke-Agent -Arguments '-TestConnection').Code | Should -Be 2
        Write-Config
    }
    It '-TestConnection correcto encuentra el equipo y cierra la sesión' {
        $r = Invoke-Agent -Arguments '-TestConnection'
        $r.Code | Should -Be 0
        $r.Out | Should -Match 'Computer #12'
        Get-Request GET 'killSession' | Should -Not -BeNullOrEmpty
    }
    It '-DryRun detecta el fallo sin llamar a GLPI ni guardar estado' {
        $r = Invoke-Agent -Arguments '-DryRun'
        $r.Code | Should -Be 1
        $r.Out | Should -Match 'Se crearía ticket'
        Get-Request | Should -BeNullOrEmpty
        Join-Path $dir 'state.json' | Should -Not -Exist
    }
    It 'primer fallo → ticket vinculado al equipo, asignado al grupo y con diagnóstico adjunto' {
        (Invoke-Agent).Code | Should -Be 1
        $t = @(Get-Request POST 'Ticket')
        $t.Count | Should -Be 1
        $ticket = (ConvertFrom-Json $t[0].body).input
        $ticket.name | Should -BeLike '*PC-E2E*Nightly*'
        $ticket.items_id.Computer | Should -Be 12
        $ticket._groups_id_assign | Should -Be 3
        $ticket.urgency | Should -Be 4
        $doc = @(Get-Request POST 'Document')
        $doc.Count | Should -Be 1
        $doc[0].body | Should -Match 'uploadManifest'
        $doc[0].body | Should -Match '"items_id":1'
        (Get-AgentState).checks.'backup:Nightly'.ticket_id | Should -Be 1
        @(Get-ChildItem (Join-Path $dir 'tmp') -Filter 'diag_*').Count | Should -Be 0   # el adjunto se borra tras subirlo
    }
    It 'segunda ejecución con el mismo fallo → no duplica el ticket' {
        (Invoke-Agent).Code | Should -Be 1
        Get-Request POST 'Ticket' | Should -BeNullOrEmpty
        Get-Request GET 'Ticket/1' | Should -Not -BeNullOrEmpty
        Get-Request POST 'ITILFollowup' | Should -BeNullOrEmpty   # el seguimiento es cada 24 h
    }
    It 'el técnico resuelve el ticket pero el fallo sigue → ticket nuevo' {
        Invoke-RestMethod -Method Post -Uri "$base/_admin/ticket/1/status/5" | Out-Null
        (Invoke-Agent).Code | Should -Be 1
        @(Get-Request POST 'Ticket').Count | Should -Be 1
        (Get-AgentState).checks.'backup:Nightly'.ticket_id | Should -Be 2
    }
    It 'la copia se recupera → seguimiento en el ticket abierto y estado limpio' {
        (Get-Item $bkFile).LastWriteTime = Get-Date
        (Invoke-Agent).Code | Should -Be 0
        $f = @(Get-Request POST 'ITILFollowup')
        $f.Count | Should -Be 1
        $f[0].body | Should -Match '"items_id":2'
        $f[0].body | Should -Match 'Recuperado'
        Get-OpenCheckCount | Should -Be 0
    }
    It '-Simulate all respeta MaxTicketsPerRun (freno de tormentas)' {
        Write-Config -MaxTickets 2
        (Invoke-Agent -Arguments '-Simulate', 'all').Code | Should -Be 1
        @(Get-Request POST 'Ticket').Count | Should -Be 2
        Get-OpenCheckCount | Should -Be 2
        Write-Config
    }
    It 'la siguiente ejecución normal da los simulacros por recuperados' {
        (Invoke-Agent).Code | Should -Be 0
        @(Get-Request POST 'ITILFollowup').Count | Should -Be 2
        Get-Request POST 'Ticket' | Should -BeNullOrEmpty
        Get-OpenCheckCount | Should -Be 0
    }
}
