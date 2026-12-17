param(
    [string]$ProjectRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$AppVersion = '0.0.0',
    [int]$TestMode = 0,
    [string]$AppTitle = 'Collab Doodle',
    [string]$AppDescription = 'Shared canvas drawing for Nintendo 3DS',
    [string]$AppAuthor = 'Tommy'
)

$ErrorActionPreference = 'Stop'

if ($TestMode -notin @(0, 1, 2)) {
    throw "TestMode must be 0 (production), 1 (local test), or 2 (production smoke)."
}

if ($AppVersion -notmatch '^(\d+)\.(\d+)\.(\d+)$') {
    throw "AppVersion must contain exactly three numeric components: $AppVersion"
}
$versionMajor = [int]$Matches[1]
$versionMinor = [int]$Matches[2]
$versionPatch = [int]$Matches[3]
if ($versionMajor -gt 63 -or $versionMinor -gt 63 -or $versionPatch -gt 15) {
    throw "AppVersion exceeds the CIA title-version limits (63.63.15): $AppVersion"
}
$titleVersion = ($versionMajor -shl 10) -bor ($versionMinor -shl 4) -bor $versionPatch
if ($TestMode -eq 0 -and $titleVersion -le 0) {
    throw 'Production CIA title version must be greater than zero.'
}

if ($TestMode -eq 0) {
    $expectedProductionTitle = "Collab Doodle v$AppVersion"
    $expectedProductionDescription = "Shared canvas drawing for Nintendo 3DS - v$AppVersion"
    if ($AppTitle -ne $expectedProductionTitle -or $AppDescription -ne $expectedProductionDescription) {
        throw "Production CIA metadata must be '$expectedProductionTitle' / '$expectedProductionDescription'."
    }
}

function Assert-SmdhMetadata {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string[]]$ExpectedText,
        [string[]]$ForbiddenText = @()
    )

    $decoded = [System.Text.Encoding]::Unicode.GetString(
        [System.IO.File]::ReadAllBytes($Path)
    )

    foreach ($expected in $ExpectedText) {
        if (-not $decoded.Contains($expected)) {
            throw "$Label does not contain expected metadata '$expected': $Path"
        }
    }

    foreach ($forbidden in $ForbiddenText) {
        if ($decoded.Contains($forbidden)) {
            throw "$Label contains stale test metadata '$forbidden': $Path"
        }
    }
}

function Read-BigEndianUInt16 {
    param([byte[]]$Bytes, [int]$Offset)
    return [uint16]((([uint16]$Bytes[$Offset]) -shl 8) -bor $Bytes[$Offset + 1])
}

function Read-BigEndianUInt32 {
    param([byte[]]$Bytes, [int]$Offset)
    [uint64]$value = 0
    for ($i = 0; $i -lt 4; $i++) {
        $value = ($value -shl 8) -bor $Bytes[$Offset + $i]
    }
    return [uint32]$value
}

function Read-BigEndianUInt64 {
    param([byte[]]$Bytes, [int]$Offset)
    [uint64]$value = 0
    for ($i = 0; $i -lt 8; $i++) {
        $value = ($value -shl 8) -bor $Bytes[$Offset + $i]
    }
    return $value
}

function Align-CiaSection {
    param([uint64]$Value)
    return [uint64]([Math]::Floor(($Value + 0x3f) / 0x40) * 0x40)
}

function Assert-CiaIdentity {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][uint64]$ExpectedTitleId,
        [Parameter(Mandatory = $true)][uint16]$ExpectedTitleVersion
    )

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 0x20) {
        throw "CIA header is truncated: $Path"
    }

    [uint64]$headerSize = [BitConverter]::ToUInt32($bytes, 0x00)
    [uint64]$certSize = [BitConverter]::ToUInt32($bytes, 0x08)
    [uint64]$ticketSize = [BitConverter]::ToUInt32($bytes, 0x0c)
    [uint64]$tmdSize = [BitConverter]::ToUInt32($bytes, 0x10)
    [uint64]$certOffset = Align-CiaSection $headerSize
    [uint64]$ticketOffset = Align-CiaSection ($certOffset + $certSize)
    [uint64]$tmdOffset = Align-CiaSection ($ticketOffset + $ticketSize)
    if ($tmdSize -lt 0x1de -or $tmdOffset + $tmdSize -gt $bytes.Length) {
        throw "CIA TMD section is invalid: $Path"
    }

    $signatureType = Read-BigEndianUInt32 $bytes ([int]$tmdOffset)
    $signatureBlockSize = switch ($signatureType) {
        0x00010000 { 0x240 }
        0x00010001 { 0x140 }
        0x00010002 { 0x080 }
        0x00010003 { 0x240 }
        0x00010004 { 0x140 }
        0x00010005 { 0x080 }
        default { throw ('Unsupported CIA TMD signature type 0x{0:X8}' -f $signatureType) }
    }
    $bodyOffset = [int]($tmdOffset + $signatureBlockSize)
    $tmdEnd = [uint64]($tmdOffset + $tmdSize)
    if ($bodyOffset + 0xa0 -gt $tmdEnd) {
        throw "CIA TMD body is truncated: $Path"
    }

    $actualTitleId = Read-BigEndianUInt64 $bytes ($bodyOffset + 0x4c)
    $actualTitleVersion = Read-BigEndianUInt16 $bytes ($bodyOffset + 0x9c)
    $contentCount = Read-BigEndianUInt16 $bytes ($bodyOffset + 0x9e)
    if ($actualTitleId -ne $ExpectedTitleId) {
        throw ('CIA title ID mismatch: got 0x{0:X16}, expected 0x{1:X16}' -f $actualTitleId, $ExpectedTitleId)
    }
    if ($actualTitleVersion -ne $ExpectedTitleVersion) {
        throw "CIA title version mismatch: got $actualTitleVersion, expected $ExpectedTitleVersion"
    }
    if ($contentCount -le 0) {
        throw 'CIA TMD contains no content records.'
    }
    Write-Host ('Verified CIA identity: title=0x{0:X16} version={1}' -f $actualTitleId, $actualTitleVersion)
}

$makerom = Get-Command makerom.exe -ErrorAction SilentlyContinue
if (-not $makerom) {
    $candidate = 'C:\devkitPro\tools\bin\makerom.exe'
    if (Test-Path $candidate) {
        $makerom = [pscustomobject]@{ Source = $candidate }
    }
}

if (-not $makerom) {
    throw "makerom.exe was not found. Install the devkitPro 3DS CIA packaging tools, then rerun: make cia"
}

$bannertool = Get-Command bannertool.exe -ErrorAction SilentlyContinue
if (-not $bannertool) {
    $candidate = 'C:\devkitPro\tools\bin\bannertool.exe'
    if (Test-Path $candidate) {
        $bannertool = [pscustomobject]@{ Source = $candidate }
    }
}

if (-not $bannertool) {
    throw "bannertool.exe was not found. Install bannertool, then rerun: make cia"
}

$elf = Join-Path $ProjectRoot 'Doodle.elf'
$smdh = Join-Path $ProjectRoot 'Doodle.smdh'
$rsf = Join-Path $ProjectRoot 'cia.rsf'
$tempRsf = Join-Path $ProjectRoot 'build\cia.generated.rsf'
$bannerPng = Join-Path $ProjectRoot 'build\banner.png'
$bannerWav = Join-Path $ProjectRoot 'build\banner.wav'
$bannerBin = Join-Path $ProjectRoot 'build\banner.bin'
$iconBin = Join-Path $ProjectRoot 'build\icon.bin'
$cia = Join-Path $ProjectRoot 'Doodle.cia'

foreach ($required in @($elf, $smdh, $rsf)) {
    if (-not (Test-Path $required)) {
        throw "Required CIA input is missing: $required"
    }
}

$forbiddenProductionMetadata = @(
    'Collab Doodle TEST',
    'Test 1 build',
    'Test 2 build',
    'Local test build',
    'Production smoke'
)

Assert-SmdhMetadata `
    -Path $smdh `
    -Label '3DSX SMDH' `
    -ExpectedText @($AppTitle, $AppDescription) `
    -ForbiddenText $(if ($TestMode -eq 0) { $forbiddenProductionMetadata } else { @() })

$uniqueId = if ($TestMode -eq 1) { '0xCE476' } elseif ($TestMode -eq 2) { '0xCE477' } else { '0xCE475' }
$productCode = if ($TestMode -eq 1) { 'CTR-P-CDT1' } elseif ($TestMode -eq 2) { 'CTR-P-CDT2' } else { 'CTR-P-CDDL' }
$rsfText = [System.IO.File]::ReadAllText($rsf)
$rsfText = $rsfText -replace 'Title\s+: "[^"]+"', "Title                   : `"$AppTitle`""
$rsfText = $rsfText -replace 'ProductCode\s+: "CTR-P-[^"]+"', "ProductCode             : `"$productCode`""
$rsfText = $rsfText -replace 'UniqueId\s+: 0x[0-9A-Fa-f]+', "UniqueId                : $uniqueId"
[System.IO.Directory]::CreateDirectory((Split-Path -Parent $tempRsf)) | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($tempRsf, $rsfText, $utf8NoBom)

Add-Type -AssemblyName System.Drawing
$bitmap = New-Object System.Drawing.Bitmap 256, 128
$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
$graphics.Clear([System.Drawing.Color]::FromArgb(24, 33, 38))
$fontTitle = New-Object System.Drawing.Font 'Arial', 24, ([System.Drawing.FontStyle]::Bold)
$fontSub = New-Object System.Drawing.Font 'Arial', 12, ([System.Drawing.FontStyle]::Regular)
$brushWhite = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(245, 248, 250))
$brushAccent = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(94, 234, 212))
$bannerTitle = if ($TestMode -eq 0) { 'Collab Doodle' } else { "Collab Doodle T$TestMode" }
$bannerSubtitle = if ($TestMode -eq 0) { 'doodle.7db.pw' } elseif ($TestMode -eq 1) { 'Local test build' } else { 'Production smoke' }
$graphics.DrawString($bannerTitle, $fontTitle, $brushWhite, 18, 26)
$graphics.DrawString("v$AppVersion", $fontSub, $brushAccent, 20, 66)
$graphics.DrawString($bannerSubtitle, $fontSub, $brushWhite, 20, 88)
$graphics.Dispose()
$bitmap.Save($bannerPng, [System.Drawing.Imaging.ImageFormat]::Png)
$bitmap.Dispose()

$sampleRate = 22050
$seconds = 1
$samples = $sampleRate * $seconds
$dataSize = $samples * 2
$writer = New-Object System.IO.BinaryWriter([System.IO.File]::Open($bannerWav, [System.IO.FileMode]::Create))
$writer.Write([System.Text.Encoding]::ASCII.GetBytes('RIFF'))
$writer.Write([int](36 + $dataSize))
$writer.Write([System.Text.Encoding]::ASCII.GetBytes('WAVEfmt '))
$writer.Write([int]16)
$writer.Write([int16]1)
$writer.Write([int16]1)
$writer.Write([int]$sampleRate)
$writer.Write([int]($sampleRate * 2))
$writer.Write([int16]2)
$writer.Write([int16]16)
$writer.Write([System.Text.Encoding]::ASCII.GetBytes('data'))
$writer.Write([int]$dataSize)
for ($i = 0; $i -lt $samples; $i++) {
    $writer.Write([int16]0)
}
$writer.Close()

foreach ($generatedFile in @($bannerBin, $iconBin, $cia)) {
    if (Test-Path -LiteralPath $generatedFile) {
        Remove-Item -LiteralPath $generatedFile -Force
    }
}

& $bannertool.Source makebanner -i $bannerPng -a $bannerWav -o $bannerBin
if ($LASTEXITCODE -ne 0) {
    throw "bannertool makebanner failed with exit code $LASTEXITCODE"
}

& $bannertool.Source makesmdh -s "$AppTitle" -l "$AppDescription" -p "$AppAuthor" -i (Join-Path $ProjectRoot 'icon.png') -o $iconBin
if ($LASTEXITCODE -ne 0) {
    throw "bannertool makesmdh failed with exit code $LASTEXITCODE"
}

Assert-SmdhMetadata `
    -Path $iconBin `
    -Label 'CIA icon SMDH' `
    -ExpectedText @($AppTitle, $AppDescription) `
    -ForbiddenText $(if ($TestMode -eq 0) { $forbiddenProductionMetadata } else { @() })

& $makerom.Source `
    -f cia `
    -target t `
    -ver $titleVersion `
    -exefslogo `
    -o $cia `
    -elf $elf `
    -rsf $tempRsf `
    -banner $bannerBin `
    -icon $iconBin

if ($LASTEXITCODE -ne 0) {
    throw "makerom failed with exit code $LASTEXITCODE"
}

Assert-SmdhMetadata `
    -Path $cia `
    -Label 'CIA package' `
    -ExpectedText @($AppTitle, $AppDescription) `
    -ForbiddenText $(if ($TestMode -eq 0) { $forbiddenProductionMetadata } else { @() })

$expectedTitleId = if ($TestMode -eq 1) {
    [uint64]0x000400000CE47600
} elseif ($TestMode -eq 2) {
    [uint64]0x000400000CE47700
} else {
    [uint64]0x000400000CE47500
}
Assert-CiaIdentity -Path $cia -ExpectedTitleId $expectedTitleId -ExpectedTitleVersion $titleVersion

Write-Host "Built CIA: $cia"
