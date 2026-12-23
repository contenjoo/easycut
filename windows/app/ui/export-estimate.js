export function estimateBytes(project, width, height, format, maxMB) {
  let duration = 0, video = 0, seconds = 0, sound = false;
  const assets = new Map(project.assets.map(a => [a.id, a]));
  const pixels = width * height * (project.fps || 30);
  for (const track of project.tracks) for (const clip of track.clips) {
    const span = Math.max(0, (clip.sourceOut - clip.sourceIn) / (clip.speed || 1));
    duration = Math.max(duration, clip.start + span);
    const a = assets.get(clip.assetID);
    if (!a) continue;
    if (!track.muted && a.hasAudio && (clip.volume ?? 1) > 0.001) sound = true;
    if (track.hidden || a.kind !== "video") continue;
    const density = a.sourceVideoRate / (a.width * a.height * (a.sourceFPS || 30));
    const rate = density > 0 ? Math.min(0.25, density * 1.15) : 0.16;
    video += span * pixels * rate;
    seconds += span;
  }
  const audio = sound ? 192000 : 4000;
  const visual = Math.max(14000, video / Math.max(1, duration, seconds));
  const rate = format === "m4a" ? audio : format === "prores" ? 2.36 * pixels + 1536000 :
    visual * (format === "hevc" ? 0.68 : 1) + audio;
  const raw = Math.ceil(rate * duration / 8 + 2400 + duration * 480);
  return maxMB && format !== "prores" && raw > maxMB * 1e6 ? maxMB * 950000 : raw;
}

export function displayBytes(n) {
  if (n >= 1e9) return (n / 1e9).toFixed(2) + " GB";
  if (n >= 1e6) return (n / 1e6).toFixed(2) + " MB";
  return Math.max(1, Math.round(n / 1000)) + " KB";
}

export function showExportProgress(box, job, L) {
  const el = box.querySelector("#e-status");
  const pr = box.querySelector("#e-pr");
  if (!el) return;
  if (!pr) {
    el.textContent = L("정밀 계산 중") + " " + Math.min(99, Math.floor(job.value * 100)) + "%";
    return;
  }
  if (job.saving) {
    pr.removeAttribute("value");
    el.textContent = L("저장 중…");
  } else {
    pr.value = Math.min(0.99, job.value ?? 0);
    el.textContent = job.value == null ? L("준비 중…") : L("내보내는 중…") + " " + Math.floor(pr.value * 100) + "%";
  }
}
