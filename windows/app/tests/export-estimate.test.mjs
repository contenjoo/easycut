import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
const source = await readFile(new URL("../ui/export-estimate.js", import.meta.url));
const { estimateBytes, displayBytes, showExportProgress } = await import("data:text/javascript;base64," + source.toString("base64"));
const fixture = rate => ({
  assets: [{id:"v",kind:"video",width:1280,height:720,sourceVideoRate:rate,sourceFPS:30,hasAudio:true}],
  fps:30, tracks:[{clips:[{assetID:"v",start:0,sourceIn:0,sourceOut:30,speed:1}]}],
});
test("source rate, audio, resolution and cap affect the first size estimate", () => {
  const video = fixture(5000000);
  const full = estimateBytes(video,1280,720,"mp4",0);
  assert.ok(full > estimateBytes(fixture(40000),1280,720,"mp4",0));
  assert.ok(full > estimateBytes(video,640,360,"mp4",0));
  assert.ok(estimateBytes(video,1280,720,"mp4",5) <= 5000000);
  assert.equal(estimateBytes(video,1280,720,"m4a",0), estimateBytes(video,640,360,"m4a",0));
  assert.ok(estimateBytes(video,1280,720,"prores",5) > full);
  video.tracks[0].muted = true;
  assert.ok(full > estimateBytes(video,1280,720,"mp4",0));
});
test("display uses the same decimal units as the export cap", () => {
  assert.equal(displayBytes(123456),"123 KB");
  assert.equal(displayBytes(5000000),"5.00 MB");
  assert.equal(displayBytes(2340000000),"2.34 GB");
});

test("export keeps measured progress when the dialog changes and labels the copy stage", () => {
  const label = {};
  const bar = { removeAttribute(key) { delete this[key]; } };
  let exporting = false;
  const box = { querySelector: sel => sel === "#e-status" ? label : exporting ? bar : null };
  const show = job => showExportProgress(box, job, text => text);
  show({value: 0.47});
  assert.equal(label.textContent, "정밀 계산 중 47%");
  exporting = true;
  show({});
  assert.equal(label.textContent, "준비 중…");
  show({value: 0.47});
  assert.equal(bar.value, 0.47);
  assert.equal(label.textContent, "내보내는 중… 47%");
  show({value: 1});
  assert.equal(bar.value, 0.99);
  show({saving: true});
  assert.equal(label.textContent, "저장 중…");
  assert.equal(bar.value, undefined);
});
