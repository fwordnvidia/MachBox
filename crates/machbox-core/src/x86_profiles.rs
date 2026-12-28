//! SPDX-License-Identifier: MIT OR GPL-3.0-or-later
//!
//! Declarative two-tier x86_64 Windows compatibility & performance profile resolver.
//! Tier 1 matches unknown games by engine/DRM heuristics (`family_profiles`).
//! Tier 2 overlays exact Steam AppID rules (`app_overrides`), then applies the
//! user's selected performance tier (`auto` | `fast` | `strict`) and RAM clamps.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

const EMBEDDED_PROFILES_JSON: &str =
    include_str!("../../../resources/x86_compat_profiles.json");

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct X86ProfileInput {
    #[serde(default)]
    pub steam_app_id: String,
    #[serde(default)]
    pub drm_profile: String,
    #[serde(default)]
    pub gfx_api: String,
    #[serde(default)]
    pub engine_hint: String,
    #[serde(default)]
    pub has_criware_cpk: bool,
    #[serde(default)]
    pub phys_mem_mb: u64,
    #[serde(default)]
    pub user_tier: String,
    #[serde(default)]
    pub marker_files: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct X86ResolvedProfile {
    pub profile_id: String,
    pub display_name: String,
    pub matched_rules: Vec<String>,
    pub tier: String,
    pub env: BTreeMap<String, String>,
    pub recommended_res: String,
    pub recommended_fps_cap: u32,
    pub jit_pool_mb: u32,
    pub prealloc_detach: bool,
    pub summary_zh: String,
    pub summary_en: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
struct FamilyMatch {
    #[serde(default)]
    drm_profile: Option<String>,
    #[serde(default)]
    gfx_contains: Option<String>,
    #[serde(default)]
    engine_hint: Option<String>,
    #[serde(default)]
    has_criware_cpk: Option<bool>,
    #[serde(default)]
    any_gfx: Vec<String>,
    #[serde(default)]
    engine_hints: Vec<String>,
    #[serde(default)]
    any_markers: Vec<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
struct FamilyProfile {
    id: String,
    #[serde(default)]
    priority: i32,
    #[serde(default)]
    #[serde(rename = "match")]
    matcher: FamilyMatch,
    #[serde(default)]
    jit_pool_mb: Option<u32>,
    #[serde(default)]
    prealloc_detach: Option<bool>,
    #[serde(default)]
    recommended_res: Option<String>,
    #[serde(default)]
    recommended_fps_cap: Option<u32>,
    #[serde(default)]
    env: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
struct AppOverride {
    #[serde(default)]
    name: String,
    #[serde(default)]
    jit_pool_mb: Option<u32>,
    #[serde(default)]
    prealloc_detach: Option<bool>,
    #[serde(default)]
    recommended_res: Option<String>,
    #[serde(default)]
    recommended_fps_cap: Option<u32>,
    #[serde(default)]
    env: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
struct ProfilesDatabase {
    #[serde(default)]
    family_profiles: Vec<FamilyProfile>,
    #[serde(default)]
    strict_compat_env: BTreeMap<String, String>,
    #[serde(default)]
    max_speed_env: BTreeMap<String, String>,
    #[serde(default)]
    app_overrides: BTreeMap<String, AppOverride>,
}

fn family_matches(m: &FamilyMatch, input: &X86ProfileInput) -> bool {
    if let Some(ref want_drm) = m.drm_profile {
        if !input.drm_profile.eq_ignore_ascii_case(want_drm) {
            return false;
        }
    }
    if let Some(ref want_gfx) = m.gfx_contains {
        if !input
            .gfx_api
            .to_ascii_lowercase()
            .contains(&want_gfx.to_ascii_lowercase())
        {
            return false;
        }
    }
    if let Some(ref want_eng) = m.engine_hint {
        if !input.engine_hint.eq_ignore_ascii_case(want_eng) {
            return false;
        }
    }
    if let Some(want_cri) = m.has_criware_cpk {
        if input.has_criware_cpk != want_cri {
            return false;
        }
    }
    let has_any_clause =
        !m.any_gfx.is_empty() || !m.engine_hints.is_empty() || !m.any_markers.is_empty();
    if has_any_clause {
        let gfx_low = input.gfx_api.to_ascii_lowercase();
        let gfx_ok = m
            .any_gfx
            .iter()
            .any(|g| !g.is_empty() && gfx_low.contains(&g.to_ascii_lowercase()));
        let hint_ok = m
            .engine_hints
            .iter()
            .any(|h| !h.is_empty() && input.engine_hint.eq_ignore_ascii_case(h));
        let marker_ok = m.any_markers.iter().any(|needle| {
            let n = needle.to_ascii_lowercase();
            !n.is_empty()
                && input
                    .marker_files
                    .iter()
                    .any(|f| f.to_ascii_lowercase().contains(&n))
        });
        if !(gfx_ok || hint_ok || marker_ok) {
            return false;
        }
    }
    true
}

fn normalize_tier(raw: &str) -> &'static str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "fast" | "speed" | "max_speed" => "fast",
        "strict" | "compat" | "safe" => "strict",
        _ => "auto",
    }
}

pub fn resolve_x86_compat_profile(
    input: &X86ProfileInput,
    custom_json: Option<&str>,
) -> X86ResolvedProfile {
    let db: ProfilesDatabase = custom_json
        .and_then(|s| serde_json::from_str(s).ok())
        .or_else(|| serde_json::from_str(EMBEDDED_PROFILES_JSON).ok())
        .unwrap_or_default();

    let tier = normalize_tier(&input.user_tier);
    let mut env: BTreeMap<String, String> = BTreeMap::new();
    let mut matched_rules: Vec<String> = Vec::new();
    let mut profile_id = "general_x64_fast".to_string();
    let mut display_name = "通用 x86".to_string();
    let mut recommended_res = "720p".to_string();
    let mut recommended_fps_cap: u32 = 30;
    let mut jit_pool_mb: u32 = 256;
    let mut prealloc_detach = true;

    let mut families = db.family_profiles;
    families.sort_by_key(|f| f.priority);
    for fam in &families {
        if family_matches(&fam.matcher, input) {
            profile_id = fam.id.clone();
            matched_rules.push(fam.id.clone());
            if let Some(p) = fam.jit_pool_mb {
                jit_pool_mb = p;
            }
            if let Some(pd) = fam.prealloc_detach {
                prealloc_detach = pd;
            }
            if let Some(ref r) = fam.recommended_res {
                recommended_res = r.clone();
            }
            if let Some(c) = fam.recommended_fps_cap {
                recommended_fps_cap = c;
            }
            for (k, v) in &fam.env {
                env.insert(k.clone(), v.clone());
            }
        }
    }

    let app_id = input.steam_app_id.trim();
    if !app_id.is_empty() {
        if let Some(ov) = db.app_overrides.get(app_id) {
            profile_id = format!("app_{app_id}");
            if !ov.name.is_empty() {
                display_name = ov.name.clone();
            }
            matched_rules.push(format!("app:{app_id}"));
            if let Some(p) = ov.jit_pool_mb {
                jit_pool_mb = p;
            }
            if let Some(pd) = ov.prealloc_detach {
                prealloc_detach = pd;
            }
            if let Some(ref r) = ov.recommended_res {
                recommended_res = r.clone();
            }
            if let Some(c) = ov.recommended_fps_cap {
                recommended_fps_cap = c;
            }
            for (k, v) in &ov.env {
                env.insert(k.clone(), v.clone());
            }
        }
    }

    match tier {
        "strict" => {
            matched_rules.push("tier:strict".to_string());
            for (k, v) in &db.strict_compat_env {
                env.insert(k.clone(), v.clone());
            }
        }
        "fast" => {
            matched_rules.push("tier:fast".to_string());
            for (k, v) in &db.max_speed_env {
                env.insert(k.clone(), v.clone());
            }
        }
        _ => {
            matched_rules.push("tier:auto".to_string());
        }
    }

    // Preserve native logical CPU count and mtrack SMC protection for Denuvo titles so
    // CentralProcessor / GetSystemInfo().dwNumberOfProcessors never drifts and Denuvo's
    // self-modifying .sdata VM never reads stale JIT blocks (empirical 0xc0000005 under SMC=none).
    if input.drm_profile.trim().eq_ignore_ascii_case("denuvo_x64")
        || env.get("MACHBOX_DENUVO_COMPAT").map(|s| s == "1").unwrap_or(false)
    {
        env.remove("MADEIRA_CPU_COUNT");
        env.insert("FEX_SMCCHECKS".to_string(), "mtrack".to_string());
    }

    // Clamp JIT pool safely on <= 8 GB RAM devices to prevent Jetsam pressure.
    if input.phys_mem_mb > 0 && input.phys_mem_mb <= 8192 && jit_pool_mb > 256 {
        jit_pool_mb = 256;
    }
    env.insert("MADEIRA_JIT_POOL_MB".to_string(), jit_pool_mb.to_string());
    env.insert(
        "MADEIRA_JIT_PREALLOC_DETACH".to_string(),
        if prealloc_detach { "1" } else { "0" }.to_string(),
    );
    // Default x86 2x optical-flow FrameGen OFF so readback-heavy D3D11 titles
    // (e.g. P5R) run at native 30 FPS instead of locking to 20->40 FPS.
    env.entry("MADEIRA_FRAMEGEN".to_string())
        .or_insert_with(|| "0".to_string());
    // Default DXMT double-slot fixed shadow readback ON (caller env=0 still overrides).
    env.entry("DXMT_ASYNC_READBACK_OPT".to_string())
        .or_insert_with(|| "1".to_string());

    let cpu_str = env
        .get("MADEIRA_CPU_COUNT")
        .map(|s| format!("{s}核"))
        .unwrap_or_else(|| "默认核".to_string());
    let tso_str = if env.get("FEX_TSOENABLED").map(|s| s == "0").unwrap_or(false) {
        "关TSO"
    } else {
        "开TSO"
    };
    let tier_zh = match tier {
        "fast" => "极速帧率",
        "strict" => "严格兼容",
        _ => "自动最优",
    };
    let tier_en = match tier {
        "fast" => "Max Speed",
        "strict" => "Strict Compat",
        _ => "Auto Optimal",
    };
    let summary_zh = format!("{display_name} ({tier_zh} · {cpu_str}/{tso_str}/{jit_pool_mb}M池)");
    let summary_en = format!(
        "{display_name} ({tier_en} · {}c/{}/{jit_pool_mb}M)",
        env.get("MADEIRA_CPU_COUNT").map(|s| s.as_str()).unwrap_or("auto"),
        if env.get("FEX_TSOENABLED").map(|s| s == "0").unwrap_or(false) { "NoTSO" } else { "TSO" }
    );

    X86ResolvedProfile {
        profile_id,
        display_name,
        matched_rules,
        tier: tier.to_string(),
        env,
        recommended_res,
        recommended_fps_cap,
        jit_pool_mb,
        prealloc_detach,
        summary_zh,
        summary_en,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_p5r_12gb_optimal_profile() {
        let inp = X86ProfileInput {
            steam_app_id: "1687950".to_string(),
            drm_profile: "denuvo_x64".to_string(),
            gfx_api: "d3d11".to_string(),
            engine_hint: "".to_string(),
            has_criware_cpk: true,
            phys_mem_mb: 12288,
            user_tier: "auto".to_string(),
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.profile_id, "app_1687950");
        assert_eq!(res.env.get("MADEIRA_CPU_COUNT"), None);
        assert_eq!(res.env.get("MADEIRA_JIT_POOL_MB").map(|s| s.as_str()), Some("512"));
        assert_eq!(res.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));
        assert_eq!(res.env.get("MADEIRA_FASTSYNC_SEM").map(|s| s.as_str()), Some("1"));
        assert_eq!(res.env.get("FEX_TSOENABLED").map(|s| s.as_str()), Some("0"));
        assert_eq!(res.env.get("FEX_MULTIBLOCK").map(|s| s.as_str()), Some("1"));
        assert_eq!(res.env.get("DXMT_ASYNC_READBACK_OPT").map(|s| s.as_str()), Some("1"));
        assert!(res.prealloc_detach);
    }

    #[test]
    fn clamps_jit_pool_on_8gb_device() {
        let inp = X86ProfileInput {
            steam_app_id: "1687950".to_string(),
            drm_profile: "denuvo_x64".to_string(),
            gfx_api: "d3d11".to_string(),
            phys_mem_mb: 8192,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.jit_pool_mb, 256);
        assert_eq!(res.env.get("MADEIRA_JIT_POOL_MB").map(|s| s.as_str()), Some("256"));
    }

    #[test]
    fn unknown_denuvo_d3d11_auto_matches_family() {
        let inp = X86ProfileInput {
            drm_profile: "denuvo_x64".to_string(),
            gfx_api: "d3d11".to_string(),
            phys_mem_mb: 12288,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.profile_id, "denuvo_d3d11_perf");
        assert_eq!(res.jit_pool_mb, 512);
        assert_eq!(res.env.get("MADEIRA_FEX_AVX").map(|s| s.as_str()), Some("1"));
        assert_eq!(res.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));
    }

    #[test]
    fn unknown_criware_jrpg_overlays_4_cores() {
        let inp = X86ProfileInput {
            gfx_api: "d3d11".to_string(),
            has_criware_cpk: true,
            phys_mem_mb: 12288,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.profile_id, "criware_jrpg_d3d11");
        assert_eq!(res.env.get("MADEIRA_CPU_COUNT").map(|s| s.as_str()), Some("4"));
    }

    #[test]
    fn denuvo_hwid_guard_strips_cpu_count_override() {
        let inp = X86ProfileInput {
            drm_profile: "denuvo_x64".to_string(),
            gfx_api: "d3d11".to_string(),
            has_criware_cpk: true,
            phys_mem_mb: 12288,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.env.get("MADEIRA_CPU_COUNT"), None);
        assert_eq!(res.env.get("FEX_SMCCHECKS").map(|s| s.as_str()), Some("mtrack"));
        assert_eq!(res.env.get("MACHBOX_DENUVO_COMPAT").map(|s| s.as_str()), Some("1"));
    }

    #[test]
    fn denuvo_fast_tier_keeps_mtrack_smc() {
        let inp = X86ProfileInput {
            steam_app_id: "1687950".to_string(),
            drm_profile: "denuvo_x64".to_string(),
            gfx_api: "d3d11".to_string(),
            phys_mem_mb: 12288,
            user_tier: "fast".to_string(),
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.env.get("FEX_TSOENABLED").map(|s| s.as_str()), Some("0"));
        assert_eq!(res.env.get("FEX_SMCCHECKS").map(|s| s.as_str()), Some("mtrack"));
        assert_eq!(res.env.get("MADEIRA_CPU_COUNT"), None);
    }

    #[test]
    fn unknown_unreal_engine_matches_6_cores() {
        let inp = X86ProfileInput {
            engine_hint: "unreal".to_string(),
            gfx_api: "d3d11".to_string(),
            phys_mem_mb: 12288,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.profile_id, "unreal_engine_4_5");
        assert_eq!(res.env.get("MADEIRA_CPU_COUNT").map(|s| s.as_str()), Some("6"));
    }

    #[test]
    fn strict_tier_forces_tso_and_mtrack() {
        let inp = X86ProfileInput {
            steam_app_id: "1687950".to_string(),
            drm_profile: "denuvo_x64".to_string(),
            gfx_api: "d3d11".to_string(),
            phys_mem_mb: 12288,
            user_tier: "strict".to_string(),
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.tier, "strict");
        assert_eq!(res.env.get("FEX_TSOENABLED").map(|s| s.as_str()), Some("1"));
        assert_eq!(res.env.get("FEX_MULTIBLOCK").map(|s| s.as_str()), Some("0"));
        assert_eq!(res.env.get("FEX_SMCCHECKS").map(|s| s.as_str()), Some("mtrack"));
    }

    #[test]
    fn matches_re_engine_d3d12_preset() {
        let inp = X86ProfileInput {
            gfx_api: "d3d12".to_string(),
            marker_files: vec!["re_chunk_000.pak".to_string(), "AkSoundEngineDLL.dll".to_string()],
            phys_mem_mb: 12288,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.profile_id, "re_engine_d3d12");
        assert_eq!(res.jit_pool_mb, 512);
        assert_eq!(res.env.get("FEX_SMCCHECKS").map(|s| s.as_str()), Some("mtrack"));
        assert_eq!(res.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));

        let by_hint = resolve_x86_compat_profile(
            &X86ProfileInput {
                engine_hint: "re_engine".to_string(),
                phys_mem_mb: 8192,
                ..Default::default()
            },
            None,
        );
        assert_eq!(by_hint.profile_id, "re_engine_d3d12");
        assert_eq!(by_hint.jit_pool_mb, 256);
        assert_eq!(by_hint.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));
    }

    #[test]
    fn matches_source_engine_d3d9_preset() {
        let inp = X86ProfileInput {
            gfx_api: "d3d9".to_string(),
            marker_files: vec!["bin/shaderapidx9.dll".to_string(), "hl2.exe".to_string()],
            phys_mem_mb: 12288,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.profile_id, "source_engine_d3d9");
        assert_eq!(res.recommended_fps_cap, 60);
        assert_eq!(res.env.get("MADEIRA_CPU_COUNT").map(|s| s.as_str()), Some("4"));
        assert_eq!(res.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));
    }

    #[test]
    fn matches_vulkan_x64_general_preset() {
        let by_gfx = resolve_x86_compat_profile(
            &X86ProfileInput {
                gfx_api: "vulkan".to_string(),
                phys_mem_mb: 12288,
                ..Default::default()
            },
            None,
        );
        assert_eq!(by_gfx.profile_id, "vulkan_x64_general");
        assert_eq!(by_gfx.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));

        let by_marker = resolve_x86_compat_profile(
            &X86ProfileInput {
                marker_files: vec!["vulkan-1.dll".to_string()],
                phys_mem_mb: 12288,
                ..Default::default()
            },
            None,
        );
        assert_eq!(by_marker.profile_id, "vulkan_x64_general");
        assert_eq!(by_marker.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));
    }

    #[test]
    fn matches_falcom_jrpg_d3d11_preset() {
        let inp = X86ProfileInput {
            gfx_api: "d3d11".to_string(),
            marker_files: vec!["ed8.exe".to_string(), "libxess.dll".to_string()],
            phys_mem_mb: 12288,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.profile_id, "falcom_jrpg_d3d11");
        assert_eq!(res.env.get("MADEIRA_CPU_COUNT").map(|s| s.as_str()), Some("4"));
        assert_eq!(res.env.get("DXMT_ASYNC_READBACK_OPT").map(|s| s.as_str()), Some("1"));
        assert_eq!(res.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));

        // Existing CriWare & Denuvo precedence must remain intact.
        let with_cri = resolve_x86_compat_profile(
            &X86ProfileInput {
                gfx_api: "d3d11".to_string(),
                has_criware_cpk: true,
                marker_files: vec!["ed9.exe".to_string()],
                phys_mem_mb: 12288,
                ..Default::default()
            },
            None,
        );
        assert_eq!(with_cri.profile_id, "criware_jrpg_d3d11");
    }

    #[test]
    fn matches_monogame_xna_x64_preset() {
        let inp = X86ProfileInput {
            marker_files: vec!["MonoGame.Framework.dll".to_string()],
            phys_mem_mb: 12288,
            ..Default::default()
        };
        let res = resolve_x86_compat_profile(&inp, None);
        assert_eq!(res.profile_id, "monogame_xna_x64");
        assert_eq!(res.recommended_fps_cap, 60);
        assert_eq!(res.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));

        let fna = resolve_x86_compat_profile(
            &X86ProfileInput {
                marker_files: vec!["FNA.dll".to_string()],
                phys_mem_mb: 12288,
                ..Default::default()
            },
            None,
        );
        assert_eq!(fna.profile_id, "monogame_xna_x64");
        assert_eq!(fna.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));

        // Unity still outranks MonoGame/Vulkan if explicitly hinted as Unity.
        let unity = resolve_x86_compat_profile(
            &X86ProfileInput {
                engine_hint: "unity".to_string(),
                gfx_api: "vulkan".to_string(),
                phys_mem_mb: 12288,
                ..Default::default()
            },
            None,
        );
        assert_eq!(unity.profile_id, "unity_x64_fallback");
        assert_eq!(unity.env.get("MADEIRA_FRAMEGEN").map(|s| s.as_str()), Some("0"));
    }
}
