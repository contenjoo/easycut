'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const {execFile} = require('node:child_process');
const {promisify} = require('node:util');
const run = promisify(execFile);

async function test() {
  const [bin, speech, work] = process.argv.slice(2);
  const cli = name => path.join(bin, name + '.exe');
  const wav = path.join(work, 'speech16.wav');
  const source = path.join(work, 'source.mp4');
  await run(cli('ffmpeg'), ['-loglevel','error','-i',speech,'-ar','16000','-ac','1',wav]);
  await run(cli('whisper-cli'), ['-m',path.join(bin,'../models/ggml-base.bin'),'-l','en','-f',wav,'-osrt','-of',path.join(work,'captions')]);
  const srt = fs.readFileSync(path.join(work,'captions.srt'),'utf8');
  assert.match(srt,/\d{2}:\d{2}:\d{2},\d{3} -->/);
  assert.match(srt,/testing|video|editor|Windows/i);
  await run(cli('ffmpeg'), ['-loglevel','error','-f','lavfi','-i','color=s=160x90:r=24:d=1','-c:v','libx264','-pix_fmt','yuv420p',source]);
  const original = fs.readFileSync(source);
  const server = http.createServer((req,res) => {
    res.writeHead(200, {'Content-Type':'video/mp4','Content-Length':original.length});
    res.end(original);
  });
  await new Promise((resolve,reject) => server.once('error',reject).listen(0,'127.0.0.1',resolve));
  try {
    const copied = path.join(work,'link.mp4');
    await run(cli('yt-dlp'), ['--ignore-config','--no-cache-dir','--ffmpeg-location',cli('ffmpeg'),'--js-runtimes','node:'+process.execPath,'-o',copied,'http://127.0.0.1:'+server.address().port+'/sample.mp4']);
    assert.deepEqual(fs.readFileSync(copied),original);
    const probe = await run(cli('ffprobe'), ['-v','error','-show_entries','stream=codec_name,width,height','-of','json',copied]);
    assert.deepEqual(JSON.parse(probe.stdout).streams[0], {codec_name:'h264',width:160,height:90});
  } finally { server.close(); }
  console.log('Installed FFmpeg, Whisper multilingual base and yt-dlp passed');
}
test().catch(error=>{console.error(error);process.exitCode=1;});
