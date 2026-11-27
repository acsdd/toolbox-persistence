param(
    [Parameter(Mandatory = $true)][string]$ConnectionString,
    [Parameter(Mandatory = $true)][ValidateRange(2, 60)][int]$CommandTimeoutSeconds
)

$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
Add-Type -AssemblyName System.Data

function Write-HostMessage([object]$Message) {
    [Console]::Out.WriteLine(($Message | ConvertTo-Json -Compress -Depth 32))
    [Console]::Out.Flush()
}

function Set-SqlParameterValue([System.Data.SqlClient.SqlParameter]$Parameter, [object]$Value) {
    if ($null -eq $Value) {
        $Parameter.Value = [System.DBNull]::Value
    }
    elseif ($Parameter.SqlDbType -eq [System.Data.SqlDbType]::Bit) {
        $Parameter.Value = [bool]$Value
    }
    elseif ($Parameter.SqlDbType -eq [System.Data.SqlDbType]::BigInt) {
        $Parameter.Value = [long]$Value
    }
    elseif ($Parameter.SqlDbType -eq [System.Data.SqlDbType]::Int) {
        $Parameter.Value = [int]$Value
    }
    elseif ($Parameter.SqlDbType -eq [System.Data.SqlDbType]::DateTimeOffset) {
        $Parameter.Value = [System.DateTimeOffset]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
    }
    elseif ($Parameter.SqlDbType -in @([System.Data.SqlDbType]::DateTime2, [System.Data.SqlDbType]::DateTime, [System.Data.SqlDbType]::Date)) {
        # Timestamps travel as ISO-8601 text and are always stored as UTC.
        $Parameter.Value = [System.DateTimeOffset]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture).UtcDateTime
    }
    elseif ($Value -is [string]) {
        $Parameter.Value = [string]$Value
    }
    elseif ($Value -is [bool] -or $Value -is [long] -or $Value -is [int]) {
        $Parameter.Value = $Value
    }
    else {
        throw 'Unsupported SQL parameter type'
    }
}

# Parameters are declared by the procedure itself, so that values the procedure returns
# are sent back. The definition of each procedure is fetched once and reused.
$script:parameterDefinitions = @{}

function Get-ParameterDefinitions([System.Data.SqlClient.SqlCommand]$Command) {
    $name = $Command.CommandText
    if (-not $script:parameterDefinitions.ContainsKey($name)) {
        $probe = $Command.Connection.CreateCommand()
        $probe.CommandText = 'SELECT OBJECT_ID(@Name, N''P'')'
        [void]$probe.Parameters.Add((New-Object System.Data.SqlClient.SqlParameter('@Name', [System.Data.SqlDbType]::NVarChar, 128)))
        $probe.Parameters['@Name'].Value = $name
        if ($probe.ExecuteScalar() -is [System.DBNull]) { throw "Unknown procedure $name" }
        $probe.Dispose()
        [System.Data.SqlClient.SqlCommandBuilder]::DeriveParameters($Command)
        $script:parameterDefinitions[$name] = @($Command.Parameters | ForEach-Object {
            [PSCustomObject]@{ name = $_.ParameterName.TrimStart('@'); type = $_.SqlDbType; direction = [int]$_.Direction }
        })
        $Command.Parameters.Clear()
    }
    return $script:parameterDefinitions[$name]
}

function Add-SqlParameters([System.Data.SqlClient.SqlCommand]$Command, [object]$Parameters) {
    foreach ($definition in (Get-ParameterDefinitions $Command)) {
        if ($definition.direction -eq 6) { continue }
        $supplied = if ($null -ne $Parameters) { $Parameters.PSObject.Properties[$definition.name] } else { $null }
        if ($null -eq $supplied -and ($definition.direction -band 2) -eq 0) { continue }
        # Add(string) is not resolved reliably by PowerShell, so build the parameter explicitly.
        $parameter = New-Object System.Data.SqlClient.SqlParameter(('@' + $definition.name), $definition.type)
        $parameter.Direction = [System.Data.ParameterDirection]$definition.direction
        if ($null -ne $supplied) { Set-SqlParameterValue $parameter $supplied.Value }
        [void]$Command.Parameters.Add($parameter)
    }
}

function Convert-SqlValue([object]$Value) {
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return $null }
    if ($Value -is [DateTime]) { return $Value.ToString('o') }
    if ($Value -is [DateTimeOffset]) { return $Value.ToString('o') }
    if ($Value -is [byte[]]) { return [Convert]::ToBase64String($Value) }
    return $Value
}

function Invoke-Procedure([System.Data.SqlClient.SqlConnection]$Connection, [object]$Request) {
    $command = $Connection.CreateCommand()
    $command.CommandText = [string]$Request.name
    $command.CommandType = [System.Data.CommandType]::StoredProcedure
    $command.CommandTimeout = $CommandTimeoutSeconds
    Add-SqlParameters $command $Request.parameters
    $resultSets = New-Object System.Collections.ArrayList
    $reader = $command.ExecuteReader()
    try {
        do {
            $rows = @()
            while ($reader.Read()) {
                $row = [ordered]@{}
                for ($index = 0; $index -lt $reader.FieldCount; $index++) {
                    $row[$reader.GetName($index)] = Convert-SqlValue $reader.GetValue($index)
                }
                $rows += [PSCustomObject]$row
            }
            [void]$resultSets.Add($rows)
        } while ($reader.NextResult())
    }
    finally {
        $reader.Close()
    }
    $output = [ordered]@{}
    foreach ($parameter in $command.Parameters) {
        $direction = [int]$parameter.Direction
        if (($direction -band 2) -ne 0 -or ($direction -band 4) -ne 0) {
            $output[$parameter.ParameterName.TrimStart('@')] = Convert-SqlValue $parameter.Value
        }
    }
    return [PSCustomObject]@{ resultSets = $resultSets; output = $output }
}

function Invoke-Script([System.Data.SqlClient.SqlConnection]$Connection, [string]$Sql) {
    $transaction = $Connection.BeginTransaction()
    try {
        $command = $Connection.CreateCommand()
        $command.Transaction = $transaction
        $command.CommandText = $Sql
        $command.CommandTimeout = $CommandTimeoutSeconds
        [void]$command.ExecuteNonQuery()
        $transaction.Commit()
    }
    catch {
        try { $transaction.Rollback() } catch { }
        throw
    }
    finally {
        $transaction.Dispose()
    }
    return [PSCustomObject]@{ resultSets = @(); output = @{} }
}

Write-HostMessage ([PSCustomObject]@{ event = 'ready'; transport = 'powershell-system-data-sqlclient' })

while ($null -ne ($line = [Console]::In.ReadLine())) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $request = $null
    try {
        if ($line.Length -gt 1048576) { throw 'Request too large' }
        $request = $line | ConvertFrom-Json
        if ($request.kind -eq 'close') { break }
        if ($request.kind -notin @('procedure', 'script')) { throw 'Unsupported request' }
        $connection = New-Object System.Data.SqlClient.SqlConnection($ConnectionString)
        try {
            $connection.Open()
            if ($request.kind -eq 'procedure') { $result = Invoke-Procedure $connection $request }
            else { $result = Invoke-Script $connection ([string]$request.sql) }
        }
        finally {
            $connection.Dispose()
        }
        Write-HostMessage ([PSCustomObject]@{ id = $request.id; ok = $true; resultSets = $result.resultSets; output = $result.output })
    }
    catch [System.Data.SqlClient.SqlException] {
        Write-HostMessage ([PSCustomObject]@{
            id = $request.id
            ok = $false
            error = [PSCustomObject]@{ code = 'SQL_ERROR'; number = [int]$_.Exception.Number }
        })
    }
    catch {
        Write-HostMessage ([PSCustomObject]@{
            id = $request.id
            ok = $false
            error = [PSCustomObject]@{ code = 'HOST_ERROR'; number = 0 }
        })
    }
}
