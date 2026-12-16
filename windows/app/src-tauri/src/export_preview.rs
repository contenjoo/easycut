//! Render once into a private directory. Only the current dialog may save its result.
use crate::{export, tools, with, AppState, Res};
use easycut_core::{transcript_ops::srt, Project};
use std::{
    path::Path,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};
use tauri::{AppHandle, Emitter, State};

struct Prepared {
    _dir: tempfile::TempDir,
    file: std::path::PathBuf,
    project: Project,
    bytes: u64,
}
struct Current {
    token: String,
    cancelled: Arc<AtomicBool>,
    ready: Option<Prepared>,
}
impl Drop for Current {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::SeqCst);
    }
}
#[derive(Default)]
pub struct Queue(Mutex<Option<Current>>);

fn prepare(
    project: Project,
    mut opts: export::Options,
    max_mb: u32,
    progress: impl Fn(f64),
    cancel: impl Fn() -> bool,
) -> Res<Prepared> {
    let ext = match opts.format.as_str() {
        "mp4" | "hevc" => "mp4",
        "prores" if max_mb == 0 => "mov",
        "m4a" => "m4a",
        _ => return Err("지원하지 않는 내보내기 설정입니다.".into()),
    };
    if max_mb > 100000 {
        return Err("용량 범위를 확인하세요.".into());
    }
    let dir = tempfile::tempdir_in(tools::temp_dir()).map_err(|e| e.to_string())?;
    let file = dir.path().join(format!("output.{ext}"));
    opts.path = file.to_string_lossy().into_owned();
    let cap = u64::from(max_mb) * 1_000_000;
    let mut budget = None;
    for pass in 0..4 {
        if cancel() {
            return Err("내보내기를 취소했습니다.".into());
        }
        let (start, weight) = if cap == 0 {
            (0., 1.)
        } else if pass == 0 {
            (0., 0.7)
        } else {
            (0.6 + pass as f64 * 0.1, 0.1)
        };
        export::render(
            &project,
            &opts,
            budget,
            |v| progress(start + v * weight),
            &cancel,
        )?;
        let bytes = file.metadata().map_err(|e| e.to_string())?.len();
        if bytes == 0 {
            return Err("내보낸 파일이 비어 있습니다.".into());
        }
        if cap == 0 || bytes <= cap {
            return Ok(Prepared {
                _dir: dir,
                file,
                project,
                bytes,
            });
        }
        let rate = match budget {
            None => ((cap - 16384) as f64 * 7.6 / project.duration()) as u64,
            Some(old) => (old as f64 * cap as f64 / bytes as f64 * 0.88) as u64,
        };
        if rate < if ext == "m4a" { 32000 } else { 128000 } {
            break;
        }
        budget = Some(rate);
    }
    Err("용량 한도를 맞출 수 없습니다. 용량을 늘려 주세요.".into())
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn prepare_export(
    app: AppHandle,
    st: State<'_, AppState>,
    queue: State<'_, Queue>,
    token: String,
    height: u32,
    burn_captions: bool,
    format: String,
    max_mb: u32,
) -> Res<u64> {
    let project = with(&st, |e| e.project.clone());
    let opts = export::Options {
        path: String::new(),
        height,
        burn_captions,
        format,
        range: None,
    };
    let cancelled = Arc::new(AtomicBool::new(false));
    *queue.0.lock().unwrap() = Some(Current {
        token: token.clone(),
        cancelled: cancelled.clone(),
        ready: None,
    });
    let id = token.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        prepare(
            project,
            opts,
            max_mb,
            |value| {
                let _ = app.emit(
                    "export-measure",
                    serde_json::json!({"token":id,"value":value}),
                );
            },
            || cancelled.load(Ordering::SeqCst),
        )
    })
    .await
    .map_err(|e| e.to_string())??;
    let bytes = result.bytes;
    let mut guard = queue.0.lock().unwrap();
    let job = guard
        .as_mut()
        .filter(|j| j.token == token)
        .ok_or("계산이 취소되었습니다.")?;
    job.ready = Some(result);
    Ok(bytes)
}

#[tauri::command]
pub fn discard_export(queue: State<Queue>, token: String) {
    let mut guard = queue.0.lock().unwrap();
    if guard.as_ref().is_some_and(|j| j.token == token) {
        *guard = None;
    }
}

fn save(result: Prepared, path: &Path, also_srt: bool, cancelled: &AtomicBool) -> Res<u64> {
    use std::io::{Read, Write};
    let _busy = tools::mark_busy();
    let mut temp = tempfile::NamedTempFile::new_in(path.parent().ok_or("저장 경로를 확인하세요.")?)
        .map_err(|e| e.to_string())?;
    let mut src = std::fs::File::open(&result.file).map_err(|e| e.to_string())?;
    let mut buf = vec![0; 1024 * 1024];
    loop {
        if cancelled.load(Ordering::SeqCst) {
            return Err("내보내기를 취소했습니다.".into());
        }
        let n = src.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        temp.write_all(&buf[..n]).map_err(|e| e.to_string())?;
    }
    if temp.as_file().metadata().map_err(|e| e.to_string())?.len() != result.bytes {
        return Err("파일 복사 검증 실패".into());
    }
    temp.persist(path).map_err(|e| e.to_string())?;
    if also_srt && !result.project.captions.is_empty() {
        tools::write_atomic(
            &path.with_extension("srt"),
            srt::make(&result.project.captions).as_bytes(),
        )
        .map_err(|e| e.to_string())?;
    }
    Ok(result.bytes)
}

#[tauri::command]
pub async fn save_export(
    st: State<'_, AppState>,
    queue: State<'_, Queue>,
    token: String,
    path: String,
    also_srt: bool,
) -> Res<u64> {
    let (ready, cancelled) = {
        let mut guard = queue.0.lock().unwrap();
        let current = guard
            .as_mut()
            .filter(|j| j.token == token)
            .ok_or("다시 내보내 주세요.")?;
        (
            current.ready.take().ok_or("계산이 끝나지 않았습니다.")?,
            current.cancelled.clone(),
        )
    };
    if !with(&st, |e| e.project == ready.project) {
        return Err("편집 내용이 변경되었습니다. 다시 내보내 주세요.".into());
    }
    tauri::async_runtime::spawn_blocking(move || {
        save(ready, Path::new(&path), also_srt, &cancelled)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn measure_and_save() {
        let Some(ffmpeg) = std::env::var_os("EASYCUT_EFFECT_FFMPEG") else {
            return;
        };
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("input.mp4");
        assert!(std::process::Command::new(ffmpeg)
            .args([
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=s=1280x720:r=30:d=6",
                "-f",
                "lavfi",
                "-i",
                "sine=d=6",
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-c:a",
                "aac"
            ])
            .arg(&source)
            .status()
            .unwrap()
            .success());
        let mut p = Project::default();
        let a = easycut_core::MediaAsset {
            path: source.to_string_lossy().into_owned(),
            kind: easycut_core::MediaKind::Video,
            width: 1280.,
            height: 720.,
            duration: 6.,
            has_audio: true,
            ..Default::default()
        };
        p.assets.push(a.clone());
        p.insert(&a, 0, 0., 6.);
        for format in ["mp4", "hevc", "m4a"] {
            let opts = export::Options {
                path: String::new(),
                height: 720,
                burn_captions: false,
                format: format.into(),
                range: None,
            };
            let result = prepare(p.clone(), opts, 1, |_| {}, || false).unwrap();
            let bytes = result.bytes;
            assert!((1..=1000000).contains(&bytes));
            let target = dir.path().join(format!("saved-{format}"));
            std::fs::write(&target, b"old").unwrap();
            assert_eq!(
                save(result, &target, false, &AtomicBool::new(false)).unwrap(),
                bytes
            );
            assert_eq!(target.metadata().unwrap().len(), bytes);
        }
    }
}
