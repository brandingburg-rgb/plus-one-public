param(
    [Parameter(Mandatory)][string]$ReleaseZip,
    [Parameter(Mandatory)][string]$OutputIpa
)

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 does not load the ZIP classes by default.
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Set-UnixZipCreator([string]$Path) {
    # ZIP readers use the host byte to decide whether the stored Unix modes apply.
    # ZipArchive copies the modes but writes a Windows host byte on Windows.
    $file = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite)
    $central = [IO.BinaryReader]::new($file)
    try {
        $end = $file.Length - 22
        if ($end -lt 0) { throw 'Missing ZIP directory.' }
        $file.Position = $end
        if ($central.ReadUInt32() -ne 0x06054b50) { throw 'Unexpected ZIP directory footer.' }
        $file.Position = $end + 10
        $count = $central.ReadUInt16()
        $size = [long]$central.ReadUInt32()
        $offset = [long]$central.ReadUInt32()
        if ($offset + $size -ne $end) { throw 'Expected an ordinary ZIP directory.' }
        $file.Position = $offset
        for ($index = 0; $index -lt $count; $index++) {
            $entry = $file.Position
            if ($entry + 46 -gt $end -or $central.ReadUInt32() -ne 0x02014b50) {
                throw 'Invalid central ZIP entry.'
            }
            $file.Position = $entry + 5
            $file.WriteByte(3)
            $file.Position = $entry + 28
            $nameLength = $central.ReadUInt16()
            $extraLength = $central.ReadUInt16()
            $commentLength = $central.ReadUInt16()
            $file.Position = $entry + 46 + $nameLength + $extraLength + $commentLength
        }
        if ($file.Position -ne $end) { throw 'Truncated ZIP directory.' }
    } finally {
        $central.Dispose()
    }
}

$sourcePath = (Resolve-Path -LiteralPath $ReleaseZip).Path
$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputIpa)
if ($sourcePath -eq $destination -or [IO.Path]::GetExtension($destination) -ne '.ipa') { throw 'Choose a separate .ipa output path.' }
$null = New-Item -ItemType Directory -Force -Path ([IO.Path]::GetDirectoryName($destination))
$source = [IO.Compression.ZipFile]::OpenRead($sourcePath)
$temporary = "$destination.$([guid]::NewGuid().ToString('N')).tmp"
try {
    $app = @($source.Entries | Where-Object { $_.FullName -cmatch '^PlusOne\.app/' })
    $binary = $source.GetEntry('PlusOne.app/PlusOne')
    if (-not $binary -or -not $source.GetEntry('PlusOne.app/Info.plist')) {
        throw 'The release ZIP must contain PlusOne.app/PlusOne and Info.plist.'
    }
    if (($binary.ExternalAttributes -band 0x00400000) -eq 0) {
        throw 'The application executable is missing its Unix execution bit.'
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $app) {
        if ($entry.FullName -match '\\|:|(?:^|/)\.\.?(/|$)' -or -not $seen.Add($entry.FullName)) {
            throw "Unsafe or duplicate app entry: $($entry.FullName)"
        }
        if ($entry.FullName -match 'embedded\.mobileprovision$|/_CodeSignature/') {
            throw 'Expected an unsigned build without a provisioning profile.'
        }
    }
    $stream = $binary.Open()
    $reader = [IO.BinaryReader]::new($stream)
    try {
        if ($reader.ReadUInt32() -ne 4277009103 -or $reader.ReadUInt32() -ne 16777228) {
            throw 'Expected a little-endian arm64 Mach-O.'
        }
        $null = $reader.ReadUInt32()
        if ($reader.ReadUInt32() -ne 2) { throw 'Expected a Mach-O executable.' }
        $commands = $reader.ReadUInt32()
        $commandBytes = [long]$reader.ReadUInt32()
        if ($commands -gt 4096 -or $commandBytes -gt $binary.Length - 32) { throw 'Invalid Mach-O commands.' }
        $null = $reader.ReadBytes(8)
        $isDevice = $false
        $minimum = $null
        for ($index = 0; $index -lt $commands; $index++) {
            $kind = $reader.ReadUInt32()
            $size = [long]$reader.ReadUInt32()
            if ($size -lt 8 -or $size -gt $commandBytes -or $size -gt 1048576) { throw 'Invalid Mach-O command.' }
            $data = $reader.ReadBytes([int]($size - 8))
            if ($data.Length -ne $size - 8) { throw 'Truncated Mach-O command.' }
            $commandBytes -= $size
            if ($kind -eq 50 -and $data.Length -ge 16) {
                $isDevice = [BitConverter]::ToUInt32($data, 0) -eq 2
                $version = [BitConverter]::ToUInt32($data, 4)
                $minimum = '{0}.{1}.{2}' -f ($version -shr 16), (($version -shr 8) -band 255), ($version -band 255)
            }
            if ($kind -in @(33, 44) -and $data.Length -ge 12 -and [BitConverter]::ToUInt32($data, 8) -ne 0) {
                throw 'The input contains an encrypted executable.'
            }
        }
        if (!$isDevice -or $commandBytes -ne 0) { throw 'Expected the iOS device platform, not a simulator.' }
    } finally {
        $reader.Dispose()
    }

    $archive = [IO.Compression.ZipFile]::Open($temporary, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($entry in $app) {
            $packed = $archive.CreateEntry("Payload/$($entry.FullName)")
            $packed.ExternalAttributes = $entry.ExternalAttributes
            $packed.LastWriteTime = $entry.LastWriteTime
            if ($entry.FullName.EndsWith('/')) { continue }
            $entryStream = $entry.Open()
            $output = $packed.Open()
            try { $entryStream.CopyTo($output) } finally { $output.Dispose(); $entryStream.Dispose() }
        }
    } finally {
        $archive.Dispose()
    }
    Set-UnixZipCreator $temporary
    $check = [IO.Compression.ZipFile]::OpenRead($temporary)
    try {
        if ($check.Entries.Count -ne $app.Count -or
            -not $check.GetEntry('Payload/PlusOne.app/PlusOne') -or
            -not $check.GetEntry('Payload/PlusOne.app/Info.plist')) { throw 'Invalid IPA payload.' }
    } finally {
        $check.Dispose()
    }
    if (Test-Path -LiteralPath $destination) { [IO.File]::Delete($destination) }
    [IO.File]::Move($temporary, $destination)
    [pscustomobject]@{ File = $destination; Architecture = 'arm64'; Platform = 'iOS device'
        MinimumOS = $minimum; SHA256 = (Get-FileHash -LiteralPath $destination).Hash }
} finally {
    $source.Dispose()
    if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
}
