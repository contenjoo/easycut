# Exercise the installed bytes with no system Node, npm, FFmpeg or existing render cache.
param([Parameter(Mandatory)][string]$InstallDir, [string]$Speech, [string]$Evidence)
$ErrorActionPreference = 'Stop'
$bin = (Resolve-Path "$InstallDir/resources/bin").Path
$assets = (Resolve-Path "$InstallDir/resources/generation").Path
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("easycut-installed-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
if (!$Evidence) { $Evidence = Join-Path $work 'previews' }
$env:EASYCUT_GENERATION_EVIDENCE = $Evidence
# The subsequent native suite links the tested runtime from the evidence directory.
$env:EASYCUT_GENERATION_RUNTIME = Join-Path $Evidence 'runtime'
$env:EASYCUT_HYPERFRAMES_RUNTIME = Join-Path $Evidence 'hyperframes-runtime-v1'
foreach ($runtime in @($env:EASYCUT_GENERATION_RUNTIME, $env:EASYCUT_HYPERFRAMES_RUNTIME)) {
    if (Test-Path $runtime) { throw "Installed runtime verification needs a fresh directory: $runtime" }
}
$env:EASYCUT_GENERATION_RESOURCES = $assets
$env:EASYCUT_GENERATION_FFMPEG = "$bin/ffmpeg.exe"
$env:EASYCUT_GENERATION_FFPROBE = "$bin/ffprobe.exe"
$env:PATH = "$bin;$env:SystemRoot\System32;$env:SystemRoot"
if (Get-Command npm -ErrorAction SilentlyContinue) { throw 'An external npm is visible to the test' }
try {
    if (!$Speech) {
        Add-Type -AssemblyName System.Speech
        $voice = New-Object System.Speech.Synthesis.SpeechSynthesizer
        $Speech = Join-Path $work 'spoken.wav'
        try {
            $voice.SetOutputToWaveFile($Speech)
            $voice.Speak('Today we are testing the video editor on Windows.')
        } finally { $voice.Dispose() }
    }
    & "$bin/node.exe" "$PSScriptRoot/../app/tests/installed-video-tools.cjs" $bin $Speech $work
    if ($LASTEXITCODE -ne 0) { throw 'Installed media tools test failed' }
    & "$bin/node.exe" "$PSScriptRoot/../app/tests/generation-integration.cjs"
    if ($LASTEXITCODE -ne 0) { throw 'Installed renderer test failed' }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
