# Builds Wortfang and prints a short, de-duplicated error list.
param([switch] $Publish)
$root = Split-Path $PSScriptRoot -Parent
$proj = Join-Path $root 'Wortfang\Wortfang.csproj'
if ($Publish) {
    $out = Join-Path $root 'app'
    $lines = dotnet publish $proj -c Release -r win-x64 --self-contained false -p:PublishSingleFile=true -p:DebugType=none -o $out -nologo -v q
} else {
    $lines = dotnet build $proj -c Release -nologo -v q
}
$code = $LASTEXITCODE
$lines | Where-Object { $_ -match '(error|warning) ' } |
    ForEach-Object { ($_ -replace '^.*\\Wortfang\\', '' -replace '\s*\[.*\]$', '') } |
    Sort-Object -Unique
"exit code $code"
