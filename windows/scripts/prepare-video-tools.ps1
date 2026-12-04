# Stage the complete x64 product payload. End users never run this script.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path "$PSScriptRoot/../..").Path
$resources = "$root/windows/app/src-tauri/resources"
$cache = Join-Path ([System.IO.Path]::GetTempPath()) 'easycut-windows-build'
$generation = "$resources/generation"
$nodeVersion = '22.23.5'
$ytVersion = '2026.11.23'
$specs = @{video='VideoRuntime'; hyperframes='HyperFrames'}
New-Item -ItemType Directory -Force -Path $cache, "$resources/bin", "$resources/licenses", "$resources/models" | Out-Null

function Get-Artifact($name, $url, $sha) {
    $dest = Join-Path $cache $name
    if (!(Test-Path -LiteralPath $dest) -or (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $sha) {
        $temp = "$dest.$([guid]::NewGuid()).part"
        try {
            Invoke-WebRequest -UseBasicParsing $url -OutFile $temp
            if ((Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash -ne $sha) { throw "Unexpected SHA-256 for $name" }
            Move-Item -LiteralPath $temp -Destination $dest -Force
        } finally {
            Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue
        }
    }
    return $dest
}

# CI stages once for its tests and Tauri checks the same payload before bundling.
$fingerprintFiles = @($PSCommandPath, "$PSScriptRoot/install-ffmpeg.ps1") +
    @(foreach ($spec in $specs.Values | Sort-Object) { "$root/Resources/$spec/package.json"; "$root/Resources/$spec/package-lock.json" })
$fingerprint = ($fingerprintFiles | ForEach-Object { (Get-FileHash $_ -Algorithm SHA256).Hash }) -join ' '
$stamp = "$resources/.video-tools-stamp"
$required = @('bin/ffmpeg.exe','bin/ffprobe.exe','bin/whisper-cli.exe','bin/whisper.dll','bin/node.exe','bin/yt-dlp.exe','models/ggml-base.bin',
              'generation/video-runtime-win-x64.tgz','generation/hyperframes-runtime-win-x64.tgz','generation/package-lock.json',
              'generation/hyperframes-package.json','generation/hyperframes-package-lock.json','licenses/Node-LICENSE.txt')
if ((Test-Path $stamp) -and ((Get-Content $stamp -Raw).Trim() -eq $fingerprint) -and
    (@($required | Where-Object { !(Test-Path "$resources/$_" -PathType Leaf) }).Count -eq 0)) { return }

& "$PSScriptRoot/install-ffmpeg.ps1"
$nodeZip = Get-Artifact "node-v$nodeVersion-win-x64.zip" "https://nodejs.org/dist/v$nodeVersion/node-v$nodeVersion-win-x64.zip" '4a191082e9706866830379d577d2cc8a50c776fcd9436a8d061b063ed0d9a0e3'
$whisperZip = Get-Artifact 'whisper-b5130.zip' 'https://github.com/ggml-org/whisper.cpp/releases/download/b5130/whisper-bin-x64.zip' 'f9ec6c52a2e949b62ab51fa21d0d497958f9e41c3010c157c4e42932d5316f3c'
$yt = Get-Artifact "yt-dlp-$ytVersion.exe" "https://github.com/yt-dlp/yt-dlp/releases/download/$ytVersion/yt-dlp.exe" '622ed48023cac1daa52a3bf3a6ac38f03514de214b5f0fa069389fd0f6d17e5c'
$model = Get-Artifact 'ggml-base.bin' 'https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base.bin?download=true' '60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe'

$work = Join-Path $cache ([guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $tar = "$env:SystemRoot/System32/tar.exe"
    New-Item -ItemType Directory -Path "$work/whisper" | Out-Null
    & $tar -xf $whisperZip -C "$work/whisper"
    if ($LASTEXITCODE -ne 0) { throw 'Could not extract whisper.cpp' }
    Get-ChildItem "$work/whisper" -Recurse -File -Include whisper-cli.exe,*.dll | Copy-Item -Destination "$resources/bin"
    Copy-Item -LiteralPath $yt -Destination "$resources/bin/yt-dlp.exe"
    Copy-Item -LiteralPath $model -Destination "$resources/models/ggml-base.bin"
    foreach ($notice in @('whisper.cpp-MIT.txt','Whisper-model-MIT.txt','yt-dlp-Unlicense.txt','yt-dlp-GPL-3.0.txt','yt-dlp-third-party.txt')) {
        Copy-Item "$root/vendor/licenses/$notice" "$resources/licenses"
    }
    & $tar -xf $nodeZip -C $work
    if ($LASTEXITCODE -ne 0) { throw 'Could not extract Node.js' }
    $node = "$work/node-v$nodeVersion-win-x64"
    Copy-Item "$node/node.exe" "$resources/bin/node.exe"
    Copy-Item "$node/LICENSE" "$resources/licenses/Node-LICENSE.txt"
    foreach ($variant in $specs.Keys) {
        $spec = "$root/Resources/$($specs[$variant])"
        $stage = "$work/$variant"
        New-Item -ItemType Directory -Path $stage | Out-Null
        Copy-Item "$spec/package.json","$spec/package-lock.json" $stage
        $prefix = if ($variant -eq 'hyperframes') { 'hyperframes-' } else { '' }
        Copy-Item "$spec/package.json" "$generation/${prefix}package.json"
        Copy-Item "$spec/package-lock.json" "$generation/${prefix}package-lock.json"
        Push-Location $stage
        try {
            & "$node/node.exe" "$node/node_modules/npm/bin/npm-cli.js" ci --include=optional --ignore-scripts --no-audit --no-fund --cache "$cache/npm"
            if ($LASTEXITCODE -ne 0) { throw "$variant npm ci failed" }
            $check = if ($variant -eq 'video') { '@remotion/compositor-win32-x64-msvc/remotion.exe' } else { '@img/sharp-win32-x64/lib/*.node' }
            if (!(Test-Path "node_modules/$check" -PathType Leaf)) { throw "Missing native $variant dependency: $check" }
            & $tar -czf "$work/$variant.tgz" node_modules
            if ($LASTEXITCODE -ne 0) { throw "Could not pack $variant" }
        } finally { Pop-Location }
        Move-Item "$work/$variant.tgz" "$generation/$variant-runtime-win-x64.tgz" -Force
    }
    foreach ($path in $required) {
        if (!(Test-Path "$resources/$path" -PathType Leaf)) { throw "Missing Windows resource: $path" }
    }
    Set-Content $stamp $fingerprint
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
