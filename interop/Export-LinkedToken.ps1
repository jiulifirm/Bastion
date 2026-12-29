param(
    [Parameter(Mandatory = $true)][string]$Invitation,
    [Parameter(Mandatory = $true)][string]$StatusFile,
    [switch]$SelfTest
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$stage = 'COMPILATION'
try {
    $references = @(Get-ChildItem (Join-Path $PSHOME 'ref/*.dll') | ForEach-Object FullName)
    $references += Join-Path $PSHOME 'System.Security.Cryptography.ProtectedData.dll'
    Add-Type -Path (Join-Path $PSScriptRoot 'TokenMigrationExporter.cs') -ReferencedAssemblies $references -ErrorAction Stop
    if ($SelfTest) {
        [TokenMigrationExporter]::SelfTest()
        [IO.File]::WriteAllText($StatusFile, 'SELF_TEST_PASSED')
    } else {
        $stage = 'EXPORT'
        [TokenMigrationExporter]::Run($Invitation)
        [IO.File]::WriteAllText($StatusFile, 'IMPORTED')
    }
    exit 0
} catch {
    # Exception text can contain token data. Only fixed status codes leave this process.
    if ($stage -eq 'EXPORT') { $stage = [TokenMigrationExporter]::Stage }
    [IO.File]::WriteAllText($StatusFile, ('EXPORT_FAILED_' + $stage))
    exit 1
}
