use std::collections::HashMap;
use std::io::Write;
use std::process::ChildStdin;
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct JobState {
    pub id: String,
    pub kind: String,
    pub stage: String,
    pub message: String,
    pub progress: f32,
    pub logs: Vec<String>,
    pub done: bool,
    pub error: Option<String>,
    pub result: Option<serde_json::Value>,
    pub qr_url: Option<String>,
    pub qr_svg: Option<String>,
    pub waiting_input: Option<String>,
}

#[derive(Clone, Default)]
pub struct JobManager {
    jobs: Arc<Mutex<HashMap<String, JobState>>>,
    stdins: Arc<Mutex<HashMap<String, Arc<Mutex<ChildStdin>>>>>,
}

impl JobManager {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn create(&self, kind: &str, msg: &str, app: Option<&AppHandle>) -> String {
        let id = uuid::Uuid::new_v4().to_string()[..8].to_string();
        let st = JobState {
            id: id.clone(),
            kind: kind.to_string(),
            stage: "init".to_string(),
            message: msg.to_string(),
            progress: 0.02,
            logs: vec![msg.to_string()],
            done: false,
            error: None,
            result: None,
            qr_url: None,
            qr_svg: None,
            waiting_input: None,
        };
        if let Ok(mut g) = self.jobs.lock() {
            g.insert(id.clone(), st.clone());
        }
        if let Some(a) = app {
            let _ = a.emit("job-update", &st);
        }
        id
    }

    pub fn update(&self, id: &str, stage: &str, msg: &str, progress: f32, app: Option<&AppHandle>) {
        let mut snap = None;
        if let Ok(mut g) = self.jobs.lock() {
            if let Some(st) = g.get_mut(id) {
                st.stage = stage.to_string();
                st.message = msg.to_string();
                st.progress = progress.clamp(0.0, 1.0);
                if st.logs.last().map(|l| l.as_str()) != Some(msg) {
                    st.logs.push(msg.to_string());
                    if st.logs.len() > 250 {
                        let drop_n = st.logs.len() - 250;
                        st.logs.drain(0..drop_n);
                    }
                }
                snap = Some(st.clone());
            }
        }
        if let (Some(a), Some(s)) = (app, snap) {
            let _ = a.emit("job-update", &s);
        }
    }

    pub fn append_log(&self, id: &str, line: &str) {
        if line.trim().is_empty() {
            return;
        }
        if let Ok(mut g) = self.jobs.lock() {
            if let Some(st) = g.get_mut(id) {
                st.logs.push(line.to_string());
                if st.logs.len() > 250 {
                    let drop_n = st.logs.len() - 250;
                    st.logs.drain(0..drop_n);
                }
            }
        }
    }

    pub fn set_qr(&self, id: &str, url: &str, svg: &str, app: Option<&AppHandle>) {
        let mut snap = None;
        if let Ok(mut g) = self.jobs.lock() {
            if let Some(st) = g.get_mut(id) {
                st.qr_url = Some(url.to_string());
                st.qr_svg = Some(svg.to_string());
                st.stage = "qr_login".to_string();
                st.message = "请用手机 Steam App 扫描二维码确认登录".to_string();
                snap = Some(st.clone());
            }
        }
        if let Some(a) = app {
            if let Some(s) = snap {
                let _ = a.emit("job-update", &s);
            }
            let _ = a.emit(
                "steam-qr-ready",
                serde_json::json!({ "job_id": id, "url": url, "svg": svg }),
            );
        }
    }

    pub fn clear_qr(&self, id: &str, app: Option<&AppHandle>) {
        let mut snap = None;
        if let Ok(mut g) = self.jobs.lock() {
            if let Some(st) = g.get_mut(id) {
                if st.qr_url.is_some() || st.qr_svg.is_some() {
                    st.qr_url = None;
                    st.qr_svg = None;
                    st.waiting_input = None;
                    snap = Some(st.clone());
                }
            }
        }
        if let (Some(a), Some(s)) = (app, snap) {
            let _ = a.emit("job-update", &s);
        }
    }

    pub fn set_waiting_input(&self, id: &str, prompt: &str, app: Option<&AppHandle>) {
        let mut snap = None;
        if let Ok(mut g) = self.jobs.lock() {
            if let Some(st) = g.get_mut(id) {
                st.waiting_input = Some(prompt.to_string());
                snap = Some(st.clone());
            }
        }
        if let (Some(a), Some(s)) = (app, snap) {
            let _ = a.emit("job-update", &s);
        }
    }

    pub fn finish(&self, id: &str, result: serde_json::Value, app: Option<&AppHandle>) {
        self.clear_stdin(id);
        let mut snap = None;
        if let Ok(mut g) = self.jobs.lock() {
            if let Some(st) = g.get_mut(id) {
                st.done = true;
                st.progress = 1.0;
                st.stage = "done".to_string();
                st.qr_url = None;
                st.qr_svg = None;
                st.waiting_input = None;
                st.result = Some(result);
                if st.message.is_empty() || st.stage == "done" {
                    st.message = "已完成 ✓".to_string();
                }
                snap = Some(st.clone());
            }
        }
        if let (Some(a), Some(s)) = (app, snap) {
            let _ = a.emit("job-update", &s);
        }
    }

    pub fn fail(&self, id: &str, err: &str, app: Option<&AppHandle>) {
        self.clear_stdin(id);
        let mut snap = None;
        if let Ok(mut g) = self.jobs.lock() {
            if let Some(st) = g.get_mut(id) {
                st.done = true;
                st.stage = "error".to_string();
                st.qr_url = None;
                st.qr_svg = None;
                st.waiting_input = None;
                st.error = Some(err.to_string());
                st.message = format!("失败: {err}");
                st.logs.push(format!("ERROR: {err}"));
                snap = Some(st.clone());
            }
        }
        if let (Some(a), Some(s)) = (app, snap) {
            let _ = a.emit("job-update", &s);
        }
    }

    pub fn get(&self, id: &str) -> Option<JobState> {
        self.jobs.lock().ok().and_then(|g| g.get(id).cloned())
    }

    pub fn attach_stdin(&self, id: &str, stdin: ChildStdin) {
        if let Ok(mut g) = self.stdins.lock() {
            g.insert(id.to_string(), Arc::new(Mutex::new(stdin)));
        }
    }

    pub fn clear_stdin(&self, id: &str) {
        if let Ok(mut g) = self.stdins.lock() {
            g.remove(id);
        }
    }

    pub fn send_input(&self, id: &str, input: &str) -> Result<(), String> {
        let handle = self
            .stdins
            .lock()
            .ok()
            .and_then(|g| g.get(id).cloned())
            .ok_or_else(|| "当前任务未等待输入".to_string())?;
        let mut stdin = handle.lock().map_err(|_| "锁失败".to_string())?;
        stdin
            .write_all(format!("{}\n", input.trim_end_matches(['\r', '\n'])).as_bytes())
            .map_err(|e| format!("写入交互输入失败: {e}"))?;
        let _ = stdin.flush();
        if let Ok(mut g) = self.jobs.lock() {
            if let Some(st) = g.get_mut(id) {
                st.waiting_input = None;
            }
        }
        Ok(())
    }
}
