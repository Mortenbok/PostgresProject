# Gives every demo login (setup/04_security_roles.sql) a new random password
# and stores it in your pgpass.conf, so psql and the dashboards can log in as
# them without typing a password. Passwords are never printed or saved
# anywhere else. Re-run any time to rotate them.
#
#   powershell -ExecutionPolicy Bypass -File setup\05_demo_passwords.ps1
param(
    [string]$Psql = "C:\Program Files\PostgreSQL\19\bin\psql.exe",
    [string]$PgHost = "localhost",
    [int]$Port = 5432
)
$ErrorActionPreference = "Stop"

$logins = @('demo_rep', 'demo_marketing', 'demo_country', 'demo_service', 'demo_nordics',
            'demo_europe', 'demo_manager', 'demo_finance', 'demo_analyst', 'demo_engineer',
            'demo_support', 'demo_mkt_nordics', 'demo_team_mgr', 'demo_director', 'demo_vp')

function New-Password {
    $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] 24
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

$passwords = @{}
foreach ($login in $logins) { $passwords[$login] = New-Password }

# One psql call; the SQL goes through stdin, so passwords never appear on a command line.
$sql = ($logins | ForEach-Object { "alter role $_ with login password '$($passwords[$_])';" }) -join "`n"
$sql | & $Psql -h $PgHost -p $Port -U postgres -w -d postgres -X -q -v ON_ERROR_STOP=1
if ($LASTEXITCODE) { throw "psql failed; pgpass.conf not changed" }

$pgpass = Join-Path $env:APPDATA "postgresql\pgpass.conf"
$pattern = '^[^:]*:[^:]*:[^:]*:(' + ($logins -join '|') + '):'
$lines = @(Get-Content $pgpass | Where-Object { $_ -notmatch $pattern })
foreach ($login in $logins) { $lines += "${PgHost}:${Port}:*:${login}:$($passwords[$login])" }
Set-Content -Path $pgpass -Value $lines -Encoding ascii

"Set passwords for $($logins.Count) demo logins and updated $pgpass"
