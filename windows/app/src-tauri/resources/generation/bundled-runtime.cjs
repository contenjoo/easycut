'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {execFile} = require('node:child_process');
const {promisify} = require('node:util');
const extract = promisify(execFile);

// The installer owns the archive. Publish only a complete node_modules directory;
// interrupted extraction leaves the previous runtime and projects untouched.
async function installBundledRuntime(runtimeDir, variant, isReady) {
  const archive = path.join(__dirname, variant + '-runtime-win-x64.tgz');
  if (process.platform !== 'win32' || !fs.existsSync(archive)) return false;
  if (isReady(runtimeDir)) return true;

  fs.mkdirSync(runtimeDir, {recursive:true});
  const stage = fs.mkdtempSync(path.join(runtimeDir, '.unpack-'));
  const modules = path.join(runtimeDir, 'node_modules');
  const previous = path.join(stage, 'previous');
  let retainBackup = false;
  try {
    const tar = path.join(process.env.SystemRoot, 'System32', 'tar.exe');
    await extract(tar, ['-xf', archive, '-C', stage], {windowsHide:true, timeout:300000});
    if (!isReady(stage)) throw new Error('설치본의 영상 도구가 완전하지 않습니다.');
    if (isReady(runtimeDir)) return true; // Another worker completed installation.
    if (fs.existsSync(modules)) fs.renameSync(modules, previous);
    try {
      fs.renameSync(path.join(stage, 'node_modules'), modules);
    } catch (error) {
      if (!isReady(runtimeDir)) {
        if (fs.existsSync(previous) && !fs.existsSync(modules)) {
          retainBackup = true;
          fs.renameSync(previous, modules);
          retainBackup = false;
        }
        throw error;
      }
    }
    return true;
  } catch (error) {
    if (isReady(runtimeDir)) return true;
    throw new Error('EasyCut 설치본에서 영상 도구를 준비하지 못했습니다. 디스크 공간과 설치 상태를 확인하세요.', {cause:error});
  } finally {
    if (!retainBackup) fs.rmSync(stage, {recursive:true, force:true, maxRetries:3});
  }
}

module.exports = {installBundledRuntime};
