//! EasyCut for Windows — Tauri 백엔드. 편집 규칙은 easycut-core, 화면은 ui/ (HTML·JS).
mod ai;
mod ai_tools;
mod gemini;
mod generation;
mod clicks;
mod control;
mod edits;
mod effect_edit;
mod export;
mod export_preview;
mod fonts;
mod link;
mod media;
mod privacy;
mod record;
mod recovery;
mod review_tools;
mod selftest;
mod stt;
mod studio;
mod youtube;
mod tools;
mod update;

pub use control::run_mcp;

pub use selftest::run as selftest;

use easycut_core::silence::{auto_threshold, loudness, SilenceSettings};
use easycut_core::transcript_ops::{deletion_ranges, srt};
use easycut_core::{Caption, Id, MediaKind, Project};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use tauri::{AppHandle, Emitter, Manager, State};

#[derive(Default)]
struct Editor {
    natural_edit_backup: Option<Project>,
    project: Project,
    path: Option<PathBuf>,
    undo: Vec<Project>,
    redo: Vec<Project>,
    dirty: bool,
    loudness: HashMap<Id, Vec<f32>>,
    /// 바뀔 때마다 늘어난다 (자동 저장·복구 파일이 새로 써야 하는지 판단)
    rev: u64,
    /// 복사한 클립 (트랙, 클립)
    clipboard: Vec<(usize, easycut_core::Clip)>,
}

impl Editor {
    fn begin_natural_edit(&mut self) { self.natural_edit_backup = Some(self.project.clone()); }
    fn restore_natural_edit(&mut self) -> Res<()> {
        let backup = self.natural_edit_backup.take().ok_or("복원할 초안이 없습니다")?;
        self.apply(|p| *p = backup);
        Ok(())
    }

    fn apply(&mut self, f: impl FnOnce(&mut Project)) {
        let before = self.project.clone();
        f(&mut self.project);
        self.project.normalize();
        if self.project != before {
            self.undo.push(before);
            if self.undo.len() > 300 {
                self.undo.remove(0);
            }
            self.redo.clear();
            self.dirty = true;
            self.rev += 1;
        }
    }

    /// 되돌려도 그 뒤에 만든 대본은 남긴다 (맥과 같음: 음성 인식을 다시 하지 않아도 되게)
    fn keep_words(&mut self, from: &Project) {
        for a in &mut self.project.assets {
            if a.words.is_none() {
                if let Some(w) = from.assets.iter().find(|x| x.id == a.id).and_then(|x| x.words.clone()) {
                    a.words = Some(w);
                }
            }
        }
    }

    fn undo_step(&mut self) -> bool {
        let Some(prev) = self.undo.pop() else { return false };
        let cur = std::mem::replace(&mut self.project, prev);
        self.keep_words(&cur);
        self.redo.push(cur);
        self.dirty = true;
        self.rev += 1;
        true
    }

    fn redo_step(&mut self) -> bool {
        let Some(next) = self.redo.pop() else { return false };
        let cur = std::mem::replace(&mut self.project, next);
        self.undo.push(cur);
        self.dirty = true;
        self.rev += 1;
        true
    }

    fn snapshot(&self) -> Value {
        let fillers = self.project.filler_word_ids();
        let words: Vec<Value> = self
            .project
            .timeline_words()
            .iter()
            .map(|w| {
                let id = w.id();
                json!({ "id": id, "text": w.word.text, "start": w.start, "end": w.end,
                        "asset": w.asset_id, "word": w.word.id, "filler": fillers.contains(&id) })
            })
            .collect();
        // 파일이 없는 미디어 (다른 컴퓨터에서 만든 프로젝트, 옮기거나 지운 파일)
        let missing: Vec<Id> = self.project.assets.iter().filter(|a| !std::path::Path::new(&a.path).exists()).map(|a| a.id).collect();
        json!({
            "words": words,
            "missing": missing,
            "project": self.project,
            "path": self.path.as_ref().map(|p| p.to_string_lossy().to_string()),
            "dirty": self.dirty,
            "canUndo": !self.undo.is_empty(),
            "canRedo": !self.redo.is_empty(),
        })
    }
}

/// 화면 쪽 상태 (AI가 재생헤드·선택을 알아야 할 때)
#[derive(Clone, Default, serde::Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct UiState {
    time: f64,
    selection: Vec<String>,
    mark_in: Option<f64>,
    mark_out: Option<f64>,
    /// 음성 인식 언어 ("ko", "en", "auto" …)
    language: String,
}

struct AppState {
    editor: Mutex<Editor>,
    cancel: Arc<AtomicBool>,
    ui: Mutex<UiState>,
}

type Res<T> = Result<T, String>;

fn with<T>(st: &State<AppState>, f: impl FnOnce(&mut Editor) -> T) -> T {
    let mut e = st.editor.lock().unwrap();
    f(&mut e)
}

fn job(app: &AppHandle, id: &str, value: f64, message: &str) {
    let _ = app.emit("job", json!({ "id": id, "value": value, "message": message }));
}

fn changed(app: &AppHandle, st: &State<AppState>) -> Value {
    let v = with(st, |e| e.snapshot());
    let _ = app.emit("project", &v);
    v
}

/// 프로젝트가 바뀐 것을 화면에 알린다 (명령 밖: AI 도구, 제어 서버)
fn emit_state(app: &AppHandle) -> Value {
    let v = app.state::<AppState>().editor.lock().unwrap().snapshot();
    let _ = app.emit("project", &v);
    v
}

// MARK: 프로젝트

#[tauri::command]
fn natural_edit_backup(app: AppHandle, st: State<AppState>) -> Res<()> {
    if ai::is_busy(&app) { return Err("AI 편집이 끝난 뒤 사용하세요.".into()); }
    with(&st, |e| e.begin_natural_edit());
    Ok(())
}

#[tauri::command]
fn natural_edit_restore(app: AppHandle, st: State<AppState>) -> Res<Value> {
    if ai::is_busy(&app) { return Err("AI 편집이 끝난 뒤 복원하세요.".into()); }
    with(&st, |e| e.restore_natural_edit())?;
    Ok(changed(&app, &st))
}

#[tauri::command]
fn get_state(st: State<AppState>) -> Value {
    with(&st, |e| e.snapshot())
}

#[tauri::command]
fn new_project(app: AppHandle, st: State<AppState>) -> Value {
    with(&st, |e| *e = Editor::default());
    recovery::clear();
    changed(&app, &st)
}

#[tauri::command]
fn open_project(app: AppHandle, st: State<AppState>, path: String) -> Res<Value> {
    let data = std::fs::read_to_string(&path).map_err(|e| format!("프로젝트를 열 수 없습니다: {e}"))?;
    let p = Project::from_json(&data).map_err(|e| format!("프로젝트를 열 수 없습니다: {e}"))?;
    with(&st, |e| {
        *e = Editor::default();
        e.project = p;
        e.path = Some(PathBuf::from(&path));
    });
    recovery::clear();
    recovery::add_recent(&path);
    restore_assets(&app, PathBuf::from(&path).parent().map(PathBuf::from));
    Ok(changed(&app, &st))
}

/// 열자마자: 없는 파일은 프로젝트 폴더에서 같은 이름을 찾아 다시 잇고, 변환본이 지워졌으면 원본으로 다시 만든다 (맥과 같음)
fn restore_assets(app: &AppHandle, dir: Option<PathBuf>) {
    let app = app.clone();
    std::thread::spawn(move || {
        let st = app.state::<AppState>();
        let assets: Vec<_> = st.editor.lock().unwrap().project.assets.iter().filter(|a| !std::path::Path::new(&a.path).exists()).cloned().collect();
        let mut fixed = vec![];
        for a in assets {
            let file = std::path::Path::new(&a.path.replace('\\', "/")).file_name().map(|f| f.to_os_string());
            // 1) 원본이 있으면 변환본을 다시 만든다
            if let Some(orig) = a.original_path.as_ref().filter(|o| std::path::Path::new(o).exists()) {
                if let Ok((na, _)) = prepare_media(&app, std::path::Path::new(orig)) {
                    fixed.push((a.id, na.path));
                    continue;
                }
            }
            // 2) 프로젝트 폴더(와 그 안 폴더 하나)에서 같은 이름
            if let (Some(d), Some(f)) = (dir.as_ref(), file) {
                let mut cands = vec![d.join(&f)];
                if let Ok(rd) = std::fs::read_dir(d) {
                    cands.extend(rd.flatten().filter(|e| e.path().is_dir()).map(|e| e.path().join(&f)));
                }
                if let Some(found) = cands.into_iter().find(|p| p.is_file()) {
                    fixed.push((a.id, found.to_string_lossy().to_string()));
                }
            }
        }
        if fixed.is_empty() {
            return;
        }
        {
            let mut e = st.editor.lock().unwrap();
            for (id, path) in &fixed {
                if let Some(a) = e.project.assets.iter_mut().find(|a| a.id == *id) {
                    a.path = path.clone();
                }
            }
            e.dirty = true;
            e.rev += 1;
        }
        emit_state(&app);
        let _ = app.emit("toast", json!({ "text": format!("없는 파일 {}개를 다시 연결했습니다", fixed.len()) }));
    });
}

/// 미디어의 작은 장면 그림들 [(시간, 파일 경로)]
#[tauri::command]
async fn media_thumbs(st: State<'_, AppState>, asset: Id, count: usize) -> Res<Vec<(f64, String)>> {
    let a = with(&st, |e| e.project.assets.iter().find(|a| a.id == asset).cloned()).ok_or("미디어가 없습니다")?;
    if a.kind == MediaKind::Audio {
        return Ok(vec![]);
    }
    let id = asset.to_string();
    tauri::async_runtime::spawn_blocking(move || {
        media::thumbnails(&id, std::path::Path::new(&a.path), if a.kind == MediaKind::Image { 0.0 } else { a.duration }, if a.kind == MediaKind::Image { 1 } else { count.clamp(1, 120) })
            .into_iter()
            .map(|(t, p)| (t, p.to_string_lossy().to_string()))
            .collect()
    })
    .await
    .map_err(|e| e.to_string())
}

/// 파형 (50ms마다 0~1)
#[tauri::command]
async fn media_peaks(st: State<'_, AppState>, asset: Id) -> Res<Vec<f32>> {
    let a = with(&st, |e| e.project.assets.iter().find(|a| a.id == asset).cloned()).ok_or("미디어가 없습니다")?;
    if !a.has_audio {
        return Ok(vec![]);
    }
    tauri::async_runtime::spawn_blocking(move || media::peaks(std::path::Path::new(&a.path))).await.map_err(|e| e.to_string())?
}

/// 없는 파일을 사용자가 고른 파일로 다시 잇기 (같은 미디어 id 유지)
#[tauri::command]
async fn relink_asset(app: AppHandle, asset: Id, path: String) -> Res<Value> {
    let a2 = app.clone();
    let (na, _) = tauri::async_runtime::spawn_blocking(move || prepare_media(&a2, std::path::Path::new(&path))).await.map_err(|e| e.to_string())??;
    {
        let st = app.state::<AppState>();
        let mut e = st.editor.lock().unwrap();
        e.apply(|p| {
            if let Some(a) = p.assets.iter_mut().find(|a| a.id == asset) {
                a.path = na.path.clone();
                a.original_path = na.original_path.clone();
                if na.width > 0.0 {
                    a.width = na.width;
                    a.height = na.height;
                }
                if na.duration > 0.0 {
                    a.duration = na.duration;
                }
            }
        });
    }
    Ok(emit_state(&app))
}

#[tauri::command]
fn save_project(app: AppHandle, st: State<AppState>, path: Option<String>) -> Res<Value> {
    let (json, target) = with(&st, |e| {
        let target = path.map(PathBuf::from).or_else(|| e.path.clone());
        (e.project.to_json(), target)
    });
    let target = target.ok_or("저장할 위치가 없습니다.")?;
    tools::write_atomic(&target, json.map_err(|e| e.to_string())?.as_bytes()).map_err(|e| format!("저장 실패: {e}"))?;
    recovery::add_recent(&target.to_string_lossy());
    with(&st, |e| {
        e.path = Some(target);
        e.dirty = false;
    });
    recovery::clear();
    Ok(changed(&app, &st))
}

#[tauri::command]
fn undo(app: AppHandle, st: State<AppState>) -> Value {
    with(&st, |e| e.undo_step());
    changed(&app, &st)
}

#[tauri::command]
fn redo(app: AppHandle, st: State<AppState>) -> Value {
    with(&st, |e| e.redo_step());
    changed(&app, &st)
}

// MARK: 가져오기

/// 파일 하나 가져올 준비: 필요하면 H.264 MP4로 바꾼 뒤 정보 읽기. (미디어, 안에 있던 자막)
fn prepare_media(app: &AppHandle, path: &std::path::Path) -> Res<(easycut_core::MediaAsset, Vec<Caption>)> {
    if !media::needs_conversion(path) {
        return Ok((media::probe(path)?, vec![]));
    }
    let cancel = app.state::<AppState>().cancel.clone();
    cancel.store(false, Ordering::SeqCst);
    let a2 = app.clone();
    let r = media::convert(path, |v, m| job(&a2, "convert", v, &m), || cancel.load(Ordering::SeqCst));
    job(app, "convert", 1.0, "");
    let (out, caps) = r?;
    let mut a = media::probe(&out)?;
    a.name = media::name_of(path);
    a.original_path = Some(path.to_string_lossy().to_string());
    Ok((a, caps))
}

#[tauri::command]
async fn import_files(app: AppHandle, st: State<'_, AppState>, paths: Vec<String>, place: Option<(usize, f64)>) -> Res<Value> {
    let a2 = app.clone();
    let probed = tauri::async_runtime::spawn_blocking(move || {
        paths.iter().map(|p| prepare_media(&a2, &PathBuf::from(p))).collect::<Vec<_>>()
    })
    .await
    .map_err(|e| e.to_string())?;
    let mut errors = vec![];
    let mut added = vec![];
    let mut subs: Vec<Caption> = vec![];
    for r in probed {
        match r {
            Ok((a, c)) => {
                if subs.is_empty() {
                    subs = c;
                }
                added.push(a)
            }
            Err(e) => errors.push(e),
        }
    }
    with(&st, |e| {
        let was_empty = e.project.duration() <= 0.0;
        let mut cursor = place.map_or(0.0, |x| x.1);
        e.apply(|p| {
            for a in &added {
                if let Some(ex) = p.assets.iter().find(|x| x.path == a.path || x.original_path.as_deref() == a.original_path.as_deref().or(Some(&a.path))).cloned() {
                    // 이미 있는 미디어: 끌어다 놓았으면 그 자리에만 놓는다
                    if let Some((ti, _)) = place {
                        let id = p.insert(&ex, ti, cursor, 5.0);
                        p.resolve_overlaps(ti, Some(id));
                        cursor = p.clip(id).map_or(cursor, |c| c.end());
                    }
                    continue;
                }
                p.assets.push(a.clone());
                if was_empty && p.assets.iter().filter(|x| x.kind == MediaKind::Video).count() == 1 && a.kind == MediaKind::Video && a.width > 0.0 {
                    p.canvas_width = a.width;
                    p.canvas_height = a.height;
                }
                if let Some((ti, _)) = place {
                    // 타임라인에 끌어다 놓은 자리부터 차례로
                    let id = p.insert(a, ti, cursor, 5.0);
                    p.resolve_overlaps(ti, Some(id));
                    cursor = p.clip(id).map_or(cursor, |c| c.end());
                } else if was_empty {
                    auto_place(p, a);
                }
            }
            // 영상 안에 있던 자막은 자막이 없을 때만
            if p.captions.is_empty() && !subs.is_empty() {
                p.captions = subs.clone();
            }
        });
    });
    let v = changed(&app, &st);
    if !errors.is_empty() {
        return Err(errors.join("\n"));
    }
    Ok(v)
}

fn auto_place(p: &mut Project, a: &easycut_core::MediaAsset) {
    let ti = match a.kind {
        MediaKind::Video => 0,
        MediaKind::Image => 1,
        MediaKind::Audio => 2,
    };
    let t = p.track_end(ti);
    p.insert(a, ti, t, 5.0);
}

#[tauri::command]
fn add_to_timeline(app: AppHandle, st: State<AppState>, asset: Id, time: Option<f64>, track: Option<usize>) -> Value {
    with(&st, |e| {
        let Some(a) = e.project.assets.iter().find(|x| x.id == asset).cloned() else { return };
        e.apply(|p| match time {
            Some(t) => {
                let ti = track.unwrap_or(if a.kind == MediaKind::Audio { 2 } else { 0 });
                let id = p.insert(&a, ti, t, 5.0);
                p.resolve_overlaps(ti, Some(id));
            }
            None => auto_place(p, &a),
        });
    });
    changed(&app, &st)
}

#[tauri::command]
fn remove_asset(app: AppHandle, st: State<AppState>, asset: Id) -> Value {
    with(&st, |e| {
        e.apply(|p| {
            p.assets.retain(|a| a.id != asset);
            for t in &mut p.tracks {
                t.clips.retain(|c| c.asset_id != Some(asset));
            }
        })
    });
    changed(&app, &st)
}

// MARK: 편집

#[tauri::command]
fn split(app: AppHandle, st: State<AppState>, time: f64, ids: Vec<Id>) -> Value {
    with(&st, |e| {
        e.apply(|p| {
            if ids.is_empty() {
                p.split_all(time, None);
            } else {
                for id in &ids {
                    p.split(*id, time);
                }
            }
        })
    });
    changed(&app, &st)
}

#[tauri::command]
fn delete_clips(app: AppHandle, st: State<AppState>, ids: Vec<Id>, ripple: bool) -> Value {
    let set: HashSet<Id> = ids.into_iter().collect();
    with(&st, |e| e.apply(|p| p.delete_clips(&set, ripple)));
    changed(&app, &st)
}

#[tauri::command]
fn ripple_delete_range(app: AppHandle, st: State<AppState>, start: f64, end: f64) -> Value {
    with(&st, |e| e.apply(|p| p.ripple_delete(start, end)));
    changed(&app, &st)
}

#[tauri::command]
fn move_clips(app: AppHandle, st: State<AppState>, moves: Vec<(Id, usize, f64)>) -> Value {
    with(&st, |e| {
        e.apply(|p| {
            for (id, track, start) in &moves {
                p.move_clip(*id, *track, *start);
            }
        })
    });
    changed(&app, &st)
}

#[tauri::command]
fn reorder_clip(app: AppHandle, st: State<AppState>, id: Id, pointer: f64) -> Value {
    with(&st, |e| e.apply(|p| p.reorder(id, pointer)));
    changed(&app, &st)
}

#[tauri::command]
fn trim_clip(app: AppHandle, st: State<AppState>, id: Id, left: bool, time: f64) -> Value {
    with(&st, |e| {
        let max = e.project.clip(id).and_then(|c| e.project.asset(c.asset_id)).filter(|a| a.kind != MediaKind::Image).map(|a| a.duration);
        e.apply(|p| if left { p.trim_start(id, time, max) } else { p.trim_end(id, time, max) });
    });
    changed(&app, &st)
}

#[tauri::command]
fn set_speed(app: AppHandle, st: State<AppState>, ids: Vec<Id>, speed: f64) -> Value {
    with(&st, |e| {
        e.apply(|p| {
            p.set_speeds(&ids.iter().copied().collect(), speed);
        })
    });
    changed(&app, &st)
}

/// 편집 결과와 새로 고를 클립 id
fn with_selection(app: &AppHandle, st: &State<AppState>, ids: Vec<Id>, message: String) -> Value {
    let mut v = changed(app, st);
    v["select"] = json!(ids);
    v["message"] = json!(message);
    v
}

#[tauri::command]
fn duplicate_clips(app: AppHandle, st: State<AppState>, ids: Vec<Id>) -> Value {
    let set: HashSet<Id> = ids.into_iter().collect();
    let new = with(&st, |e| {
        let mut out = vec![];
        e.apply(|p| out = p.duplicate(&set));
        out
    });
    with_selection(&app, &st, new, String::new())
}

#[tauri::command]
fn copy_clips(st: State<AppState>, ids: Vec<Id>) -> usize {
    let set: HashSet<Id> = ids.into_iter().collect();
    with(&st, |e| {
        e.clipboard = e.project.clips_with_tracks(&set);
        e.clipboard.len()
    })
}

#[tauri::command]
fn paste_clips(app: AppHandle, st: State<AppState>, time: f64) -> Value {
    let new = with(&st, |e| {
        let items = e.clipboard.clone();
        let mut out = vec![];
        e.apply(|p| out = p.paste(&items, time));
        out
    });
    with_selection(&app, &st, new, String::new())
}

#[tauri::command]
fn group_clips(app: AppHandle, st: State<AppState>, ids: Vec<Id>, on: bool) -> Value {
    let set: HashSet<Id> = ids.into_iter().collect();
    let sel = with(&st, |e| {
        if on {
            e.apply(|p| {
                p.group(&set);
            });
        } else {
            e.apply(|p| p.ungroup(&set));
        }
        e.project.group_members(&set).into_iter().collect::<Vec<_>>()
    });
    with_selection(&app, &st, sel, String::new())
}

#[tauri::command]
fn join_clips(app: AppHandle, st: State<AppState>, ids: Vec<Id>) -> Value {
    let set: HashSet<Id> = ids.into_iter().collect();
    let (r, sel) = with(&st, |e| {
        let mut r = (0, 0);
        e.apply(|p| r = p.join(&set));
        let alive: HashSet<Id> = e.project.tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).collect();
        let keep: HashSet<Id> = set.intersection(&alive).copied().collect();
        (r, e.project.group_members(&keep).into_iter().collect::<Vec<_>>())
    });
    let mut parts = vec![];
    if r.0 > 0 {
        parts.push(format!("잘린 조각 {}곳을 하나로 합침", r.0));
    }
    if r.1 > 0 {
        parts.push(format!("나머지 {}개는 빈틈 없이 붙여 그룹으로 묶음", r.1));
    }
    let msg = if parts.is_empty() { "합칠 수 있는 클립이 없습니다 (같은 트랙에서 이웃한 클립을 선택하세요)".to_string() } else { parts.join(", ") };
    with_selection(&app, &st, sel, msg)
}

#[tauri::command]
fn tracks_edit(app: AppHandle, st: State<AppState>, action: String) -> Value {
    with(&st, |e| e.apply(|p| if action == "add" { p.add_track() } else { p.remove_empty_tracks() }));
    changed(&app, &st)
}

/// 클립 속성 한꺼번에 (volume, opacity, scale, offsetX, offsetY, fadeIn, fadeOut, text)
#[tauri::command]
fn update_clip(app: AppHandle, st: State<AppState>, id: Id, props: HashMap<String, Value>) -> Res<Value> {
    with(&st, |e| {
        let updated = effect_edit::prepare_clip(&e.project, id, &props)?;
        e.apply(|p| {
            if let Some(c) = p.clip_mut(id) {
                *c = updated;
            }
        });
        Ok::<(), String>(())
    })?;
    Ok(changed(&app, &st))
}

#[tauri::command]
fn list_fonts() -> Res<Vec<fonts::FontFamily>> { fonts::installed() }

// MARK: 개인정보 가리기

/// 클립 화면을 읽어 개인정보 자리를 찾아 가린다. 전에 자동으로 찾은 영역은 바뀌고 직접 그린 영역은 남는다.
pub(crate) fn privacy_scan_blocking(app: &AppHandle, clip: Id, opt: &easycut_core::privacy::Options, style: easycut_core::privacy::BlurStyle) -> Res<Vec<easycut_core::privacy::BlurRegion>> {
    let st = app.state::<AppState>();
    let (c, a) = with(&st, |e| {
        let c = e.project.clip(clip).cloned();
        let a = c.as_ref().and_then(|c| e.project.asset(c.asset_id).cloned());
        (c, a)
    });
    let (Some(c), Some(a)) = (c, a) else { return Err("영상/사진 클립을 찾지 못했습니다".into()) };
    if a.kind == MediaKind::Audio {
        return Err("화면이 있는 영상이나 사진을 골라 주세요.".into());
    }
    if !std::path::Path::new(&a.path).exists() {
        return Err(format!("{} 파일을 찾을 수 없습니다.", a.name));
    }
    let cancel = st.cancel.clone();
    cancel.store(false, Ordering::SeqCst);
    job(app, "privacy", 0.0, "화면 읽는 중…");
    let r = privacy::scan(&a, c.source_in, c.source_out, opt, |v| job(app, "privacy", v, "화면 읽는 중…"), || cancel.load(Ordering::SeqCst));
    job(app, "privacy", 1.0, "");
    let mut found = r?;
    for f in &mut found {
        f.style = style;
    }
    with(&st, |e| {
        e.apply(|p| {
            if let Some(c) = p.clip_mut(clip) {
                let mut all: Vec<_> = c.blurs().into_iter().filter(|b| !b.is_auto_found()).collect();
                all.extend(found.iter().cloned());
                c.set_blurs(all);
            }
        })
    });
    Ok(found)
}

/// 찾은 영역 종류별 개수 ("전화번호 2, 이메일 1")
pub(crate) fn privacy_summary(found: &[easycut_core::privacy::BlurRegion]) -> String {
    let mut kinds: std::collections::BTreeMap<&str, usize> = Default::default();
    for r in found {
        *kinds.entry(r.label.as_str()).or_default() += 1;
    }
    kinds.iter().map(|(k, n)| format!("{k} {n}")).collect::<Vec<_>>().join(", ")
}

#[tauri::command]
async fn privacy_scan(app: AppHandle, clip: Id, patterns: bool, faces: bool, keywords: Vec<String>, style: String) -> Res<Value> {
    let a2 = app.clone();
    let opt = easycut_core::privacy::Options { patterns, faces, keywords: keywords.into_iter().map(|k| k.trim().to_string()).filter(|k| !k.is_empty()).collect() };
    let style = easycut_core::privacy::BlurStyle::parse(&style);
    let found = tauri::async_runtime::spawn_blocking(move || privacy_scan_blocking(&a2, clip, &opt, style)).await.map_err(|e| e.to_string())??;
    let state = emit_state(&app);
    Ok(json!({ "count": found.len(), "summary": privacy_summary(&found), "state": state }))
}

/// 클립의 가리기 목록을 통째로 바꾼다 (화면에서 그리기·옮기기·지우기를 마친 뒤 한 번)
#[tauri::command]
fn set_blurs(app: AppHandle, st: State<AppState>, clip: Id, blurs: Vec<easycut_core::privacy::BlurRegion>) -> Value {
    with(&st, |e| {
        e.apply(|p| {
            if let Some(c) = p.clip_mut(clip) {
                c.set_blurs(blurs.into_iter().map(|b| b.clamped()).collect());
            }
        })
    });
    changed(&app, &st)
}

#[tauri::command]
fn update_track(app: AppHandle, st: State<AppState>, index: usize, muted: bool, hidden: bool) -> Value {
    with(&st, |e| {
        e.apply(|p| {
            if let Some(t) = p.tracks.get_mut(index) {
                t.muted = muted;
                t.hidden = hidden;
            }
        })
    });
    changed(&app, &st)
}

#[tauri::command]
fn add_text(app: AppHandle, st: State<AppState>, time: f64, text: String) -> Value {
    let id = with(&st, |e| {
        let mut id = None;
        e.apply(|p| {
            let ti = p.tracks.len().saturating_sub(1).max(1);
            id = Some(p.insert_text(&text, ti, time, 4.0));
        });
        id
    });
    with_selection(&app, &st, id.into_iter().collect(), String::new())
}

#[tauri::command]
fn update_project(app: AppHandle, st: State<AppState>, props: HashMap<String, Value>) -> Res<Value> {
    with(&st, |e| {
        let caption_style = props.get("captionStyle").map(|value| effect_edit::prepare_style(&e.project.caption_style, value)).transpose()?;
        e.apply(|p| {
            for (k, v) in &props {
                match k.as_str() {
                    "canvasWidth" => p.canvas_width = v.as_f64().unwrap_or(p.canvas_width),
                    "canvasHeight" => p.canvas_height = v.as_f64().unwrap_or(p.canvas_height),
                    "fps" => p.fps = v.as_f64().unwrap_or(p.fps),
                    "background" => {
                        if let Ok(c) = serde_json::from_value(v.clone()) {
                            p.background = c;
                        }
                    }
                    "showCaptions" => p.show_captions = v.as_bool().unwrap_or(p.show_captions),
                    "loudnessTarget" => easycut_core::audio_polish::set_loudness_target(p, v.as_f64().filter(|t| t.is_finite()).map(|t| t.clamp(-35.0, -5.0))),
                    "autoDuck" => easycut_core::audio_polish::set_auto_duck(p, v.as_bool() == Some(true)),
                    "captionStyle" => {
                        if let Some(style) = &caption_style { p.caption_style = style.clone(); }
                    }
                    "captions" => {
                        if let Ok(c) = serde_json::from_value::<Vec<Caption>>(v.clone()) {
                            p.captions = c;
                        }
                    }
                    _ => {}
                }
            }
        });
        Ok::<(), String>(())
    })?;
    Ok(changed(&app, &st))
}

// MARK: 대본 · 자막 · 무음

#[tauri::command]
fn delete_words(app: AppHandle, st: State<AppState>, ids: Vec<String>) -> Value {
    let set: HashSet<String> = ids.into_iter().collect();
    with(&st, |e| {
        let ranges = deletion_ranges(&set, &e.project.timeline_words());
        e.apply(|p| p.ripple_delete_ranges(&ranges));
    });
    changed(&app, &st)
}

#[tauri::command]
fn update_word(app: AppHandle, st: State<AppState>, asset: Id, word: Id, text: String) -> Value {
    with(&st, |e| e.apply(|p| p.update_word(asset, word, &text)));
    changed(&app, &st)
}

#[tauri::command]
fn remove_fillers(app: AppHandle, st: State<AppState>) -> Res<Value> {
    let n = with(&st, |e| {
        let ids = e.project.filler_word_ids();
        let n = ids.len();
        let ranges = deletion_ranges(&ids, &e.project.timeline_words());
        e.apply(|p| p.ripple_delete_ranges(&ranges));
        n
    });
    if n == 0 {
        return Err("군더더기 말(음, 어…)을 찾지 못했습니다".into());
    }
    Ok(changed(&app, &st))
}

#[tauri::command]
fn generate_captions(app: AppHandle, st: State<AppState>) -> Res<Value> {
    let ok = with(&st, |e| {
        let caps = e.project.generated_captions_default();
        if caps.is_empty() {
            return false;
        }
        e.apply(|p| {
            p.captions = caps;
            p.show_captions = true;
        });
        true
    });
    if !ok {
        return Err("대본이 없습니다. 먼저 음성 인식을 실행하세요.".into());
    }
    Ok(changed(&app, &st))
}

// MARK: 자막 편집

#[tauri::command]
fn add_caption(app: AppHandle, st: State<AppState>, time: f64, end: Option<f64>, text: Option<String>) -> Value {
    let c = Caption::new(time, end.filter(|e| *e > time + 0.1).unwrap_or(time + 3.0), text.unwrap_or_else(|| "새 자막".into()));
    let id = c.id;
    with(&st, |e| e.apply(|p| p.captions.push(c)));
    let mut v = changed(&app, &st);
    v["caption"] = json!(id);
    v
}

/// 자막 삭제. with_video면 그 말이 나오는 영상 구간도 함께 잘라낸다
#[tauri::command]
fn delete_captions(app: AppHandle, st: State<AppState>, ids: Vec<Id>, with_video: bool) -> Value {
    let set: HashSet<Id> = ids.into_iter().collect();
    let total = with(&st, |e| {
        let ranges: Vec<_> = if with_video { set.iter().filter_map(|id| e.project.span_of_caption(*id)).collect() } else { vec![] };
        let total: f64 = easycut_core::merge_default(&ranges).iter().map(|r| r.len()).sum();
        e.apply(|p| edits::delete_captions(p, &set, with_video));
        total
    });
    let mut v = changed(&app, &st);
    v["message"] = json!(if with_video { format!("자막 {}개와 영상 {:.1}초 삭제", set.len(), total) } else { format!("자막 {}개 삭제 (영상 유지)", set.len()) });
    v
}

/// 자막 순서 바꾸기: 시간순 from번째 자막을 그 영상 구간째 to번째 앞으로
#[tauri::command]
fn move_caption(app: AppHandle, st: State<AppState>, from: usize, to: usize) -> Value {
    with(&st, |e| e.apply(|p| edits::move_caption(p, from, to)));
    changed(&app, &st)
}

#[tauri::command]
fn update_caption(app: AppHandle, st: State<AppState>, id: Id, text: Option<String>, start: Option<f64>, end: Option<f64>) -> Value {
    with(&st, |e| {
        e.apply(|p| {
            if let Some(c) = p.captions.iter_mut().find(|c| c.id == id) {
                if let Some(t) = text {
                    c.text = t;
                }
                if let Some(v) = start {
                    c.start = v.max(0.0);
                }
                if let Some(v) = end {
                    c.end = v;
                }
                if c.end < c.start + 0.1 {
                    c.end = c.start + 0.1;
                }
            }
        })
    });
    changed(&app, &st)
}

#[tauri::command]
fn clear_captions(app: AppHandle, st: State<AppState>) -> Value {
    with(&st, |e| e.apply(|p| p.captions.clear()));
    changed(&app, &st)
}

#[tauri::command]
fn export_srt(st: State<AppState>, path: String) -> Res<()> {
    let text = with(&st, |e| srt::make(&e.project.captions));
    std::fs::write(path, text).map_err(|e| e.to_string())
}

#[tauri::command]
fn import_srt(app: AppHandle, st: State<AppState>, path: String) -> Res<Value> {
    let bytes = std::fs::read(&path).map_err(|e| e.to_string())?;
    // UTF-8(BOM 포함) 또는 UTF-16 (윈도우 메모장 "유니코드" 저장)
    let text = if bytes.starts_with(&[0xFF, 0xFE]) || bytes.starts_with(&[0xFE, 0xFF]) {
        let le = bytes[0] == 0xFF;
        let units: Vec<u16> = bytes[2..].chunks_exact(2).map(|c| if le { u16::from_le_bytes([c[0], c[1]]) } else { u16::from_be_bytes([c[0], c[1]]) }).collect();
        String::from_utf16_lossy(&units)
    } else {
        String::from_utf8_lossy(bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&bytes)).to_string()
    };
    let caps: Vec<Caption> = srt::parse(&text).into_iter().map(|mut c| { c.text = media::strip_tags(&c.text); c }).collect();
    if caps.is_empty() {
        return Err("SRT 자막을 읽지 못했습니다.".into());
    }
    with(&st, |e| e.apply(|p| {
        p.captions = caps;
        p.show_captions = true;
    }));
    Ok(changed(&app, &st))
}

/// 무음 구간 찾기. mode "transcript"면 대본 단어 사이 공백 기준. apply=false면 미리보기 구간만 돌려준다.
#[tauri::command]
async fn silence_ranges(app: AppHandle, settings: Option<SilenceSettings>, auto: bool, apply: bool, mode: Option<String>) -> Res<Value> {
    if mode.as_deref() == Some("transcript") {
        let s = settings.unwrap_or_default();
        let st = app.state::<AppState>();
        let v = with(&st, |e| {
            let ranges = e.project.silence_ranges(s.min_silence, s.padding);
            let removed: f64 = ranges.iter().map(|r| r.len()).sum();
            if apply && !ranges.is_empty() {
                e.apply(|p| p.ripple_delete_ranges(&ranges));
            }
            json!({ "ranges": ranges.iter().map(|r| [r.start, r.end]).collect::<Vec<_>>(), "removed": removed, "threshold": s.threshold })
        });
        if apply {
            emit_state(&app);
        }
        return Ok(v);
    }
    tauri::async_runtime::spawn_blocking(move || silence_blocking(&app, settings, auto, apply)).await.map_err(|e| e.to_string())?
}

fn silence_blocking(app: &AppHandle, settings: Option<SilenceSettings>, auto: bool, apply: bool) -> Res<Value> {
    let st = app.state::<AppState>();
    let (assets, have) = with(&st, |e| {
        let used: HashSet<Id> = e.project.tracks.first().map(|t| t.clips.iter().filter_map(|c| c.asset_id).collect()).unwrap_or_default();
        let assets: Vec<_> = e.project.assets.iter().filter(|a| used.contains(&a.id) && a.has_audio).map(|a| (a.id, a.path.clone())).collect();
        (assets, e.loudness.clone())
    });
    let computed: Vec<_> = assets
        .into_iter()
        .filter(|(id, _)| !have.contains_key(id))
        .map(|(id, path)| {
            job(app, "silence", 0.0, "소리 분석 중…");
            media::pcm(&PathBuf::from(path), 8000).map(|s| (id, loudness(&s)))
        })
        .collect();
    job(app, "silence", 1.0, "");
    let mut settings = settings.unwrap_or_default();
    let v = with(&st, |e| {
        for r in computed.into_iter().flatten() {
            e.loudness.insert(r.0, r.1);
        }
        if auto {
            let all: Vec<f32> = e.loudness.values().flatten().copied().collect();
            settings.threshold = auto_threshold(&all);
        }
        let ranges = e.project.audio_silence_ranges(&e.loudness, &settings);
        let removed: f64 = ranges.iter().map(|r| r.len()).sum();
        if apply && !ranges.is_empty() {
            e.apply(|p| p.ripple_delete_ranges(&ranges));
        }
        json!({ "ranges": ranges.iter().map(|r| [r.start, r.end]).collect::<Vec<_>>(), "removed": removed, "threshold": settings.threshold })
    });
    if apply {
        emit_state(app);
    }
    Ok(v)
}

// MARK: 음성 인식

#[tauri::command]
fn stt_models() -> Value {
    stt::models_json()
}

#[tauri::command]
fn stt_select(id: String) -> Value {
    recovery::set_pref("whisperModel", json!(id));
    stt::models_json()
}

/// 모델 하나 받기 (취소: cancel_job)
#[tauri::command]
async fn stt_download(app: AppHandle, id: String) -> Res<Value> {
    let cancel = app.state::<AppState>().cancel.clone();
    cancel.store(false, Ordering::SeqCst);
    let a2 = app.clone();
    tauri::async_runtime::spawn_blocking(move || stt::download(&id, |v| job(&a2, "model", v, "Whisper 모델 받는 중…"), || cancel.load(Ordering::SeqCst)))
        .await
        .map_err(|e| e.to_string())??;
    job(&app, "model", 1.0, "");
    Ok(stt::models_json())
}

#[tauri::command]
fn export_transcript(st: State<AppState>, path: String) -> Res<()> {
    let text = with(&st, |e| e.project.transcript_text());
    std::fs::write(path, text).map_err(|e| e.to_string())
}

#[tauri::command]
fn whisper_status() -> Value {
    json!({ "engine": tools::find_tool("whisper-cli").is_some(), "model": stt::model_ready(), "ffmpeg": tools::find_tool("ffmpeg").is_some() })
}

#[tauri::command]
async fn download_model(app: AppHandle) -> Res<()> {
    let cancel = app.state::<AppState>().cancel.clone();
    cancel.store(false, Ordering::SeqCst);
    let a2 = app.clone();
    let r = tauri::async_runtime::spawn_blocking(move || stt::download(stt::selected().id, |v| job(&a2, "model", v, "Whisper 모델 받는 중…"), || cancel.load(Ordering::SeqCst)))
        .await
        .map_err(|e| e.to_string())?;
    job(&app, "model", 1.0, "");
    r
}

#[tauri::command]
async fn transcribe(app: AppHandle, asset: Id, language: String) -> Res<Value> {
    let a2 = app.clone();
    tauri::async_runtime::spawn_blocking(move || transcribe_blocking(&a2, asset, &language)).await.map_err(|e| e.to_string())??;
    Ok(emit_state(&app))
}

fn transcribe_blocking(app: &AppHandle, asset: Id, language: &str) -> Res<()> {
    let st = app.state::<AppState>();
    let path = with(&st, |e| e.project.assets.iter().find(|a| a.id == asset).map(|a| a.path.clone())).ok_or("파일을 찾을 수 없습니다")?;
    let cancel = st.cancel.clone();
    cancel.store(false, Ordering::SeqCst);
    let a2 = app.clone();
    let words = stt::transcribe(
        &PathBuf::from(path),
        if language.is_empty() { "ko" } else { language },
        |v, m| job(&a2, "stt", v, &m),
        |ws| {
            // 인식되는 대로 대본에 바로 보이게 (실행 취소 기록은 남기지 않음)
            let st = a2.state::<AppState>();
            let snap = {
                let mut e = st.editor.lock().unwrap();
                if let Some(a) = e.project.assets.iter_mut().find(|a| a.id == asset) {
                    a.words = Some(ws.to_vec());
                }
                e.snapshot()
            };
            let _ = a2.emit("project", snap);
        },
        || cancel.load(Ordering::SeqCst),
    )?;
    job(app, "stt", 1.0, "");
    with(&st, |e| {
        // 중간에 채워 둔 대본은 되돌린 뒤 한 번의 편집으로 기록
        if let Some(a) = e.project.assets.iter_mut().find(|a| a.id == asset) {
            a.words = None;
        }
        e.apply(|p| {
            if let Some(a) = p.assets.iter_mut().find(|a| a.id == asset) {
                a.words = Some(words);
            }
        })
    });
    Ok(())
}

#[tauri::command]
async fn check_update() -> Res<Value> {
    tauri::async_runtime::spawn_blocking(update::check).await.map_err(|e| e.to_string())?
}

/// 업데이트: 작업을 저장(또는 복구용 파일에 보관)하고, 설치 파일을 받아 조용히 설치한 뒤 다시 연다
#[tauri::command]
async fn install_update(app: AppHandle, url: String) -> Res<()> {
    const BUSY: &str = "내보내기나 녹화 정리가 진행 중입니다. 끝난 뒤에 업데이트하세요.";
    if tools::busy() {
        return Err(BUSY.into());
    }
    job(&app, "update", 0.0, "업데이트 받는 중…");
    let a2 = app.clone();
    let r = tauri::async_runtime::spawn_blocking(move || -> Res<()> {
        let setup = update::fetch_installer(&url)?;
        // 받는 동안 내보내기를 시작했을 수 있다
        if tools::busy() {
            return Err(BUSY.into());
        }
        job(&a2, "update", 0.9, "설치 준비 중…");
        // 프로젝트 파일 → 안 되면 복구용 파일. 둘 다 못 쓰면 끝내지 않는다 (편집 내용을 잃지 않게)
        recovery::save_now(&a2).map_err(|e| format!("{e}\n업데이트를 멈췄습니다. 다른 위치에 저장한 뒤 다시 시도하세요."))?;
        let reopen = {
            let e = a2.state::<AppState>().inner().editor.lock().unwrap();
            e.path.clone().filter(|_| !e.dirty)
        };
        update::install_and_relaunch(&setup, reopen.as_ref().map(|p| p.to_string_lossy()).as_deref())
    })
    .await
    .map_err(|e| e.to_string())
    .and_then(|r| r);
    job(&app, "update", 1.0, "");
    r?;
    force_quit(&app);
    Ok(())
}

// MARK: 자동 저장 · 복구 · 설정

#[tauri::command]
fn recovery_check() -> Option<Value> {
    recovery::check()
}

#[tauri::command]
fn recovery_restore(app: AppHandle, st: State<AppState>) -> Res<Value> {
    let p = recovery::load().ok_or("복구할 작업을 읽지 못했습니다.")?;
    with(&st, |e| {
        *e = Editor::default();
        e.project = p;
        e.dirty = true;
        e.rev = 1;
    });
    Ok(changed(&app, &st))
}

#[tauri::command]
fn recovery_discard() {
    recovery::clear();
}

/// 앱을 끝내기 전에 (저장 안 함을 고른 경우 포함) 복구용 파일을 지운다
#[tauri::command]
fn quit_app(app: AppHandle) {
    recovery::clear();
    force_quit(&app);
}

/// 창 닫기 확인을 다시 띄우지 않도록 창을 먼저 없애고 끝낸다
fn force_quit(app: &AppHandle) {
    for w in app.webview_windows().values() {
        let _ = w.destroy();
    }
    app.exit(0);
}

#[tauri::command]
fn get_prefs() -> Value {
    let mut p = recovery::prefs();
    p["autosave"] = json!(recovery::autosave_enabled());
    p["version"] = json!(update::CURRENT);
    // 없는 파일은 최근 목록에서 뺀다
    if let Some(list) = p["recent"].as_array().cloned() {
        p["recent"] = json!(list.into_iter().filter(|v| v.as_str().is_some_and(|s| std::path::Path::new(s).is_file())).collect::<Vec<_>>());
    }
    p
}

#[tauri::command]
fn set_pref(key: String, value: Value) {
    recovery::set_pref(&key, value);
}

/// 화면 쪽 상태 알림 (재생헤드, 선택, 구간, 인식 언어)
#[tauri::command]
fn ui_state(st: State<AppState>, state: UiState) {
    *st.ui.lock().unwrap() = state;
}

// MARK: AI

#[tauri::command]
fn ai_settings(app: AppHandle) -> Value {
    ai::settings_json(&app)
}

#[tauri::command]
fn ai_set_settings(app: AppHandle, settings: ai::Settings) -> Value {
    ai::set_settings(&app, settings);
    ai::settings_json(&app)
}

#[tauri::command]
fn ai_send(app: AppHandle, text: String) {
    ai::send(&app, &text);
}

#[tauri::command]
fn ai_cancel(app: AppHandle) {
    ai::cancel(&app);
}

#[tauri::command]
fn ai_reset(app: AppHandle) {
    ai::reset(&app);
}

#[tauri::command]
fn ai_set_key(app: AppHandle, key: String) -> Res<Value> {
    ai::save_key(&key)?;
    Ok(ai::agents_json(&app))
}

#[tauri::command]
fn ai_set_gemini_key(app: AppHandle, key: String) -> Res<Value> {
    ai::save_gemini_key(&key)?;
    ai::reset(&app);
    Ok(ai::agents_json(&app))
}

#[tauri::command]
async fn ai_check_gemini() -> Res<()> {
    tauri::async_runtime::spawn_blocking(ai::check_gemini).await.map_err(|_| "Gemini 연결 확인에 실패했습니다.".to_string())?
}

#[tauri::command]
fn ai_agents(app: AppHandle) -> Value {
    ai::agents_json(&app)
}

#[tauri::command]
async fn ai_refresh_agents(app: AppHandle) -> Res<Value> {
    let a2 = app.clone();
    tauri::async_runtime::spawn_blocking(move || ai::refresh_agents(&a2)).await.map_err(|e| e.to_string())?;
    Ok(ai::agents_json(&app))
}

#[tauri::command]
async fn ai_connect(app: AppHandle, provider: String, reauthenticate: Option<bool>) -> Res<Value> {
    let a2 = app.clone();
    tauri::async_runtime::spawn_blocking(move || ai::connect(&a2, provider == "codex", reauthenticate.unwrap_or(false))).await.map_err(|e| e.to_string())??;
    Ok(ai::agents_json(&app))
}

#[tauri::command]
async fn ai_connect_codex_key(app: AppHandle, key: String) -> Res<Value> {
    let a2 = app.clone();
    tauri::async_runtime::spawn_blocking(move || ai::connect_codex_with_key(&a2, &key)).await.map_err(|e| e.to_string())??;
    Ok(ai::agents_json(&app))
}

#[tauri::command]
fn ai_cancel_login(app: AppHandle) {
    ai::cancel_login(&app);
}

#[tauri::command]
fn ai_links() -> Value {
    ai::links_json()
}

/// 다른 AI 앱에 EasyCut 연결 ("desktop" | "code" | "codex")
#[tauri::command]
async fn ai_link(target: String) -> Res<Value> {
    tauri::async_runtime::spawn_blocking(move || match target.as_str() {
        "desktop" => ai::link_desktop(),
        "code" => ai::link_code(),
        _ => ai::link_codex(),
    })
    .await
    .map_err(|e| e.to_string())??;
    Ok(ai::links_json())
}

/// 브라우저로 주소 열기 (http/https만)
#[tauri::command]
fn open_url(url: String) -> Res<()> {
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return Err("열 수 없는 주소입니다".into());
    }
    let r = if cfg!(windows) {
        std::process::Command::new("explorer.exe").arg(&url).spawn()
    } else {
        std::process::Command::new("/usr/bin/open").arg(&url).spawn()
    };
    r.map(|_| ()).map_err(|e| e.to_string())
}

/// 파일이 있는 폴더를 탐색기에서 열고 그 파일을 선택
#[tauri::command]
fn reveal_file(path: String) -> Res<()> {
    #[cfg(windows)]
    let r = {
        // 공백이 있는 경로도 탐색기가 알아듣게 따옴표를 직접 붙인다
        use std::os::windows::process::CommandExt;
        std::process::Command::new("explorer.exe").raw_arg(format!("/select,\"{path}\"")).spawn()
    };
    #[cfg(not(windows))]
    let r = std::process::Command::new("/usr/bin/open").args(["-R", &path]).spawn();
    r.map(|_| ()).map_err(|e| e.to_string())
}

/// 파일을 기본 프로그램으로 열기
#[tauri::command]
fn open_file(path: String) -> Res<()> {
    let r = if cfg!(windows) {
        std::process::Command::new("explorer.exe").arg(&path).spawn()
    } else {
        std::process::Command::new("/usr/bin/open").arg(&path).spawn()
    };
    r.map(|_| ()).map_err(|e| e.to_string())
}

// MARK: 화면·얼굴 녹화

#[tauri::command]
fn rec_begin(app: AppHandle, kinds: Vec<(String, String)>) -> Res<Value> {
    record::begin(&app, &kinds)
}

/// 녹화 조각 (본문은 바이너리, 종류는 x-kind 헤더)
#[tauri::command]
fn rec_chunk(app: AppHandle, request: tauri::ipc::Request) -> Res<()> {
    let kind = request.headers().get("x-kind").and_then(|v| v.to_str().ok()).unwrap_or("screen").to_string();
    match request.body() {
        tauri::ipc::InvokeBody::Raw(b) => record::write_chunk(&app, &kind, b),
        _ => Err("녹화 조각 형식이 올바르지 않습니다".into()),
    }
}

#[tauri::command]
fn rec_discard(app: AppHandle) {
    record::discard(&app);
}

/// 창을 만드는 명령은 async여야 한다 (동기 명령에서 만들면 윈도우에서 멈춘다)
#[tauri::command]
async fn rec_panel(app: AppHandle, open: bool, camera: bool) -> Res<()> {
    if open {
        record::open_panel(&app, camera)
    } else {
        record::close_panel(&app);
        Ok(())
    }
}

#[tauri::command]
fn rec_hotkeys(app: AppHandle, on: bool) {
    if on { record::register_hotkeys(&app) } else { record::unregister_hotkeys(&app) }
}

#[tauri::command]
async fn rec_finish(app: AppHandle, camera_circle: bool, clicks: Option<Value>, show_clicks: Option<bool>, area: Option<(f64, f64, f64, f64)>, studio_cuts: Option<Vec<studio::Cut>>) -> Res<Value> {
    tauri::async_runtime::spawn_blocking(move || record::finish(&app, camera_circle, clicks, show_clicks.unwrap_or(true), area, studio_cuts)).await.map_err(|e| e.to_string())?
}

#[tauri::command]
async fn rec_area(app: AppHandle, open: bool) -> Res<()> {
    if open { record::open_area_picker(&app) } else { record::close_area_picker(&app); Ok(()) }
}

/// 클릭 기록: action "start"(width·height = 녹화 화면 크기로 모니터를 찾는다) | "pause" | "resume" | "stop"(모은 클릭)
#[tauri::command]
fn rec_clicks(app: AppHandle, action: String, width: Option<f64>, height: Option<f64>) -> Value {
    let c = app.state::<clicks::Clicks>();
    match action.as_str() {
        "start" => {
            let (w, h) = (width.unwrap_or(0.0), height.unwrap_or(0.0));
            let monitors = app.available_monitors().unwrap_or_default();
            // 녹화 화면 크기와 같은 모니터 (여러 개면 EasyCut 창이 있는 모니터)
            let current = app.get_webview_window("main").and_then(|w| w.current_monitor().ok().flatten());
            let pick = monitors.iter().filter(|m| (m.size().width as f64 - w).abs() < 2.0 && (m.size().height as f64 - h).abs() < 2.0).max_by_key(|m| current.as_ref().is_some_and(|c| c.position() == m.position()))
                .or(current.as_ref());
            if let Some(m) = pick {
                clicks::start(&c, (m.position().x as f64, m.position().y as f64, m.size().width as f64, m.size().height as f64));
            }
            Value::Null
        }
        "pause" => { clicks::pause(&c, true); Value::Null }
        "resume" => { clicks::pause(&c, false); Value::Null }
        _ => clicks::stop(&c),
    }
}

#[tauri::command]
fn rec_folder() -> String {
    record::folder().to_string_lossy().to_string()
}

// MARK: 링크로 가져오기

#[tauri::command]
async fn import_link(app: AppHandle, url: String, quality: String, start: Option<f64>, end: Option<f64>) -> Res<String> {
    tauri::async_runtime::spawn_blocking(move || link::import_blocking(&app, &url, &link::Options { quality, start, end }))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command]
fn ytdlp_status() -> Value {
    json!({ "installed": link::ytdlp().is_some() })
}

#[tauri::command]
async fn ytdlp_update() -> Res<()> {
    tauri::async_runtime::spawn_blocking(link::install_ytdlp).await.map_err(|e| e.to_string())?
}

/// 실행할 때 넘겨받은 파일 (탐색기에서 "EasyCut으로 열기", 끌어다 놓기로 실행)
#[tauri::command]
fn startup_files() -> Vec<String> {
    std::env::args()
        .skip(1)
        .filter(|a| !a.starts_with('-') && std::path::Path::new(a).is_file())
        .collect()
}

#[tauri::command]
fn cancel_job(st: State<AppState>) {
    st.cancel.store(true, Ordering::SeqCst);
}

// MARK: 내보내기

#[tauri::command]
#[allow(clippy::too_many_arguments)]
async fn export_video(app: AppHandle, st: State<'_, AppState>, path: String, height: u32, burn_captions: bool, format: Option<String>, also_srt: Option<bool>, range: Option<(f64, f64)>) -> Res<Value> {
    let project = with(&st, |e| e.project.clone());
    let cancel = st.cancel.clone();
    cancel.store(false, Ordering::SeqCst);
    let a2 = app.clone();
    let opts = export::Options { path: path.clone(), height, burn_captions, format: format.unwrap_or_else(|| "mp4".into()), range };
    let srt_text = (also_srt == Some(true) && !project.captions.is_empty()).then(|| srt::make(&project.captions));
    let started = std::time::Instant::now();
    tauri::async_runtime::spawn_blocking(move || {
        export::export(&project, &opts, |v| job(&a2, "export", v, "내보내는 중…"), || cancel.load(Ordering::SeqCst))
    })
    .await
    .map_err(|e| e.to_string())??;
    job(&app, "export", 1.0, "");
    if let Some(t) = srt_text {
        let _ = std::fs::write(std::path::Path::new(&path).with_extension("srt"), t);
    }
    Ok(json!({ "path": path, "seconds": started.elapsed().as_secs_f64() }))
}

/// 지금 화면을 PNG로 (재생헤드 위치 한 장면)
#[tauri::command]
async fn snapshot_png(app: AppHandle, st: State<'_, AppState>, path: String, time: f64) -> Res<()> {
    let project = with(&st, |e| e.project.clone());
    let fps = if project.fps > 0.0 { project.fps } else { 30.0 };
    let opts = export::Options { path, height: 0, burn_captions: true, format: "png".into(), range: Some((time, time + 1.0 / fps)) };
    let _ = app;
    tauri::async_runtime::spawn_blocking(move || export::export(&project, &opts, |_| {}, || false)).await.map_err(|e| e.to_string())?
}

/// 내보낼 크기 (화면 표시용)
#[tauri::command]
fn export_size(st: State<AppState>, height: u32) -> (i64, i64) {
    with(&st, |e| export::out_size(&e.project, height))
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        // 이미 열려 있으면 그 창으로 파일을 넘기고 앞으로 가져온다 (탐색기에서 두 번 연 경우)
        .plugin(tauri_plugin_single_instance::init(|app, args, _cwd| {
            let files: Vec<String> = args.iter().skip(1).filter(|a| !a.starts_with('-') && std::path::Path::new(a).is_file()).cloned().collect();
            if !files.is_empty() {
                let _ = app.emit("open-files", files);
            }
            if let Some(w) = app.get_webview_window("main") {
                let _ = w.unminimize();
                let _ = w.show();
                let _ = w.set_focus();
            }
        }))
        .plugin(tauri_plugin_dialog::init())
        .manage(AppState { editor: Mutex::new(Editor::default()), cancel: Arc::new(AtomicBool::new(false)), ui: Mutex::default() })
        .manage(export_preview::Queue::default())
        .manage(ai::Ai::default())
        .manage(generation::Generation::default())
        .manage(studio::Live::default())
        .manage(record::Recorder::default())
        .manage(clicks::Clicks::default())
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .invoke_handler(tauri::generate_handler![
            export_preview::prepare_export, export_preview::discard_export, export_preview::save_export,
            generation::generation_state, generation::generation_capabilities, generation::generation_catalog,
            generation::generation_save_key, generation::generation_connect, generation::generation_start,
            generation::generation_render, generation::generation_cancel, generation::generation_import, generation::generation_open,
            natural_edit_backup, natural_edit_restore,
            get_state, new_project, open_project, save_project, undo, redo, list_fonts,
            import_files, add_to_timeline, remove_asset,
            split, delete_clips, ripple_delete_range, move_clips, reorder_clip, trim_clip, set_speed, update_clip, update_track, add_text, update_project,
            delete_words, update_word, remove_fillers, generate_captions, export_srt, import_srt, silence_ranges,
            whisper_status, download_model, transcribe, cancel_job, export_video, startup_files, check_update, install_update,
            recovery_check, recovery_restore, recovery_discard, quit_app, get_prefs, set_pref, ui_state,
            ai_settings, ai_set_settings, ai_send, ai_cancel, ai_reset, ai_set_key, ai_set_gemini_key, ai_check_gemini, ai_agents, ai_refresh_agents, ai_connect,
            ai_connect_codex_key, ai_cancel_login, ai_links, ai_link, import_link, ytdlp_status, ytdlp_update, open_url, reveal_file, open_file,
            snapshot_png, export_size, relink_asset, media_thumbs, media_peaks,
            stt_models, stt_select, stt_download, export_transcript,
            add_caption, delete_captions, move_caption, update_caption, clear_captions,
            duplicate_clips, copy_clips, paste_clips, group_clips, join_clips, tracks_edit,
            privacy_scan, set_blurs,
            studio::studio_open, studio::studio_live_start, studio::studio_live_stop, studio::studio_live_chunk,
            youtube::youtube_account_status, youtube::youtube_connect, youtube::youtube_disconnect,
            youtube::youtube_schedule, youtube::youtube_upcoming, youtube::youtube_start,
            youtube::youtube_broadcast_status, youtube::youtube_complete,
            rec_begin, rec_chunk, rec_discard, rec_panel, rec_hotkeys, rec_finish, rec_folder, rec_clicks, rec_area,
        ])
        .setup(|app| {
            let _ = app.path().app_data_dir();
            control::start(app.handle().clone());
            recovery::start(app.handle().clone());
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("EasyCut 실행 실패")
        .run(|app, event| {
            if matches!(event, tauri::RunEvent::ExitRequested { .. } | tauri::RunEvent::Exit) {
                studio::abort(app);
                generation::cancel(app);
                ai::cancel_login(app);
            }
        });
}

#[cfg(test)]
mod natural_edit_tests {
    use super::*;
    #[test]
    fn draft_restores_all_ai_steps_and_remains_undoable() {
        let mut e = Editor::default();
        let original = e.project.clone();
        assert!(e.restore_natural_edit().is_err());
        e.begin_natural_edit();
        e.apply(|p| p.canvas_width = 800.0);
        e.apply(|p| p.canvas_height = 600.0);
        e.restore_natural_edit().unwrap();
        assert_eq!(e.project, original);
        assert!(e.natural_edit_backup.is_none());
        assert!(e.undo_step());
        assert_eq!(e.project.canvas_width, 800.0);
        assert_eq!(e.project.canvas_height, 600.0);
    }
}
