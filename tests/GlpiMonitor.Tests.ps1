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
