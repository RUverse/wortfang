# Generates the app icon and a fake German RPG screenshot used for testing.
param(
    [Parameter(Mandatory)] [string] $IconPath,
    [Parameter(Mandatory)] [string] $SamplePath
)
Add-Type -AssemblyName System.Drawing

function New-IconPng([int] $size) {
    $bmp = New-Object System.Drawing.Bitmap $size, $size
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.TextRenderingHint = 'AntiAliasGridFit'
    $g.Clear([System.Drawing.Color]::Transparent)

    $r = [single]($size * 0.22)
    $d = $r * 2
    $w = [single]($size - 1)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($w - $d, 0, $d, $d, 270, 90)
    $path.AddArc($w - $d, $w - $d, $d, $d, 0, 90)
    $path.AddArc(0, $w - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    $bg = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 20, 24, 33))
    $g.FillPath($bg, $path)

    $amber = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 245, 184, 75))
    $font = New-Object System.Drawing.Font 'Georgia', ([single]($size * 0.56)), ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.Alignment = 'Center'; $fmt.LineAlignment = 'Center'
    $rect = New-Object System.Drawing.RectangleF 0, ([single]($size * -0.04)), $size, $size
    $g.DrawString('W', $font, $amber, $rect, $fmt)

    # underline: the "clickable word" motif
    $blue = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 140, 203, 255))
    $g.FillRectangle($blue, [single]($size * 0.24), [single]($size * 0.78), [single]($size * 0.52), [single]([Math]::Max(1, $size * 0.06)))
    $g.Dispose()

    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return ,$ms.ToArray()
}

$sizes = 16, 24, 32, 48, 64, 256
$pngs = $sizes | ForEach-Object { ,(New-IconPng $_) }
$fs = [System.IO.File]::Create($IconPath)
$bw = New-Object System.IO.BinaryWriter $fs
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $s = $sizes[$i]
    $dim = if ($s -ge 256) { 0 } else { $s }
    $bw.Write([byte]$dim); $bw.Write([byte]$dim); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32)
    $bw.Write([uint32]$pngs[$i].Length); $bw.Write([uint32]$offset)
    $offset += $pngs[$i].Length
}
foreach ($p in $pngs) { $bw.Write($p) }
$bw.Dispose(); $fs.Dispose()

# ── Fake game screenshot (1920x1080) ─────────────────────────────────────────
$W = 1920; $H = 1080
$bmp = New-Object System.Drawing.Bitmap $W, $H
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = 'AntiAlias'
$g.TextRenderingHint = 'AntiAlias'
$full = New-Object System.Drawing.Rectangle 0, 0, $W, $H
$sky = New-Object System.Drawing.Drawing2D.LinearGradientBrush $full, ([System.Drawing.Color]::FromArgb(255, 38, 52, 74)), ([System.Drawing.Color]::FromArgb(255, 92, 70, 58)), 90
$g.FillRectangle($sky, $full)
$hill = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 30, 40, 38))
$g.FillEllipse($hill, -300, 560, 1500, 900)
$g.FillEllipse($hill, 900, 620, 1600, 900)
$tower = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 24, 28, 34))
$g.FillRectangle($tower, 1380, 300, 110, 420)
$g.FillPolygon($tower, @((New-Object System.Drawing.Point 1360, 300), (New-Object System.Drawing.Point 1435, 190), (New-Object System.Drawing.Point 1510, 300)))

$white = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 236, 232, 222))
$gold = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 226, 190, 110))
$grey = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 190, 194, 204))
$panel = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(205, 12, 14, 20))
function Font([string] $name, [single] $px, [string] $style = 'Regular') {
    New-Object System.Drawing.Font $name, $px, ([System.Drawing.FontStyle]$style), ([System.Drawing.GraphicsUnit]::Pixel)
}

# quest tracker, top right
$g.FillRectangle($panel, 1420, 60, 440, 170)
$g.DrawString('Aktuelle Aufgabe', (Font 'Segoe UI' 22 'Bold'), $gold, 1440, 76)
$g.DrawString('Finde den verschollenen Händler', (Font 'Segoe UI' 21), $white, 1440, 116)
$g.DrawString('Durchsuche die Ruinen am Fluss', (Font 'Segoe UI' 19), $grey, 1440, 152)
$g.DrawString('Belohnung: 250 Goldmünzen', (Font 'Segoe UI' 19), $grey, 1440, 184)

# HUD, top left
$g.DrawString('Gesundheit  84 / 100', (Font 'Segoe UI' 20 'Bold'), $white, 60, 60)
$g.DrawString('Ausdauer  61 / 100', (Font 'Segoe UI' 20 'Bold'), $white, 60, 94)

# dialogue box
$g.FillRectangle($panel, 260, 760, 1400, 260)
$g.DrawString('Hauptmann Brandt', (Font 'Palatino Linotype' 30 'Bold'), $gold, 300, 780)
$lines = @(
    'Nimm dieses Schwert, Fremder. Die Straßen nach Süden sind gefährlich',
    'geworden, seit die Räuber das alte Kloster besetzt haben. Sprich mit dem',
    'Schmied, bevor du aufbrichst. Er schuldet mir noch einen Gefallen und wird dir eine or-',
    'dentliche Rüstung schmieden, wenn du ihm meinen Namen nennst.'
)
$y = 832
foreach ($line in $lines) {
    $g.DrawString($line, (Font 'Palatino Linotype' 31), $white, 300, $y)
    $y += 44
}
$g.DrawString('[E]  Weiter', (Font 'Segoe UI' 20), $grey, 1500, 986)

$g.Dispose()
$bmp.Save($SamplePath, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
"icon: $IconPath"
"sample: $SamplePath"
