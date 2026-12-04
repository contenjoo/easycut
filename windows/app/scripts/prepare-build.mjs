import './prepare-camera-backgrounds.mjs';
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

if (process.platform === 'win32') {
  const script = fileURLToPath(new URL('../../scripts/prepare-video-tools.ps1', import.meta.url));
  execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'RemoteSigned', '-File', script], {stdio:'inherit'});
}
