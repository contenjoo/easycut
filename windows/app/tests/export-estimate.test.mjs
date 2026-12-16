import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
const source = await readFile(new URL("../ui/export-estimate.js", import.meta.url));
const { estimateBytes, displayBytes } = await import("data:text/javascript;base64," + source.toString("base64"));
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
