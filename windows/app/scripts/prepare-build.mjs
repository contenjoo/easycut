import './prepare-camera-backgrounds.mjs';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

if (process.platform === 'win32') {
  const script = fileURLToPath(new URL('../../scripts/prepare-video-tools.ps1', import.meta.url));
  const args = ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'RemoteSigned', '-File', script];
  // Each PowerShell edition discovers its own built-in modules (including Get-FileHash).
  const env = {...process.env};
  for (const key of Object.keys(env)) {
    if (key.toLowerCase() === 'psmodulepath') delete env[key];
  }
  const options = {env, stdio:'inherit'};
  let result = spawnSync('pwsh.exe', args, options);
  if (result.error?.code === 'ENOENT') result = spawnSync('powershell.exe', args, options);
  if (result.error) throw result.error;
  process.exitCode = result.status ?? 1;
}
