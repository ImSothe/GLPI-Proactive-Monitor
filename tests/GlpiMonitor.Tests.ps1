# Tests de la lógica de GlpiMonitor.ps1. No llaman a GLPI: la API y el sistema están simulados (Mock).
# Ejecutar: Invoke-Pester -Path tests

BeforeAll {
    Add-Type -AssemblyName System.Net.Http
    # El script ejecuta su "main" al cargarse; aquí solo se cargan sus funciones (sin tocar el script).
    $path = Join-Path $PSScriptRoot '..\windows\GlpiMonitor.ps1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) |
        ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }

    $DryRun = $false
    function New-Check([string]$Key = 'disk:C:') {
        [pscustomobject]@{ Key = $Key; Status = 'FAIL'; Urgency = 4; Title = 'Disco C: casi lleno'; Detail = 'd'; Action = 'a'; Evidence = $Key }
    }
}

Describe 'Get-Setting' {
    BeforeAll { $cfg = [pscustomobject]@{ Disk = [pscustomobject]@{ FreePercentMin = 15; Label = '' } } }
    It 'lee rutas anidadas' { Get-Setting $cfg 'Disk.FreePercentMin' 10 | Should -Be 15 }
    It 'devuelve el defecto si falta la clave' { Get-Setting $cfg 'Disk.Nope' 10 | Should -Be 10 }
    It 'devuelve el defecto si falta la sección' { Get-Setting $cfg 'Glpi.Url' 'x' | Should -Be 'x' }
    It 'trata la cadena vacía como no configurada' { Get-Setting $cfg 'Disk.Label' 'def' | Should -Be 'def' }
}

Describe 'Format-ByteSize' {
    It 'escala a la unidad correcta' {
        Format-ByteSize 1536 | Should -Match '^1[.,]5 KB$'   # separador decimal según la cultura
        Format-ByteSize (5GB) | Should -Match '^5[.,]0 GB$'
    }
}

Describe 'Read-State / Save-State' {
    BeforeEach { $script:StateFile = Join-Path $TestDrive 'state.json'; Mock Write-MonitorLog {} }

    It 'sin fichero devuelve estado vacío' {
        (Read-State).checks.Count | Should -Be 0
    }
    It 'un state.json corrupto no rompe la ejecución' {
        Set-Content -Path $script:StateFile -Value '{ no es json'
        (Read-State).checks.Count | Should -Be 0
        Should -Invoke Write-MonitorLog -ParameterFilter { $Level -eq 'WARN' }
    }
    It 'guarda y relee el ticket abierto' {
        $script:State = @{ checks = @{ 'disk:C:' = @{ ticket_id = 42; opened = 'o'; last_followup = 'f'; title = 't' } }; meta = @{} }
        Save-State
        (Read-State).checks['disk:C:'].ticket_id | Should -Be 42
    }
}

Describe 'Test-Disk' {
    BeforeEach {
        $script:Results = New-Object System.Collections.Generic.List[object]
        $script:Config = [pscustomobject]@{ Disk = [pscustomobject]@{ FreePercentMin = 10; FreePercentCritical = 5; ExcludeDrives = @('E:') } }
        Mock Get-CimInstance {
            @(
                [pscustomobject]@{ DeviceID = 'C:'; VolumeName = ''; Size = 100GB; FreeSpace = 3GB }    # crítico
                [pscustomobject]@{ DeviceID = 'D:'; VolumeName = ''; Size = 100GB; FreeSpace = 8GB }    # bajo
                [pscustomobject]@{ DeviceID = 'E:'; VolumeName = ''; Size = 100GB; FreeSpace = 1GB }    # excluido
                [pscustomobject]@{ DeviceID = 'F:'; VolumeName = ''; Size = 100GB; FreeSpace = 50GB }   # bien
            )
        }
        Test-Disk
    }
    It 'por debajo del crítico → urgencia 5' { ($script:Results | Where-Object Key -EQ 'disk:C:').Urgency | Should -Be 5 }
    It 'por debajo del mínimo → urgencia 4' { ($script:Results | Where-Object Key -EQ 'disk:D:').Urgency | Should -Be 4 }
    It 'ignora las unidades excluidas' { $script:Results.Key | Should -Not -Contain 'disk:E:' }
    It 'disco con espacio → OK' { ($script:Results | Where-Object Key -EQ 'disk:F:').Status | Should -Be 'OK' }
}

Describe 'Invoke-FailedCheck (deduplicación de tickets)' {
    BeforeEach {
        $script:Config = [pscustomobject]@{ Behaviour = [pscustomobject]@{ MaxTicketsPerRun = 5; FollowupEveryHours = 24 } }
        $script:State = @{ checks = @{}; meta = @{} }
        $script:TicketsCreated = 0
        Mock Write-MonitorLog {}
        Mock Save-State {}
        Mock Connect-Glpi { $true }
        Mock New-GlpiTicket { $true }
        Mock Add-Followup {}
        Mock Send-Document {}
        Mock New-EvidenceFile { 'diag.txt' }
    }
    BeforeAll {
        function Set-OpenEntry([int]$HoursAgo) {
            $script:State.checks['disk:C:'] = @{ ticket_id = 7; opened = ''; title = 't'
                last_followup = (Get-Date).AddHours(-$HoursAgo).ToString('o') }
        }
    }

    It 'sin ticket previo crea uno' {
        Invoke-FailedCheck (New-Check)
        Should -Invoke New-GlpiTicket -Times 1 -Exactly
        $script:TicketsCreated | Should -Be 1
    }
    It 'ticket abierto y seguimiento reciente → no hace nada' {
        Set-OpenEntry 1; Mock Get-TicketStatus { 2 }
        Invoke-FailedCheck (New-Check)
        Should -Invoke New-GlpiTicket -Times 0 -Exactly
        Should -Invoke Add-Followup -Times 0 -Exactly
    }
    It 'ticket abierto y seguimiento antiguo → añade seguimiento, no ticket nuevo' {
        Set-OpenEntry 30; Mock Get-TicketStatus { 2 }
        Invoke-FailedCheck (New-Check)
        Should -Invoke Add-Followup -Times 1 -Exactly
        Should -Invoke New-GlpiTicket -Times 0 -Exactly
    }
    It 'GLPI no responde al consultar el ticket → no crea duplicado' {
        Set-OpenEntry 30; Mock Get-TicketStatus { $null }
        Invoke-FailedCheck (New-Check)
        Should -Invoke New-GlpiTicket -Times 0 -Exactly
    }
    It 'ticket cerrado y el problema vuelve → ticket nuevo' {
        Set-OpenEntry 1; Mock Get-TicketStatus { 6 }
        Invoke-FailedCheck (New-Check)
        Should -Invoke New-GlpiTicket -Times 1 -Exactly
    }
    It 'ticket borrado en GLPI → ticket nuevo' {
        Set-OpenEntry 1; Mock Get-TicketStatus { 'gone' }
        Invoke-FailedCheck (New-Check)
        Should -Invoke New-GlpiTicket -Times 1 -Exactly
    }
    It 'respeta MaxTicketsPerRun' {
        $script:TicketsCreated = 5
        Invoke-FailedCheck (New-Check)
        Should -Invoke New-GlpiTicket -Times 0 -Exactly
    }
    It '-DryRun no toca GLPI' {
        $DryRun = $true
        Invoke-FailedCheck (New-Check) 6>$null
        Should -Invoke New-GlpiTicket -Times 0 -Exactly
        Should -Invoke Connect-Glpi -Times 0 -Exactly
    }
}

Describe 'Invoke-RecoveredCheck' {
    BeforeEach {
        $script:Config = [pscustomobject]@{}
        $script:State = @{ checks = @{ 'disk:C:' = @{ ticket_id = 7 } }; meta = @{} }
        Mock Write-MonitorLog {}
        Mock Save-State {}
        Mock Connect-Glpi { $true }
        Mock Add-Followup {}
    }
    It 'ticket abierto → avisa de la recuperación y olvida el check' {
        Mock Get-TicketStatus { 2 }
        Invoke-RecoveredCheck (New-Check)
        Should -Invoke Add-Followup -Times 1 -Exactly
        $script:State.checks.ContainsKey('disk:C:') | Should -BeFalse
    }
    It 'ticket ya cerrado → no escribe en él, pero olvida el check' {
        Mock Get-TicketStatus { 6 }
        Invoke-RecoveredCheck (New-Check)
        Should -Invoke Add-Followup -Times 0 -Exactly
        $script:State.checks.ContainsKey('disk:C:') | Should -BeFalse
    }
}

Describe 'Invoke-GlpiApi reintentos' {
    BeforeEach {
        $script:BaseUrl = 'https://glpi.test/apirest.php'
        $script:AppToken = 'fake'
        $script:Calls = 0
        $script:Http = [pscustomobject]@{} | Add-Member -MemberType ScriptMethod -Name SendAsync -Value { $script:Calls++; throw 'caído' } -PassThru
        Mock Start-Sleep {}
    }
    It 'GET se reintenta 3 veces' {
        (Invoke-GlpiApi -Method GET -Path 'Ticket/1').Ok | Should -BeFalse
        $script:Calls | Should -Be 3
    }
    It 'POST no se reintenta (evita tickets duplicados)' {
        (Invoke-GlpiApi -Method POST -Path 'Ticket' -Json @{ input = @{} }).Ok | Should -BeFalse
        $script:Calls | Should -Be 1
    }
}

Describe 'Test-Service' {
    BeforeAll {
        function New-FakeService([string]$Name, [string]$Status, [string]$StartType = 'Automatic', [bool]$StartsOk = $false) {
            $s = [pscustomobject]@{ Name = $Name; DisplayName = "Svc $Name"; Status = $Status; StartType = $StartType; StartsOk = $StartsOk }
            $s | Add-Member ScriptMethod WaitForStatus { param($st, $timeout) }
            $s | Add-Member ScriptMethod Refresh { if ($this.StartsOk) { $this.Status = 'Running' } }
            $s
        }
        function Get-R([string]$Key) { $script:Results | Where-Object Key -EQ "service:$Key" }
    }
    BeforeEach {
        $script:Results = New-Object System.Collections.Generic.List[object]
        $DryRun = $false
        Mock Write-MonitorLog {}
        Mock Start-Service {}
        Mock Get-Service { $null } -ParameterFilter { $Name -eq 'Missing' }
        Mock Get-Service { New-FakeService 'Run' 'Running' } -ParameterFilter { $Name -eq 'Run' }
        Mock Get-Service { New-FakeService 'Stop' 'Stopped' -StartsOk $true } -ParameterFilter { $Name -eq 'Stop' }
        Mock Get-Service { New-FakeService 'Dis' 'Stopped' 'Disabled' } -ParameterFilter { $Name -eq 'Dis' }
    }
    It 'sin servicios configurados no hace nada' {
        $script:Config = [pscustomobject]@{}
        Test-Service
        $script:Results.Count | Should -Be 0
    }
    It 'clasifica inexistente, en marcha, detenido y deshabilitado' {
        $script:Config = [pscustomobject]@{ Services = [pscustomobject]@{ Names = @('Missing', 'Run', 'Stop', 'Dis'); AutoRestart = $false } }
        Test-Service
        (Get-R 'Missing').Title | Should -Match 'no existe'
        (Get-R 'Run').Status | Should -Be 'OK'
        (Get-R 'Stop').Urgency | Should -Be 4
        (Get-R 'Dis').Detail | Should -Match 'DESHABILITADO'
        Should -Invoke Start-Service -Times 0 -Exactly
    }
    It 'AutoRestart arranca el servicio y abre ticket de urgencia baja para la causa raíz' {
        $script:Config = [pscustomobject]@{ Services = [pscustomobject]@{ Names = @('Stop', 'Dis'); AutoRestart = $true } }
        Test-Service
        (Get-R 'Stop').Urgency | Should -Be 2
        (Get-R 'Stop').Title | Should -Match 'arrancado automáticamente'
        Should -Invoke Start-Service -Times 1 -Exactly -ParameterFilter { $Name -eq 'Stop' }
        Should -Invoke Start-Service -Times 0 -Exactly -ParameterFilter { $Name -eq 'Dis' }   # nunca el deshabilitado
    }
    It 'AutoRestart no actúa en -DryRun' {
        $DryRun = $true
        $script:Config = [pscustomobject]@{ Services = [pscustomobject]@{ Names = @('Stop'); AutoRestart = $true } }
        Test-Service
        Should -Invoke Start-Service -Times 0 -Exactly
        (Get-R 'Stop').Urgency | Should -Be 4
    }
}

Describe 'Test-PendingReboot' {
    BeforeEach {
        $script:Results = New-Object System.Collections.Generic.List[object]
        $script:State = @{ checks = @{}; meta = @{} }
        $script:Config = [pscustomobject]@{ Reboot = [pscustomobject]@{ PendingMaxDays = 14; MaxUptimeDays = 0 } }
        $script:Boot = (Get-Date).AddDays(-3)
        Mock Get-CimInstance { [pscustomobject]@{ LastBootUpTime = $script:Boot } }
        Mock Get-HotFix {}
        Mock Get-PendingRebootReason { , @('Windows Update') }
    }
    It 'sin motivos → OK y olvida la fecha guardada' {
        Mock Get-PendingRebootReason { , @() }
        $script:State.meta['RebootPendingSince'] = (Get-Date).AddDays(-30).ToString('o')
        Test-PendingReboot
        $script:Results[0].Status | Should -Be 'OK'
        $script:State.meta.ContainsKey('RebootPendingSince') | Should -BeFalse
    }
    It 'primera vez que se detecta → OK y empieza a contar' {
        Test-PendingReboot
        $script:Results[0].Status | Should -Be 'OK'
        $script:State.meta['RebootPendingSince'] | Should -Not -BeNullOrEmpty
    }
    It 'pendiente desde hace más del umbral → FAIL urgencia 3' {
        $script:State.meta['RebootPendingSince'] = (Get-Date).AddDays(-20).ToString('o')
        Test-PendingReboot
        $script:Results[0].Status | Should -Be 'FAIL'
        $script:Results[0].Urgency | Should -Be 3
        $script:Results[0].Title | Should -Match '20 días'
    }
    It 'en la primera ejecución usa la fecha del primer parche tras el arranque' {
        $script:Boot = (Get-Date).AddDays(-40)
        Mock Get-HotFix { [pscustomobject]@{ HotFixID = 'KB1'; InstalledOn = (Get-Date).AddDays(-20) } }
        Test-PendingReboot
        $script:Results[0].Title | Should -Match '20 días'
    }
    It 'MaxUptimeDays avisa aunque no haya motivo de reinicio' {
        Mock Get-PendingRebootReason { , @() }
        $script:Boot = (Get-Date).AddDays(-30)
        $script:Config.Reboot.MaxUptimeDays = 10
        Test-PendingReboot
        $script:Results[0].Title | Should -Match 'sin reiniciar desde hace 30 días'
    }
}

Describe 'Test-Backup' {
    BeforeAll {
        function Get-WBSummary { }   # solo existe en Windows Server con la característica instalada
        $bkDir = Join-Path $TestDrive 'bk'
        New-Item -ItemType Directory -Path $bkDir -Force | Out-Null
        function Set-Backup([string]$Name, [double]$HoursAgo, [string]$Content = 'x') {
            $p = Join-Path $bkDir $Name
            [IO.File]::WriteAllText($p, $Content)
            (Get-Item $p).LastWriteTime = (Get-Date).AddHours(-$HoursAgo)
        }
        function Test-One([hashtable]$Backup) {
            $script:Results = New-Object System.Collections.Generic.List[object]
            $script:Config = [pscustomobject]@{ Backups = @([pscustomobject]$Backup) }
            Test-Backup
            $script:Results
        }
    }
    BeforeEach { Get-ChildItem $bkDir | Remove-Item -Force }

    It 'File: copia reciente → OK' {
        Set-Backup 'a.bak' 2
        (Test-One @{ Name = 'B'; Path = "$bkDir\*.bak" }).Status | Should -Be 'OK'
    }
    It 'File: evalúa la copia más reciente, no la primera' {
        Set-Backup 'old.bak' 100; Set-Backup 'new.bak' 1
        (Test-One @{ Name = 'B'; Path = "$bkDir\*.bak" }).Status | Should -Be 'OK'
    }
    It 'File: copia antigua → desactualizada' {
        Set-Backup 'a.bak' 48
        (Test-One @{ Name = 'B'; Path = "$bkDir\*.bak"; MaxAgeHours = 26 }).Title | Should -Match 'desactualizada'
    }
    It 'File: copia de 0 bytes → vacía' {
        Set-Backup 'a.bak' 1 ''
        (Test-One @{ Name = 'B'; Path = "$bkDir\*.bak" }).Title | Should -Match 'vacía'
    }
    It 'File: sin ficheros → no se puede verificar' {
        (Test-One @{ Name = 'B'; Path = "$bkDir\*.bak" }).Title | Should -Match 'No se puede verificar'
    }
    It 'File: expande variables de entorno en la ruta' {
        Set-Backup 'a.bak' 1
        $env:GLPIMON_TEST_BK = $bkDir
        try { (Test-One @{ Name = 'B'; Path = '%GLPIMON_TEST_BK%\*.bak' }).Status | Should -Be 'OK' }
        finally { Remove-Item Env:\GLPIMON_TEST_BK }
    }
    It 'Enabled = false → se ignora' {
        @(Test-One @{ Name = 'B'; Enabled = $false; Path = "$bkDir\*.bak" }).Count | Should -Be 0
    }
    It 'tipo desconocido → FAIL explicando los tipos válidos' {
        (Test-One @{ Name = 'B'; Type = 'Tape' }).Detail | Should -Match 'Tipo de copia desconocido'
    }
    It 'EventLog: sin evento de éxito → FAIL; filtra por proveedor' {
        Mock Get-WinEvent { $null }
        (Test-One @{ Name = 'B'; Type = 'EventLog'; EventId = 190; ProviderName = 'Veeam' }).Status | Should -Be 'FAIL'
        Should -Invoke Get-WinEvent -ParameterFilter { $FilterHashtable.ProviderName -eq 'Veeam' -and $FilterHashtable.Id -eq 190 }
    }
    It 'EventLog: con evento de éxito → OK' {
        Mock Get-WinEvent { [pscustomobject]@{ TimeCreated = Get-Date } }
        (Test-One @{ Name = 'B'; Type = 'EventLog'; EventId = 190 }).Status | Should -Be 'OK'
    }
    It 'WindowsServerBackup: último trabajo con error → FAIL' {
        Mock Get-WBSummary { [pscustomobject]@{ LastSuccessfulBackupTime = (Get-Date).AddHours(-2); LastBackupResultHR = -2147024893 } }
        (Test-One @{ Name = 'B'; Type = 'WindowsServerBackup' }).Status | Should -Be 'FAIL'
    }
    It 'WindowsServerBackup: nunca ha habido copia → FAIL "nunca"' {
        Mock Get-WBSummary { [pscustomobject]@{ LastSuccessfulBackupTime = [datetime]::MinValue; LastBackupResultHR = 0 } }
        (Test-One @{ Name = 'B'; Type = 'WindowsServerBackup' }).Detail | Should -Match 'nunca'
    }
    It 'WindowsServerBackup: correcta y reciente → OK' {
        Mock Get-WBSummary { [pscustomobject]@{ LastSuccessfulBackupTime = (Get-Date).AddHours(-2); LastBackupResultHR = 0 } }
        (Test-One @{ Name = 'B'; Type = 'WindowsServerBackup' }).Status | Should -Be 'OK'
    }
}

Describe 'Invoke-Simulation' {
    BeforeEach { $script:Results = New-Object System.Collections.Generic.List[object] }
    It "'all' genera los 4 simulacros" {
        $Simulate = @('all'); Invoke-Simulation
        $script:Results.Key | Should -Be @('sim:disk', 'sim:service', 'sim:reboot', 'sim:backup')
    }
    It 'solo los tipos pedidos' {
        $Simulate = @('disk', 'backup'); Invoke-Simulation
        $script:Results.Key | Should -Be @('sim:disk', 'sim:backup')
    }
}

Describe 'Conexión y búsqueda del equipo' {
    BeforeEach {
        $script:SessionToken = $null; $script:ComputerId = $null; $script:ComputerError = ''
        $script:ComputerName = 'PC01'
        Mock Write-MonitorLog {}
    }
    It 'Connect-Glpi guarda el token y no repite el login' {
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $true; Code = 200; Data = [pscustomobject]@{ session_token = 'abc' }; Raw = '' } }
        Connect-Glpi | Should -BeTrue
        Connect-Glpi | Should -BeTrue
        $script:SessionToken | Should -Be 'abc'
        Should -Invoke Invoke-GlpiApi -Times 1 -Exactly
    }
    It 'Connect-Glpi con tokens incorrectos → false y error en el log' {
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $false; Code = 401; Data = $null; Raw = 'ERROR_GLPI_LOGIN_USER_TOKEN' } }
        Connect-Glpi | Should -BeFalse
        Should -Invoke Write-MonitorLog -ParameterFilter { $Level -eq 'ERROR' }
    }
    It 'Find-Computer elige la coincidencia exacta entre varios resultados' {
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $true; Code = 200; Raw = ''
                Data = @([pscustomobject]@{ id = 1; name = 'PC01-OLD' }, [pscustomobject]@{ id = 2; name = 'PC01' }) } }
        Find-Computer
        $script:ComputerId | Should -Be 2
    }
    It 'Find-Computer codifica el nombre en la URL' {
        $script:ComputerName = 'PC 01&x'
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $true; Code = 200; Raw = ''; Data = @() } }
        Find-Computer
        Should -Invoke Invoke-GlpiApi -ParameterFilter { $Path -like '*PC%2001%26x*' }
    }
    It 'Find-Computer distingue "sin permiso" de "no existe"' {
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $false; Code = 403; Data = $null; Raw = '["ERROR_RIGHT_MISSING"]' } }
        Find-Computer
        $script:ComputerError | Should -Match 'Ver todo'
        $script:ComputerError = ''
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $true; Code = 200; Raw = ''; Data = @() } }
        Find-Computer
        $script:ComputerError | Should -Match 'no existe'
        $script:ComputerId | Should -BeNullOrEmpty
    }
    It 'Get-TicketStatus: estado, borrado (404/400) o desconocido (error de red/5xx)' {
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $true; Code = 200; Data = [pscustomobject]@{ status = 2 }; Raw = '' } }
        Get-TicketStatus 1 | Should -Be 2
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $false; Code = 404; Data = $null; Raw = '' } }
        Get-TicketStatus 1 | Should -Be 'gone'
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $false; Code = 400; Data = $null; Raw = '' } }
        Get-TicketStatus 1 | Should -Be 'gone'
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $false; Code = 503; Data = $null; Raw = '' } }
        Get-TicketStatus 1 | Should -BeNullOrEmpty
    }
}

Describe 'New-GlpiTicket' {
    BeforeEach {
        $script:ComputerName = 'PC01'; $script:ComputerId = $null
        $script:State = @{ checks = @{}; meta = @{} }
        $script:Config = [pscustomobject]@{ Glpi = [pscustomobject]@{ EntitiesId = $null; ItilCategoriesId = 5; GroupsIdAssign = 3 } }
        Mock Write-MonitorLog {}
        Mock Save-State {}
        Mock Connect-Glpi { $true }
        Mock Find-Computer { $script:ComputerId = 12 }
        Mock Get-TicketHtml { '<p>x</p>' }
        Mock New-EvidenceFile { 'diag.txt' }
        Mock Send-Document {}
    }
    It 'envía vínculo al equipo, categoría y grupo; omite los IDs vacíos; guarda el estado' {
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $true; Code = 201; Data = [pscustomobject]@{ id = 99 }; Raw = '' } }
        New-GlpiTicket (New-Check) | Should -BeTrue
        Should -Invoke Invoke-GlpiApi -Times 1 -Exactly -ParameterFilter {
            $i = $Json.input
            $Method -eq 'POST' -and $Path -eq 'Ticket' -and $i.items_id.Computer[0] -eq 12 -and
            $i.itilcategories_id -eq 5 -and $i._groups_id_assign -eq 3 -and -not $i.ContainsKey('entities_id') -and
            $i.urgency -eq 4 -and $i.name -eq '[Monitor] PC01 · Disco C: casi lleno'
        }
        Should -Invoke Send-Document -Times 1 -Exactly -ParameterFilter { $TicketId -eq 99 }
        $script:State.checks['disk:C:'].ticket_id | Should -Be 99
    }
    It 'equipo no encontrado → ticket sin vincular' {
        Mock Find-Computer {}
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $true; Code = 201; Data = [pscustomobject]@{ id = 5 }; Raw = '' } }
        New-GlpiTicket (New-Check) | Should -BeTrue
        Should -Invoke Invoke-GlpiApi -ParameterFilter { -not $Json.input.ContainsKey('items_id') }
    }
    It 'si GLPI rechaza el ticket → false, sin adjunto ni estado' {
        Mock Invoke-GlpiApi { [pscustomobject]@{ Ok = $false; Code = 400; Data = $null; Raw = 'ERROR' } }
        New-GlpiTicket (New-Check) | Should -BeFalse
        Should -Invoke Send-Document -Times 0 -Exactly
        $script:State.checks.Count | Should -Be 0
    }
}

Describe 'Seguridad y utilidades' {
    It 'Get-TicketHtml escapa el HTML de los datos del equipo' {
        Mock Get-CimInstance { throw 'sin CIM' }
        $c = New-Check; $c.Detail = '<script>alert(1)</script>'
        $html = Get-TicketHtml $c
        $html | Should -Not -Match '<script>'
        $html | Should -Match '&lt;script&gt;'
    }
    It 'Unprotect-Secret deja pasar el texto plano' { Unprotect-Secret 'abc' | Should -Be 'abc' }
    It 'Unprotect-Secret descifra DPAPI de ámbito máquina (como lo guarda el instalador)' {
        Add-Type -AssemblyName System.Security
        $enc = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes('token-ñ'), $null,
            [Security.Cryptography.DataProtectionScope]::LocalMachine)
        Unprotect-Secret ('dpapi:' + [Convert]::ToBase64String($enc)) | Should -Be 'token-ñ'
    }
    It 'Get-ShortText recorta a 300 caracteres' {
        (Get-ShortText ('x' * 500)).Length | Should -Be 300
        Get-ShortText 'corto' | Should -Be 'corto'
    }
}
