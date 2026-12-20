# Runs the headless self-tests against a generated mock game screen. Needs German text recognition and internet.
# Output (screenshots, reports, test data) goes to tools\test and never touches your real word list.
$root = Split-Path $PSScriptRoot -Parent
$t = Join-Path $root 'tools\test'
New-Item -ItemType Directory -Force $t | Out-Null
if (-not (Test-Path (Join-Path $t 'sample-game.png'))) {
    & (Join-Path $PSScriptRoot 'make-assets.ps1') -IconPath (Join-Path $root 'Wortfang\wortfang.ico') -SamplePath (Join-Path $t 'sample-game.png') | Out-Null
}
$bin = Join-Path $root 'Wortfang\bin\Release'
if (-not (Test-Path $bin)) { & (Join-Path $PSScriptRoot 'build.ps1') }
$exe = Get-ChildItem $bin -Recurse -Filter Wortfang.exe | Select-Object -First 1 -ExpandProperty FullName
$data = Join-Path $t 'data'
Remove-Item $data -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $t '*.txt'), (Join-Path $t 'overlay-*.png'), (Join-Path $t 'main-*.png') -ErrorAction SilentlyContinue

function Run([string[]] $testArgs) {
    $all = @('--data', "`"$data`"") + $testArgs
    $p = Start-Process $exe -ArgumentList $all -PassThru -Wait
    "exit $($p.ExitCode): $($testArgs -join ' ' -replace [regex]::Escape($t), '.')"
    foreach ($f in 'selftest-error.txt', 'error.log') {
        $path = Join-Path $data $f
        if (Test-Path $path) { Get-Content $path -Encoding UTF8 | Select-Object -First 25; Remove-Item $path }
    }
}

$img = "`"$t\sample-game.png`""
Run @('--test-overlay', $img, "`"$t\overlay-1.png`"", '--click', 'Räuber', '--save', '--save-sentence', '--report', "`"$t\report-1.txt`"")
Run @('--test-overlay', $img, "`"$t\overlay-2.png`"", '--click', 'ordentliche', '--save', '--report', "`"$t\report-2.txt`"")
Run @('--test-overlay', $img, "`"$t\overlay-3.png`"", '--click', 'schuldet', '--to', 'Gefallen', '--save', '--report', "`"$t\report-3.txt`"")
Run @('--test-overlay', $img, "`"$t\overlay-4.png`"", '--click', 'verschollenen', '--save', '--report', "`"$t\report-4.txt`"")
Run @('--test-overlay', $img, "`"$t\overlay-5.png`"", '--click', 'Straßen', '--save', '--report', "`"$t\report-5.txt`"")
Run @('--test-overlay', $img, "`"$t\overlay-6.png`"", '--click', 'Schwert', '--save', '--report', "`"$t\report-6.txt`"")
Run @('--test-overlay', $img, "`"$t\overlay-7.png`"", '--type', 'kragen', '--save', '--report', "`"$t\report-7.txt`"")
Run @('--test-main', "`"$t\main-0.png`"", '--tab', '0')
Run @('--test-main', "`"$t\main-1.png`"", '--tab', '1')
Run @('--test-main', "`"$t\main-2.png`"", '--tab', '2')
Run @('--test-capture', "`"$t\capture.txt`"")

"--- reports"
Get-ChildItem $t -Filter 'report-*.txt' | ForEach-Object { "[$($_.Name)]"; Get-Content $_.FullName -Encoding UTF8 | Where-Object { $_ -match 'read in|select|\[4\]' } }
"--- capture"; Get-Content (Join-Path $t 'capture.txt') -ErrorAction SilentlyContinue
"--- saved words"
if (Test-Path "$data\wordlist.json") {
    (Get-Content "$data\wordlist.json" -Encoding UTF8 -Raw | ConvertFrom-Json) | ForEach-Object { "$($_.Article) $($_.Word) [$($_.BaseForm)] = $($_.Translation) | $($_.Details) | $($_.Context) => $($_.ContextTranslation)" }
}
