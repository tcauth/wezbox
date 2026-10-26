$module = Get-Module Wezbox
try {
    $results = & $module {
        param($Scratch, $Source, $Shell, $Password)
        $script:fake = @{
            creates = 0; portsCreated = 0; port = 0; running = $false; hostConnections = 0
            registrations = 0; commands = @(); denyAuth = $false; access = @()
        }
        function script:Get-WezboxTools {
            return @{
                directory = "$Scratch\fake-tools"; version = '20240203-110809-5046fc22'
                devtunnel = 'fake-devtunnel.exe'; pwsh = $Shell
            }
        }
        function script:Install-WezboxRuntime {
            param($InstallRoot)
            foreach ($name in @('profiles', 'exports')) { [IO.Directory]::CreateDirectory("$InstallRoot\$name") | Out-Null }
        }
        function script:Register-WezboxTasks { $script:fake.registrations++ }
        function script:Get-ScheduledTask { return @{ State = 'Running' } }
        function script:Test-WezboxPort { return $script:fake.running }
        function script:Invoke-WezboxNative {
            param($Executable, $Arguments)
            $script:fake.commands += ,$Arguments
            switch ($Arguments[0]) {
                'user' {
                    if ($script:fake.denyAuth) { throw 'test-token-expired' }
                    return '{"user":{"name":"test"}}'
                }
                'create' {
                    $script:fake.creates++
                    return (@{ tunnel = @{ tunnelId = "$($Arguments[1]).usw2" } } | ConvertTo-Json -Depth 5)
                }
                'show' {
                    return (@{ tunnel = @{
                        tunnelId = $Arguments[1]; accessControl = $script:fake.access
                        ports = @(if ($script:fake.port) { @{ portNumber = $script:fake.port } })
                        hostConnections = 1
                    } } | ConvertTo-Json -Depth 6)
                }
                'port' {
                    $script:fake.portsCreated++
                    $script:fake.port = [int]$Arguments[4]
                    $script:fake.running = $true
                    return '{}'
                }
                'access' { return '{"accessControlEntries":[]}' }
                default { throw "Unexpected test command $($Arguments -join ' ')" }
            }
        }
        $hostRoot = "$Scratch\host install"
        $laptopRoot = "$Scratch\laptop install"
        Install-WezboxHost -Name Work -Port 19879 -InstallRoot $hostRoot -SourceRoot $Source -PairingPassword $Password
        $firstKey = [IO.File]::ReadAllText("$hostRoot\profiles\Work\certs\client-key.pem")
        Install-WezboxHost -Name Work -Port 19879 -InstallRoot $hostRoot -SourceRoot $Source -PairingPassword $Password
        $preserved = $firstKey -ceq [IO.File]::ReadAllText("$hostRoot\profiles\Work\certs\client-key.pem")
        Install-WezboxLaptop -Name Work -PairingFile "$hostRoot\exports\Work.wezbox" `
            -InstallRoot $laptopRoot -SourceRoot $Source -PairingPassword $Password -NoConnect
        Install-WezboxLaptop -Name Work -PairingFile "$hostRoot\exports\Work.wezbox" `
            -InstallRoot $laptopRoot -SourceRoot $Source -PairingPassword $Password -NoConnect
        $hostProfile = Get-Content "$hostRoot\profiles\Work\profile.json" -Raw | ConvertFrom-Json
        $laptopProfile = Get-Content "$laptopRoot\profiles\Work\profile.json" -Raw | ConvertFrom-Json
        $authFailed = $false
        $script:fake.denyAuth = $true
        try { Assert-WezboxTunnelLogin 'fake' } catch { $authFailed = $_.Exception.Message.Contains('test-token-expired') }
        $script:fake.denyAuth = $false
        $privateFailed = $false
        $script:fake.access = @(@{ type = 'Anonymous' })
        try { Assert-WezboxPrivateTunnel 'fake' 'test' 19879 } catch { $privateFailed = $true }
        return @{
            creates = $script:fake.creates; portsCreated = $script:fake.portsCreated
            preserved = $preserved; role = $laptopProfile.role
            sameTunnel = $hostProfile.tunnelId -ceq $laptopProfile.tunnelId
            sameKey = $firstKey -ceq [IO.File]::ReadAllText("$laptopRoot\profiles\Work\certs\client-key.pem")
            noHostKeys = -not (Test-Path "$laptopRoot\profiles\Work\certs\ca-key.pem")
            noInteractiveAuth = @($script:fake.commands | Where-Object { $_ -contains 'login' }).Count -eq 0
            authFailed = $authFailed; privateFailed = $privateFailed
        }
    } $scratch $source $shell $password
    Assert ($results.creates -eq 1) 'Host rerun does not create a second tunnel'
    Assert ($results.portsCreated -eq 1) 'Host rerun does not create a second port'
    Assert $results.preserved 'Host orchestration preserves existing client identity'
    Assert ($results.role -eq 'laptop') 'Laptop installer persists a laptop profile'
    Assert $results.sameTunnel 'Laptop imports host tunnel ID without manual configuration'
    Assert $results.sameKey 'Laptop imports only the correct client key'
    Assert $results.noHostKeys 'Laptop never receives the CA private key'
    Assert $results.noInteractiveAuth 'Installers never start interactive authentication'
    Assert $results.authFailed 'Authentication failure includes original token error'
    Assert $results.privateFailed 'Refuse tunnels with broadened access grants'
}
finally {
    Remove-Module Wezbox -Force
    Import-Module "$source\lib\Wezbox.psm1" -Force -DisableNameChecking
}
