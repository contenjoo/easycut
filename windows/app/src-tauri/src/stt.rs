//! Whisper 음성 인식 (whisper-cli) 과 모델 내려받기
use crate::{media, tools};
use easycut_core::whisper::{clamp_to_duration, fix_overlaps, parse_progress, parse_whisper_full, whisper_chunks, WhisperModel, MODELS};
use easycut_core::Word;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::Stdio;

/// 모델 크기 (MB, 진행률 계산용)
fn size_mb(id: &str) -> f64 {
    match id {
        "small" => 488.0,
        "base" => 148.0,
        _ => 574.0,
    }
}

pub fn models_dir() -> PathBuf {
    tools::app_data().join("models")
}

fn available_model(m: &WhisperModel, user: &Path, bundled: Option<&Path>) -> Option<PathBuf> {
    let filename = m.file_name();
    let user_file = user.join(&filename);
    let bundled_file = bundled.map(|d| d.join(&filename));
    Some(user_file).into_iter().chain(bundled_file).find(|p| {
        std::fs::metadata(p).map(|meta| meta.is_file() && meta.len() as f64 > size_mb(m.id) * 900_000.0).unwrap_or(false)
    })
}

fn available_path(m: &WhisperModel) -> Option<PathBuf> {
    let bundled = std::env::current_exe().ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join("resources/models")));
    available_model(m, &models_dir(), bundled.as_deref())
}

fn installed(m: &WhisperModel) -> bool {
    available_path(m).is_some()
}

/// 고른 모델 (설정에 없으면 받아 둔 모델, 그것도 없으면 Turbo)
pub fn selected() -> &'static WhisperModel {
    let pick = crate::recovery::prefs()["whisperModel"].as_str().map(str::to_string);
    if let Some(m) = pick.and_then(|id| MODELS.iter().find(|m| m.id == id)) {
        return m;
    }
    MODELS.iter().find(|m| installed(m)).unwrap_or(&MODELS[0])
}

pub fn model_path() -> PathBuf {
    let model = selected();
    available_path(model).unwrap_or_else(|| models_dir().join(model.file_name()))
}

pub fn model_ready() -> bool {
    installed(selected())
}

pub fn models_json() -> serde_json::Value {
    let sel = selected().id;
    serde_json::json!({
        "selected": sel,
        "models": MODELS.iter().map(|m| serde_json::json!({ "id": m.id, "label": m.label, "sizeMB": size_mb(m.id), "installed": installed(m) })).collect::<Vec<_>>(),
        "engine": tools::find_tool("whisper-cli").is_some(),
        "folder": models_dir().to_string_lossy(),
    })
}

/// 고른 모델 받기
pub fn download_model(progress: impl Fn(f64)) -> Result<(), String> {
    download(selected().id, progress, || false)
}

/// 모델 받기 (curl: 윈도우 10 이상·맥에 기본으로 있음). progress(0~1), cancel이 참이면 멈춘다
pub fn download(id: &str, progress: impl Fn(f64), cancel: impl Fn() -> bool) -> Result<(), String> {
    let m = MODELS.iter().find(|m| m.id == id).ok_or("알 수 없는 모델입니다")?;
    let dest = models_dir().join(m.file_name());
    std::fs::create_dir_all(dest.parent().unwrap()).map_err(|e| e.to_string())?;
    let tmp = dest.with_extension("part");
    let _ = std::fs::remove_file(&tmp);
    let curl = if cfg!(windows) { PathBuf::from("curl.exe") } else { PathBuf::from("/usr/bin/curl") };
    let mut child = tools::command(&curl)
        .args(["-L", "--fail", "-s", "-o"])
        .arg(&tmp)
        .arg(m.url())
        .spawn()
        .map_err(|e| format!("모델 다운로드를 시작하지 못했습니다: {e}"))?;
    let expected = size_mb(m.id) * 1_000_000.0;
    loop {
        if cancel() {
            let _ = child.kill();
            let _ = child.wait();
            let _ = std::fs::remove_file(&tmp);
            return Err("모델 받기를 취소했습니다.".into());
        }
        if let Some(status) = child.try_wait().map_err(|e| e.to_string())? {
            if !status.success() {
                return Err("모델 다운로드 실패: 인터넷 연결을 확인하세요.".into());
            }
            break;
        }
        let got = std::fs::metadata(&tmp).map(|m| m.len() as f64).unwrap_or(0.0);
        progress((got / expected).min(0.99));
        std::thread::sleep(std::time::Duration::from_millis(400));
    }
    std::fs::rename(&tmp, &dest).map_err(|e| e.to_string())?;
    progress(1.0);
    Ok(())
}

/// 파일 하나를 10분 안팎으로 나눠 인식. 조각이 끝날 때마다 partial로 지금까지의 단어를 넘긴다.
pub fn transcribe(
    path: &Path,
    language: &str,
    progress: impl Fn(f64, String),
    partial: impl Fn(&[Word]),
    cancel: impl Fn() -> bool,
) -> Result<Vec<Word>, String> {
    let whisper = tools::find_tool("whisper-cli").ok_or("Whisper 엔진을 찾을 수 없습니다. EasyCut을 다시 설치해 주세요.")?;
    if !model_ready() {
        return Err("Whisper 모델이 없습니다. 먼저 모델을 받아 주세요.".into());
    }
    progress(0.0, "오디오 추출 중…".into());
    let samples = media::pcm(path, 16000)?;
    let chunks = whisper_chunks(&samples);
    let work = tools::temp_dir().join(format!("stt-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&work);
    let mut all: Vec<Word> = vec![];
    let n = chunks.len().max(1);
    for (i, r) in chunks.iter().enumerate() {
        if cancel() {
            break;
        }
        let offset = r.start as f64 / 16000.0;
        let wav = work.join(format!("c{i}.wav"));
        media::write_wav(&wav, &samples[r.clone()]).map_err(|e| e.to_string())?;
        let out_base = work.join(format!("c{i}"));
        let mut child = tools::command(&whisper)
            .arg("-m").arg(model_path())
            .args(["-l", language, "-ojf", "-pp", "--dtw", selected().dtw, "-nfa", "-mc", "0", "-of"])
            .arg(&out_base)
            .arg("-f").arg(&wav)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("Whisper 실행 실패: {e}"))?;
        let stderr = child.stderr.take().unwrap();
        let mut tail = String::new();
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            if let Some(p) = parse_progress(&line) {
                progress((i as f64 + p) / n as f64, format!("Whisper 인식 중 ({}/{})", i + 1, n));
            }
            if cancel() {
                let _ = child.kill();
            }
            tail = line;
        }
        let status = child.wait().map_err(|e| e.to_string())?;
        if cancel() {
            break;
        }
        if !status.success() {
            return Err(format!("Whisper 실행 실패\n{tail}"));
        }
        let data = std::fs::read(out_base.with_extension("json")).unwrap_or_default();
        let mut words = parse_whisper_full(&data);
        clamp_to_duration(&mut words, r.len() as f64 / 16000.0);
        for mut w in words {
            w.start += offset;
            w.end += offset;
            all.push(w);
        }
        all = fix_overlaps(all);
        partial(&all);
    }
    let _ = std::fs::remove_dir_all(&work);
    Ok(all)
}

#[cfg(test)]
mod model_location_tests {
    use super::*;

    #[test]
    fn fresh_install_uses_bundled_base_and_prefers_complete_user_model() {
        let root = std::env::temp_dir().join(format!("easycut-model-location-{}", easycut_core::Id::new()));
        let user = root.join("user");
        let bundled = root.join("bundled");
        std::fs::create_dir_all(&user).unwrap();
        std::fs::create_dir_all(&bundled).unwrap();
        let model = MODELS.iter().find(|m| m.id == "base").unwrap();
        let local = user.join(model.file_name());
        let included = bundled.join(model.file_name());
        let write_model = |file: &Path| std::fs::File::create(file).unwrap().set_len(148_000_000).unwrap();
        write_model(&included);
        std::fs::write(&local, b"partial").unwrap();
        assert_eq!(available_model(model, &user, Some(&bundled)), Some(included));
        write_model(&local);
        assert_eq!(available_model(model, &user, Some(&bundled)), Some(local));
        std::fs::remove_dir_all(root).unwrap();
    }
}
