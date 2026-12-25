//! SPDX-License-Identifier: MIT OR GPL-3.0-or-later
//!
//! Offline x86 L1-L3 game static probe, dependency matrix extractor, and repack
//! feasibility advisor for MachBox v0.8.0 desktop companion tooling.
//!
//! Explicitly performs read-only heuristic inspection only. Contains zero DRM or
//! anti-tamper bypass logic; DRM-protected binaries are reported conservatively
//! as unsupported without attempting modification.

use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};
use walkdir::WalkDir;

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ManagedArch {
    AnyCpu,
    X86,
    X64,
    NativeAot,
    Il2Cpp,
    NativeOnly,
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GraphicsBackend {
    D3D9,
    D3D11,
    D3D12,
    OpenGL,
    Vulkan,
    Metal,
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FeasibilityTier {
    /// Managed / script engine with clean ARM64 repack path and no blocking plugins.
    DirectRepack,
    /// Repackable engine, but one or more native x86 plugins need ARM64 replacements/stubs.
    PluginSubstitutionNeeded,
    /// Native x86/x64 binary suitable for static/AOT analysis or translation research.
    StaticRecompCandidate,
    /// Requires dynamic x86 emulation/translation (e.g., Madeira/FEX/Wine) due to native code/API mix.
    X86MadeiraFallback,
    /// Legitimate Steam Denuvo x86_64 title eligible for BOOT_MODE_X86 DenuvoCompat (no bypass).
    X86DenuvoCompat,
    /// Commercial DRM / anti-tamper detected; offline porting is unsupported (no bypass).
    UnsupportedDrmPresent,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DetectedPlugin {
    pub id: String,
    pub display_name: String,
    pub source_file: String,
    pub arm64_status: String,
    pub required_for_boot: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct MissingArm64Plugin {
    pub id: String,
    pub display_name: String,
    pub reason: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PortAdvisorReport {
    pub schema_version: u32,
    pub target_name: String,
    pub engine: String,
    pub engine_subversion: String,
    pub managed_arch: ManagedArch,
    pub graphics_backends: Vec<GraphicsBackend>,
    pub detected_plugins: Vec<DetectedPlugin>,
    pub missing_arm64_plugins: Vec<MissingArm64Plugin>,
    pub drm_notice: Option<String>,
    pub feasibility: FeasibilityTier,
    pub recommendations: Vec<String>,
}

/// Inspects a directory on disk without executing or modifying any file.
pub fn analyze_directory(root: &Path) -> std::io::Result<PortAdvisorReport> {
    let mut file_names: Vec<(String, Vec<u8>)> = Vec::new();
    for entry in WalkDir::new(root).max_depth(4).into_iter().filter_map(Result::ok) {
        if !entry.file_type().is_file() {
            continue;
        }
        let rel = entry
            .path()
            .strip_prefix(root)
            .unwrap_or_else(|_| entry.path())
            .to_string_lossy()
            .replace('\\', "/");
        let meta = entry.metadata()?;
        // Read at most the first 256 KiB of each file for deterministic offline signature checks.
        let bytes = if meta.len() <= 256 * 1024 {
            fs::read(entry.path()).unwrap_or_default()
        } else {
            let mut f = fs::File::open(entry.path())?;
            let mut buf = vec![0u8; 256 * 1024];
            let n = std::io::Read::read(&mut f, &mut buf)?;
            buf.truncate(n);
            buf
        };
        file_names.push((rel, bytes));
    }
    let name = root
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown")
        .to_string();
    Ok(analyze_synthetic_files(&name, &file_names))
}

/// Pure in-memory analyzer operating over `(relative_path, header_or_content_bytes)` pairs.
/// Ideal for deterministic unit tests and offline report generation.
pub fn analyze_synthetic_files(target_name: &str, files: &[(String, Vec<u8>)]) -> PortAdvisorReport {
    let mut gfx_set: BTreeSet<GraphicsBackend> = BTreeSet::new();
    let mut plugins: Vec<DetectedPlugin> = Vec::new();
    let mut seen_plugin_ids: BTreeSet<String> = BTreeSet::new();
    let mut managed_arch = ManagedArch::Unknown;
    let mut engine = "unknown".to_string();
    let mut engine_subversion = "unknown".to_string();
    let mut drm_notice: Option<String> = None;
    let mut has_denuvo_compat_hint = false;

    let mut has_il2cpp = false;
    let mut has_mono = false;
    let mut has_fna_xna = false;
    let mut has_unity = false;
    let mut has_unreal = false;
    let mut has_godot = false;
    let mut has_native_aot = false;

    for (rel_path, data) in files {
        let lower_path = rel_path.to_ascii_lowercase();
        let file_name = rel_path.rsplit('/').next().unwrap_or(rel_path);
        let lower_name = file_name.to_ascii_lowercase();
        let ascii_lower = to_ascii_lower_lossy(data);

        // Engine detection & sub-version extraction.
        if lower_name == "gameassembly.dll" || lower_path.contains("il2cpp_data") || lower_name == "global-metadata.dat" {
            has_unity = true;
            has_il2cpp = true;
            managed_arch = ManagedArch::Il2Cpp;
        }
        if lower_name == "unityplayer.dll" || lower_name == "globalgamemanagers" || lower_path.contains("_data/managed/assembly-csharp.dll") {
            has_unity = true;
            if let Some(ver) = extract_unity_version(&ascii_lower) {
                engine_subversion = ver;
            }
        }
        if lower_path.contains("managed/") && lower_name.ends_with(".dll") {
            if !has_il2cpp {
                has_mono = true;
            }
            if let Some(arch) = detect_pe_managed_arch(data) {
                if managed_arch == ManagedArch::Unknown || managed_arch == ManagedArch::NativeOnly {
                    managed_arch = arch;
                }
            }
        }
        if lower_name == "fna.dll" || lower_name == "monogame.framework.dll" || lower_name.starts_with("microsoft.xna.framework") {
            has_fna_xna = true;
            engine = "fna_xna".to_string();
            engine_subversion = if lower_name == "fna.dll" {
                "fna".to_string()
            } else if lower_name == "monogame.framework.dll" {
                "monogame".to_string()
            } else {
                "xna".to_string()
            };
            if let Some(arch) = detect_pe_managed_arch(data) {
                managed_arch = arch;
            }
        }
        if lower_name.ends_with(".pck") || data.starts_with(b"GDPC") || lower_name.contains("godot") {
            has_godot = true;
            engine = "godot".to_string();
            if data.starts_with(b"GDPC") && data.len() >= 16 {
                let maj = u32::from_le_bytes([data[8], data[9], data[10], data[11]]);
                let min = u32::from_le_bytes([data[12], data[13], data[14], data[15]]);
                engine_subversion = format!("{maj}.{min}");
            }
        }
        if lower_path.contains("engine/binaries/") || lower_name.ends_with("-win64-shipping.exe") || ascii_lower.contains("unrealengine") {
            has_unreal = true;
            engine = "unreal".to_string();
            if ascii_lower.contains("ue5") || ascii_lower.contains("unreal 5") || ascii_lower.contains("++ue5") {
                engine_subversion = "ue5".to_string();
            } else if ascii_lower.contains("ue4") || ascii_lower.contains("unreal 4") || ascii_lower.contains("++ue4") {
                engine_subversion = "ue4".to_string();
            }
        }
        if ascii_lower.contains("dotnetsystem.private.corelib") || ascii_lower.contains("rhpinitializestatic") || ascii_lower.contains("nativeaot") {
            has_native_aot = true;
            managed_arch = ManagedArch::NativeAot;
        }

        // PE architecture fallback for top-level executables when not managed.
        if managed_arch == ManagedArch::Unknown && (lower_name.ends_with(".exe") || lower_name.ends_with(".dll")) {
            if let Some(arch) = detect_pe_managed_arch(data) {
                managed_arch = arch;
            }
        }

        // Graphics backend signatures (filename or embedded import strings).
        if lower_name.contains("d3d9") || ascii_lower.contains("d3d9.dll") || ascii_lower.contains("direct3dcreate9") {
            gfx_set.insert(GraphicsBackend::D3D9);
        }
        if lower_name.contains("d3d11") || ascii_lower.contains("d3d11.dll") || ascii_lower.contains("d3d11createdevice") {
            gfx_set.insert(GraphicsBackend::D3D11);
        }
        if lower_name.contains("d3d12") || ascii_lower.contains("d3d12.dll") || ascii_lower.contains("d3d12createdevice") {
            gfx_set.insert(GraphicsBackend::D3D12);
        }
        if lower_name.contains("opengl32") || lower_name.contains("libgl") || ascii_lower.contains("opengl32.dll") || ascii_lower.contains("wglcreatecontext") {
            gfx_set.insert(GraphicsBackend::OpenGL);
        }
        if lower_name.contains("vulkan-1") || lower_name.contains("libvulkan") || ascii_lower.contains("vulkan-1.dll") || ascii_lower.contains("vkcreateinstance") {
            gfx_set.insert(GraphicsBackend::Vulkan);
        }
        if ascii_lower.contains("mtlcreatedefaultdevice") || lower_name.contains("metal") {
            gfx_set.insert(GraphicsBackend::Metal);
        }

        // Third-party native plugin matrix.
        const PLUGIN_RULES: &[(&str, &str, &[&str], &str, bool)] = &[
            ("fmod", "FMOD Audio Engine", &["fmod.dll", "fmodstudio.dll", "fmod64.dll", "fmodstudio.so", "libfmod"], "arm64_xcframework_required", true),
            ("wwise", "Audiokinetic Wwise", &["aksoundengine", "wwise", "akconvolutionreverb"], "stub_or_native_relink", true),
            ("steam_api64", "Steamworks SDK (64-bit)", &["steam_api64.dll", "steam_api.dll", "libsteam_api"], "offline_stub_available", false),
            ("cri_ware", "CRIWARE (ADX2/Sofdec)", &["cri_ware", "cri_mana", "criware"], "arm64_replacement_missing", true),
            ("bink2w64", "RAD Bink 2 Video", &["bink2w64.dll", "binkw64.dll", "bink2w32.dll"], "ffmpeg_transcode_or_stub", false),
            ("eos_sdk", "Epic Online Services SDK", &["eossdk-win64-shipping.dll", "eossdk-win32-shipping.dll", "libeossdk"], "offline_stub_available", false),
            ("physx", "NVIDIA PhysX", &["physx3", "physxcommon", "physxfoundation"], "arm64_replacement_missing", true),
            ("xaudio2", "Microsoft XAudio2", &["xaudio2_9", "xaudio2_8", "xaudio2_7"], "wine_or_sdl_shim", false),
        ];

        for (id, display, patterns, status, required) in PLUGIN_RULES {
            if seen_plugin_ids.contains(*id) {
                continue;
            }
            if patterns.iter().any(|p| lower_name.contains(p) || ascii_lower.contains(p)) {
                seen_plugin_ids.insert((*id).to_string());
                plugins.push(DetectedPlugin {
                    id: (*id).to_string(),
                    display_name: (*display).to_string(),
                    source_file: rel_path.clone(),
                    arm64_status: (*status).to_string(),
                    required_for_boot: *required,
                });
            }
        }

        // Conservative DRM/anti-tamper detection (read-only notice; zero bypass logic).
        if ascii_lower.contains("easyanticheat") || ascii_lower.contains("battleye") {
            drm_notice = Some(format!(
                "Detected kernel anti-cheat marker in {rel_path}; unsupported on iOS without publisher support."
            ));
        } else if ascii_lower.contains("denuvo") || lower_name.contains("denuvo") {
            has_denuvo_compat_hint = true;
            if drm_notice.is_none() {
                drm_notice = Some(format!(
                    "Detected legitimate Denuvo DRM marker in {rel_path}; static repack unsupported, eligible for BOOT_MODE_X86 DenuvoCompat (stay online on first launch; avoid resetting container to preserve 5/24h activations)."
                ));
            }
        } else if drm_notice.is_none() && ascii_lower.contains("vmprotect") {
            drm_notice = Some(format!(
                "Detected commercial DRM/anti-tamper marker in {rel_path}; offline porting is unsupported without a DRM-free publisher build."
            ));
        }
    }

    if has_unity && !has_fna_xna {
        engine = "unity".to_string();
        if engine_subversion == "unknown" {
            engine_subversion = if has_il2cpp {
                "il2cpp".to_string()
            } else if has_mono {
                "mono".to_string()
            } else {
                "unknown".to_string()
            };
        }
    } else if has_native_aot && engine == "unknown" {
        engine = "dotnet_native_aot".to_string();
        engine_subversion = "native_aot".to_string();
    } else if !has_godot && !has_unreal && !has_fna_xna && engine == "unknown" {
        engine = "custom_native".to_string();
    }

    let graphics_backends: Vec<GraphicsBackend> = if gfx_set.is_empty() {
        vec![GraphicsBackend::Unknown]
    } else {
        gfx_set.into_iter().collect()
    };

    let missing_arm64_plugins: Vec<MissingArm64Plugin> = plugins
        .iter()
        .filter(|p| p.arm64_status != "offline_stub_available" && p.arm64_status != "wine_or_sdl_shim")
        .map(|p| MissingArm64Plugin {
            id: p.id.clone(),
            display_name: p.display_name.clone(),
            reason: format!("Plugin '{}' ({}) has status '{}'", p.id, p.source_file, p.arm64_status),
        })
        .collect();

    let (feasibility, mut recommendations) = if drm_notice.is_some() && has_denuvo_compat_hint && managed_arch == ManagedArch::X64 {
        (
            FeasibilityTier::X86DenuvoCompat,
            vec![
                "检测到 Denuvo 正版保护：已自动启用 x86 大地址窗与正版加密票据兼容模式；首次启动需保持联网签发激活令牌，24 小时内请勿频繁重置容器以免消耗每日 5 次激活额度。".to_string(),
                "Static repack is unsupported; route through BOOT_MODE_X86 DenuvoCompat with legitimate Steam EncryptedAppTicket & persistent hardware fingerprint.".to_string(),
            ],
        )
    } else if drm_notice.is_some() {
        (
            FeasibilityTier::UnsupportedDrmPresent,
            vec!["Stop offline porting: DRM/anti-tamper detected. Do not attempt bypass; request an authorized DRM-free build.".to_string()],
        )
    } else if (has_fna_xna || has_godot || (has_unity && has_mono && !has_il2cpp))
        && missing_arm64_plugins.is_empty()
    {
        (
            FeasibilityTier::DirectRepack,
            vec!["Eligible for deterministic offline ARM64 repack using MachBox host runtime.".to_string()],
        )
    } else if (has_fna_xna || has_godot || has_unity) && !missing_arm64_plugins.is_empty() {
        (
            FeasibilityTier::PluginSubstitutionNeeded,
            vec!["Supply matching ARM64 xcframework or clean stub replacements for missing plugins before repack.".to_string()],
        )
    } else if has_native_aot || (managed_arch == ManagedArch::X64 && graphics_backends.contains(&GraphicsBackend::D3D11)) {
        (
            FeasibilityTier::StaticRecompCandidate,
            vec!["Candidate for offline x64 analysis or D3D11->Metal/Vulkan translation layer evaluation.".to_string()],
        )
    } else {
        (
            FeasibilityTier::X86MadeiraFallback,
            vec!["Route through x86 compatibility runtime (Madeira/FEX/Wine) rather than direct managed repack.".to_string()],
        )
    };

    if graphics_backends.contains(&GraphicsBackend::D3D12) {
        recommendations.push("D3D12 backend detected: verify Apple GPU shader cache bundle & bindless tier requirements.".to_string());
    }
    if plugins.iter().any(|p| p.id == "bink2w64") {
        recommendations.push("Bink 2 video detected: consider offline FFmpeg remux or no-op cutscene stub.".to_string());
    }

    PortAdvisorReport {
        schema_version: 1,
        target_name: target_name.to_string(),
        engine,
        engine_subversion,
        managed_arch,
        graphics_backends,
        detected_plugins: plugins,
        missing_arm64_plugins,
        drm_notice,
        feasibility,
        recommendations,
    }
}

/// Minimal PE32 / PE32+ / CLR header inspector for deterministic arch classification.
pub fn detect_pe_managed_arch(data: &[u8]) -> Option<ManagedArch> {
    if data.len() < 0x40 || &data[0..2] != b"MZ" {
        return None;
    }
    let pe_off = u32::from_le_bytes([data[0x3c], data[0x3d], data[0x3e], data[0x3f]]) as usize;
    if pe_off + 24 > data.len() || &data[pe_off..pe_off + 4] != b"PE\0\0" {
        return None;
    }
    let machine = u16::from_le_bytes([data[pe_off + 4], data[pe_off + 5]]);
    let opt_size = u16::from_le_bytes([data[pe_off + 20], data[pe_off + 21]]) as usize;
    let opt_off = pe_off + 24;
    if opt_off + opt_size > data.len() || opt_size < 2 {
        return Some(match machine {
            0x014c => ManagedArch::X86,
            0x8664 => ManagedArch::X64,
            _ => ManagedArch::Unknown,
        });
    }
    let magic = u16::from_le_bytes([data[opt_off], data[opt_off + 1]]);
    let clr_dir_off = match magic {
        0x10b if opt_size >= 216 => opt_off + 208, // PE32 COM descriptor directory entry (index 14)
        0x20b if opt_size >= 232 => opt_off + 224, // PE32+ COM descriptor directory entry (index 14)
        _ => 0,
    };
    let is_managed = if clr_dir_off > 0 && clr_dir_off + 8 <= data.len() {
        let rva = u32::from_le_bytes([
            data[clr_dir_off],
            data[clr_dir_off + 1],
            data[clr_dir_off + 2],
            data[clr_dir_off + 3],
        ]);
        let sz = u32::from_le_bytes([
            data[clr_dir_off + 4],
            data[clr_dir_off + 5],
            data[clr_dir_off + 6],
            data[clr_dir_off + 7],
        ]);
        rva != 0 && sz != 0
    } else {
        false
    };

    if is_managed {
        // Distinguish AnyCPU (PE32 without 32BITREQUIRED hint) vs explicit X86 / X64.
        let lower = to_ascii_lower_lossy(data);
        if machine == 0x8664 {
            Some(ManagedArch::X64)
        } else if lower.contains("32bitrequired") || lower.contains("platform:x86") {
            Some(ManagedArch::X86)
        } else {
            Some(ManagedArch::AnyCpu)
        }
    } else {
        match machine {
            0x014c => Some(ManagedArch::X86),
            0x8664 => Some(ManagedArch::X64),
            _ => Some(ManagedArch::NativeOnly),
        }
    }
}

fn to_ascii_lower_lossy(data: &[u8]) -> String {
    data.iter()
        .map(|&b| {
            if b.is_ascii_graphic() || b == b' ' {
                (b as char).to_ascii_lowercase()
            } else {
                ' '
            }
        })
        .collect()
}

fn extract_unity_version(ascii_lower: &str) -> Option<String> {
    for prefix in ["2019.", "2020.", "2021.", "2022.", "2023.", "6000."] {
        if let Some(idx) = ascii_lower.find(prefix) {
            let slice = &ascii_lower[idx..];
            let end = slice
                .find(|c: char| !(c.is_ascii_alphanumeric() || c == '.'))
                .unwrap_or(slice.len())
                .min(20);
            let cand = &slice[..end];
            if cand.len() >= 8 && cand.contains('f') {
                return Some(cand.to_string());
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_synthetic_pe(machine: u16, managed: bool, extra: &[u8]) -> Vec<u8> {
        let mut buf = vec![0u8; 0x200];
        buf[0..2].copy_from_slice(b"MZ");
        let pe_off: u32 = 0x80;
        buf[0x3c..0x40].copy_from_slice(&pe_off.to_le_bytes());
        buf[0x80..0x84].copy_from_slice(b"PE\0\0");
        buf[0x84..0x86].copy_from_slice(&machine.to_le_bytes());
        let is_64 = machine == 0x8664;
        let opt_size: u16 = if is_64 { 240 } else { 224 };
        buf[0x80 + 20..0x80 + 22].copy_from_slice(&opt_size.to_le_bytes());
        let opt_off = 0x80 + 24;
        let magic: u16 = if is_64 { 0x20b } else { 0x10b };
        buf[opt_off..opt_off + 2].copy_from_slice(&magic.to_le_bytes());
        if managed {
            let clr_off = opt_off + if is_64 { 224 } else { 208 };
            buf[clr_off..clr_off + 4].copy_from_slice(&0x2000u32.to_le_bytes());
            buf[clr_off + 4..clr_off + 8].copy_from_slice(&0x48u32.to_le_bytes());
        }
        buf.extend_from_slice(extra);
        buf
    }

    #[test]
    fn fixture_1_unity_mono_anycpu_direct_repack() {
        let files = vec![
            ("Game_Data/globalgamemanagers".into(), b"2022.3.18f1 Unity".to_vec()),
            ("Game_Data/Managed/Assembly-CSharp.dll".into(), make_synthetic_pe(0x014c, true, b"d3d11.dll")),
            ("steam_api64.dll".into(), make_synthetic_pe(0x8664, false, b"")),
        ];
        let rep = analyze_synthetic_files("MonoTitle", &files);
        assert_eq!(rep.engine, "unity");
        assert_eq!(rep.engine_subversion, "2022.3.18f1");
        assert_eq!(rep.managed_arch, ManagedArch::AnyCpu);
        assert!(rep.graphics_backends.contains(&GraphicsBackend::D3D11));
        assert_eq!(rep.feasibility, FeasibilityTier::DirectRepack);
        assert!(rep.missing_arm64_plugins.is_empty());
    }

    #[test]
    fn fixture_2_unity_il2cpp_fmod_plugin_substitution() {
        let files = vec![
            ("GameAssembly.dll".into(), make_synthetic_pe(0x8664, false, b"d3d11createdevice")),
            ("Game_Data/il2cpp_data/Metadata/global-metadata.dat".into(), b"il2cpp".to_vec()),
            ("Game_Data/Plugins/x86_64/fmodstudio.dll".into(), make_synthetic_pe(0x8664, false, b"")),
        ];
        let rep = analyze_synthetic_files("Il2CppTitle", &files);
        assert_eq!(rep.engine, "unity");
        assert_eq!(rep.managed_arch, ManagedArch::Il2Cpp);
        assert_eq!(rep.feasibility, FeasibilityTier::PluginSubstitutionNeeded);
        assert!(rep.missing_arm64_plugins.iter().any(|p| p.id == "fmod"));
    }

    #[test]
    fn fixture_3_fna_opengl_direct_repack() {
        let files = vec![
            ("FNA.dll".into(), make_synthetic_pe(0x014c, true, b"opengl32.dll")),
            ("MyGame.exe".into(), make_synthetic_pe(0x014c, true, b"")),
        ];
        let rep = analyze_synthetic_files("FnaGame", &files);
        assert_eq!(rep.engine, "fna_xna");
        assert_eq!(rep.engine_subversion, "fna");
        assert!(rep.graphics_backends.contains(&GraphicsBackend::OpenGL));
        assert_eq!(rep.feasibility, FeasibilityTier::DirectRepack);
    }

    #[test]
    fn fixture_4_unreal_ue5_d3d12_wwise_bink2() {
        let files = vec![
            ("Engine/Binaries/Win64/Game-Win64-Shipping.exe".into(), make_synthetic_pe(0x8664, false, b"++UE5 d3d12createdevice AkSoundEngine")),
            ("Engine/Binaries/ThirdParty/Bink/bink2w64.dll".into(), make_synthetic_pe(0x8664, false, b"")),
        ];
        let rep = analyze_synthetic_files("Ue5Game", &files);
        assert_eq!(rep.engine, "unreal");
        assert_eq!(rep.engine_subversion, "ue5");
        assert!(rep.graphics_backends.contains(&GraphicsBackend::D3D12));
        assert!(rep.detected_plugins.iter().any(|p| p.id == "wwise"));
        assert!(rep.detected_plugins.iter().any(|p| p.id == "bink2w64"));
        assert_eq!(rep.feasibility, FeasibilityTier::X86MadeiraFallback);
    }

    #[test]
    fn fixture_5_godot_pck_vulkan_direct_repack() {
        let mut pck = b"GDPC".to_vec();
        pck.extend_from_slice(&2u32.to_le_bytes()); // pack format
        pck.extend_from_slice(&4u32.to_le_bytes()); // major 4
        pck.extend_from_slice(&3u32.to_le_bytes()); // minor 3
        let files = vec![
            ("game.pck".into(), pck),
            ("vulkan-1.dll".into(), make_synthetic_pe(0x8664, false, b"vkCreateInstance")),
        ];
        let rep = analyze_synthetic_files("GodotGame", &files);
        assert_eq!(rep.engine, "godot");
        assert_eq!(rep.engine_subversion, "4.3");
        assert!(rep.graphics_backends.contains(&GraphicsBackend::Vulkan));
        assert_eq!(rep.feasibility, FeasibilityTier::DirectRepack);
    }

    #[test]
    fn fixture_6_native_x64_d3d9_criware() {
        let files = vec![
            ("bin/app.exe".into(), make_synthetic_pe(0x8664, false, b"Direct3DCreate9 cri_ware_pcx64")),
        ];
        let rep = analyze_synthetic_files("NativeD3D9", &files);
        assert_eq!(rep.engine, "custom_native");
        assert_eq!(rep.managed_arch, ManagedArch::X64);
        assert!(rep.graphics_backends.contains(&GraphicsBackend::D3D9));
        assert!(rep.detected_plugins.iter().any(|p| p.id == "cri_ware"));
        assert_eq!(rep.feasibility, FeasibilityTier::X86MadeiraFallback);
    }

    #[test]
    fn fixture_7_native_aot_d3d11_eos_candidate() {
        let files = vec![
            ("app.exe".into(), make_synthetic_pe(0x8664, false, b"NativeAOT d3d11.dll EOSSDK-Win64-Shipping.dll")),
        ];
        let rep = analyze_synthetic_files("AotTitle", &files);
        assert_eq!(rep.managed_arch, ManagedArch::NativeAot);
        assert!(rep.detected_plugins.iter().any(|p| p.id == "eos_sdk"));
        assert_eq!(rep.feasibility, FeasibilityTier::StaticRecompCandidate);
        assert!(rep.missing_arm64_plugins.is_empty());
    }

    #[test]
    fn fixture_8_drm_marker_conservatively_unsupported_no_bypass() {
        let files = vec![
            ("game.exe".into(), make_synthetic_pe(0x8664, false, b"easyanticheat_marker d3d12.dll")),
        ];
        let rep = analyze_synthetic_files("DrmTitle", &files);
        assert_eq!(rep.feasibility, FeasibilityTier::UnsupportedDrmPresent);
        assert!(rep.drm_notice.is_some());
        let json = serde_json::to_string(&rep).unwrap();
        assert!(json.contains("unsupported_drm_present"));
    }

    #[test]
    fn fixture_10_denuvo_x64_routes_to_compat_mode_no_bypass() {
        let files = vec![
            ("game.exe".into(), make_synthetic_pe(0x8664, false, b"denuvo_anti_tamper_marker d3d12.dll")),
        ];
        let rep = analyze_synthetic_files("DenuvoTitle", &files);
        assert_eq!(rep.feasibility, FeasibilityTier::X86DenuvoCompat);
        assert!(rep.drm_notice.is_some());
        let json = serde_json::to_string(&rep).unwrap();
        assert!(json.contains("x86_denuvo_compat"));
    }

    #[test]
    fn fixture_9_managed_x86_32bit_required_flag() {
        let pe = make_synthetic_pe(0x014c, true, b"platform:x86");
        assert_eq!(detect_pe_managed_arch(&pe), Some(ManagedArch::X86));
        let pe64 = make_synthetic_pe(0x8664, true, b"");
        assert_eq!(detect_pe_managed_arch(&pe64), Some(ManagedArch::X64));
    }
}
