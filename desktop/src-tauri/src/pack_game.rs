use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use regex::Regex;
use serde::{Deserialize, Serialize};
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::engine_inspector as ei;
use crate::engine_repack;
use crate::gap::{self, IosSdkIndex};
use crate::macho;
use crate::paths::ResourceLocator;
use crate::scan_reservations::{self, ReservationSite};
use crate::stub_emitter;

#[derive(Clone, Debug)]
pub struct PackOptions {
    pub input_path: PathBuf,
    pub out_game_dir: PathBuf,
    pub zip_out: Option<PathBuf>,
    pub artwork: Option<PathBuf>,
    pub steam_app_id: String,
    pub repack_engine: String,
    pub allow_network: bool,
    pub cold_boot: bool,
    pub bounded_reservations: bool,
    pub hardware_profile: Option<serde_json::Value>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PackResult {
    pub out_dir: String,
    pub zip_path: String,
    pub manifest: serde_json::Value,
    pub shims_count: usize,
    pub reservation_sites_count: usize,
}

fn lib_name(path: &str) -> String {
    let base = Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(path);
    base.split('.').next().unwrap_or(base).to_string()
}

fn ios_path(mac_path: &str, ios_names: &HashSet<String>) -> String {
    if ios_names.contains(mac_path) {
        return mac_path.to_string();
    }
    let fw_re = Regex::new(r"([\w.-]+)\.framework/Versions/[^/]+/([\w.-]+)$").unwrap();
    if let Some(caps) = fw_re.captures(mac_path) {
        if caps.get(1).map(|m| m.as_str()) == caps.get(2).map(|m| m.as_str()) {
            let nm = &caps[1];
            return fw_re.replace(mac_path, format!("{nm}.framework/{nm}")).into_owned();
        }
    }
    mac_path.to_string()
}

fn linkable_owner(idx: &mut IosSdkIndex, sym: &str) -> Option<String> {
    idx.linkable_owner(sym)
}

fn rel_loader(from_file: &Path, target_dir: &Path) -> String {
    let from_dir = from_file.parent().unwrap_or(from_file);
    let f_comps: Vec<_> = from_dir.components().collect();
    let t_comps: Vec<_> = target_dir.components().collect();
    let mut common = 0usize;
    while common < f_comps.len() && common < t_comps.len() && f_comps[common] == t_comps[common] {
        common += 1;
    }
    let mut parts = Vec::new();
    for _ in common..f_comps.len() {
        parts.push("..".to_string());
    }
    for c in &t_comps[common..] {
        parts.push(c.as_os_str().to_string_lossy().into_owned());
    }
    if parts.is_empty() {
        "@loader_path".to_string()
    } else {
        format!("@loader_path/{}", parts.join("/"))
    }
}

fn is_already_compressed_ext(ext: &str) -> bool {
    matches!(
        ext,
        "png" | "jpg" | "jpeg" | "webp" | "gif"
            | "mp4" | "mov" | "m4v" | "webm"
            | "ogg" | "mp3" | "aac" | "m4a" | "flac" | "bank"
            | "zip" | "7z" | "gz" | "bz2" | "xz"
            | "assets" | "resource" | "pak" | "ress"
    )
}

pub fn create_game_zip(
    game_dir: &Path,
    zip_path: &Path,
    progress_cb: &dyn Fn(&str, &str, f32),
) -> Result<PathBuf, String> {
    if let Some(par) = zip_path.parent() {
        fs::create_dir_all(par).map_err(|e| format!("create zip parent {}: {e}", par.display()))?;
    }
    let mut files = Vec::new();
    for ent in WalkDir::new(game_dir).into_iter().flatten() {
        if ent.file_type().is_file() {
            let bn = ent.file_name().to_string_lossy();
            if bn == ".DS_Store" || bn.starts_with("._") {
                continue;
            }
            files.push(ent.path().to_path_buf());
        }
    }
    files.sort();
    let total = files.len().max(1);
    let out_f = File::create(zip_path).map_err(|e| format!("create zip {}: {e}", zip_path.display()))?;
    let mut zf = ZipWriter::new(out_f);
    let mut buf = vec![0u8; 256 * 1024];

    for (idx, full) in files.iter().enumerate() {
        let Ok(rel) = full.strip_prefix(game_dir) else {
            continue;
        };
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        let ext = full
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        let comp = if is_already_compressed_ext(&ext) {
            CompressionMethod::Stored
        } else {
            CompressionMethod::Deflated
        };
        let fsize = fs::metadata(full).map(|m| m.len()).unwrap_or(0);
        let opts = SimpleFileOptions::default()
            .compression_method(comp)
            .large_file(fsize >= 0xFFFF_FFFF);
        zf.start_file(&rel_str, opts).map_err(|e| format!("zip start {rel_str}: {e}"))?;
        let mut src = File::open(full).map_err(|e| format!("open {}: {e}", full.display()))?;
        loop {
            let n = src.read(&mut buf).map_err(|e| format!("read {}: {e}", full.display()))?;
            if n == 0 {
                break;
            }
            zf.write_all(&buf[..n]).map_err(|e| format!("zip write {rel_str}: {e}"))?;
        }
        if idx % 40 == 0 || idx + 1 == files.len() {
            let frac = (idx + 1) as f32 / (total as f32);
            progress_cb("zip", &format!("正在压缩游戏包 {}/{total}: {rel_str}", idx + 1), 0.85 + 0.14 * frac);
        }
    }
    zf.finish().map_err(|e| format!("zip finish: {e}"))?;
    Ok(zip_path.to_path_buf())
}

fn discover_local_steam_app_id(source_dir: &Path) -> String {
    if !source_dir.is_dir() {
        return String::new();
    }
    let sd_p = source_dir.join("steam_data.json");
    if sd_p.is_file() {
        if let Ok(raw) = fs::read_to_string(&sd_p) {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                let aid = v.get("app_id").and_then(|x| {
                    x.as_str()
                        .map(String::from)
                        .or_else(|| x.as_u64().map(|n| n.to_string()))
                });
                if let Some(s) = aid {
                    let st = s.trim();
                    if !st.is_empty() && st.chars().all(|c| c.is_ascii_digit()) {
                        return st.to_string();
                    }
                }
            }
        }
    }
    let txt_p = source_dir.join("steam_appid.txt");
    if txt_p.is_file() {
        if let Ok(raw) = fs::read_to_string(&txt_p) {
            let st = raw.trim();
            if !st.is_empty() && st.chars().all(|c| c.is_ascii_digit()) {
                return st.to_string();
            }
        }
    }
    if let Some(parent) = source_dir.parent() {
        if parent.file_name().and_then(|s| s.to_str()).map(|s| s.eq_ignore_ascii_case("common")).unwrap_or(false) {
            if let Some(steamapps) = parent.parent() {
                let folder_name = source_dir.file_name().and_then(|s| s.to_str()).unwrap_or("");
                if let Ok(rd) = fs::read_dir(steamapps) {
                    for ent in rd.flatten() {
                        let p = ent.path();
                        let fn_name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
                        if fn_name.starts_with("appmanifest_") && fn_name.ends_with(".acf") {
                            if let Ok(raw) = fs::read_to_string(&p) {
                                let vdf = ei::parse_vdf(&raw);
                                let st = vdf.get("AppState").and_then(|v| v.as_map()).unwrap_or(&vdf);
                                let idir = st.get("installdir").and_then(|v| v.as_str()).unwrap_or("");
                                let aid = st.get("appid").and_then(|v| v.as_str()).unwrap_or("");
                                if idir == folder_name && !aid.is_empty() {
                                    return aid.to_string();
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    String::new()
}

pub fn pack_game(
    opts: &PackOptions,
    locator: &ResourceLocator,
    index: &ei::CompatIndex,
    progress_cb: &dyn Fn(&str, &str, f32),
) -> Result<PackResult, String> {
    let shims_json = locator
        .base_shims_json()
        .ok_or_else(|| "安装包缺少 tools/base_shims.json".to_string())?;
    let sdk_index_p = locator
        .ios_sdk_index()
        .ok_or_else(|| "安装包缺少 tools/ios_sdk_index.txt.xz".to_string())?;

    let base_exports = gap::load_base_shims_json(&shims_json)?;
    let mut idx = IosSdkIndex::load_xz(&sdk_index_p)?;

    let mut mac_app = opts.input_path.clone();
    let mut repack_tmp: Option<PathBuf> = None;
    let mut repack_meta: Option<(String, String, Vec<String>, String)> = None;
    let orig_source = if opts.input_path.is_dir() {
        opts.input_path.clone()
    } else {
        opts.input_path.parent().unwrap_or(&opts.input_path).to_path_buf()
    };

    let want_repack = !opts.repack_engine.eq_ignore_ascii_case("none");
    let is_app_dir = mac_app.is_dir()
        && mac_app
            .file_name()
            .and_then(|s| s.to_str())
            .map(|s| s.ends_with(".app"))
            .unwrap_or(false);

    if want_repack {
        let should_try_repack = if !is_app_dir {
            true
        } else {
            let insp = ei::inspect_installed_game(&mac_app, Some(&mac_app), index);
            insp.repack_supported
        };
        if should_try_repack {
            progress_cb("repack", "正在进行 L1/L2 零 JIT 引擎换壳...", 0.08);
            let tmp_dir = std::env::temp_dir().join(format!("machbox_repack_{}", uuid::Uuid::new_v4()));
            let out_repacked = tmp_dir.join("Repacked.app");
            let rep = engine_repack::repack_game(
                &mac_app,
                &out_repacked,
                &opts.repack_engine,
                locator,
                index,
                progress_cb,
            )?;
            mac_app = rep.out_app.clone();
            repack_meta = Some((rep.engine, rep.engine_version, rep.injected_shims, rep.game_name));
            repack_tmp = Some(tmp_dir);
        }
    }

    let result = pack_game_prepared(
        &mac_app,
        opts,
        &base_exports,
        &mut idx,
        &orig_source,
        repack_meta,
        progress_cb,
    );

    if let Some(td) = repack_tmp {
        let _ = fs::remove_dir_all(td);
    }
    result
}

fn pack_game_prepared(
    mac_app: &Path,
    opts: &PackOptions,
    base_exports: &HashMap<String, HashSet<String>>,
    idx: &mut IosSdkIndex,
    orig_source: &Path,
    repack_meta: Option<(String, String, Vec<String>, String)>,
    progress_cb: &dyn Fn(&str, &str, f32),
) -> Result<PackResult, String> {
    let src_contents = mac_app.join("Contents");
    let info_p = src_contents.join("Info.plist");
    if !info_p.is_file() {
        return Err(format!("找不到有效 macOS .app 描述文件: {}", info_p.display()));
    }
    let plist_val = plist::Value::from_file(&info_p).map_err(|e| format!("读取 Info.plist 失败: {e}"))?;
    let dict = plist_val.as_dictionary().ok_or_else(|| "Info.plist 格式错误".to_string())?;
    let exe = dict
        .get("CFBundleExecutable")
        .and_then(|v| v.as_string())
        .ok_or_else(|| "Info.plist 缺少 CFBundleExecutable".to_string())?
        .to_string();
    let bundle_id = dict
        .get("CFBundleIdentifier")
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();
    let display_name = dict
        .get("CFBundleDisplayName")
        .or_else(|| dict.get("CFBundleName"))
        .and_then(|v| v.as_string())
        .unwrap_or(&exe)
        .to_string();

    let generic_runners = [
        "love", "rpgmakerhost", "fnahost", "godot", "macos", "renpy", "nwjs", "electron", "game",
    ];
    let id_src = repack_meta
        .as_ref()
        .map(|m| m.3.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            if generic_runners.contains(&exe.to_lowercase().as_str()) {
                display_name.as_str()
            } else {
                exe.as_str()
            }
        });
    let mut game_id: String = id_src
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c.to_ascii_lowercase() } else { '_' })
        .collect();
    game_id = game_id.trim_matches('_').to_string();
    if game_id.is_empty() {
        game_id = exe.to_lowercase();
    }

    let out = &opts.out_game_dir;
    let _ = fs::remove_dir_all(out);
    let mac_root = out.join("Mac");
    let contents = mac_root.join("Contents");
    progress_cb("copy", &format!("正在复制并整理游戏包 {}...", display_name), 0.15);
    engine_repack::copy_dir_deref(&src_contents, &contents, &["_CodeSignature"])?;
    engine_repack::repair_framework_symlinks_in_app(&mac_root);
    let _ = fs::remove_dir_all(contents.join("_CodeSignature"));

    let mut steam_app_id = opts.steam_app_id.trim().to_string();
    if orig_source.is_dir() {
        for sib in ["steam_data.json", "steam_appid.txt"] {
            let sp = orig_source.join(sib);
            if sp.is_file() {
                let _ = fs::copy(&sp, mac_root.join(sib));
            }
        }
        if steam_app_id.is_empty() {
            steam_app_id = discover_local_steam_app_id(orig_source);
        }
    }

    // Patch .metallib platform bits for iOS
    let mut patched_mtlb = 0usize;
    for ent in WalkDir::new(&mac_root).into_iter().flatten() {
        if ent.file_type().is_file()
            && ent.file_name().to_string_lossy().to_lowercase().ends_with(".metallib")
        {
            if let Ok(true) = macho::patch_metallib_header(ent.path()) {
                patched_mtlb += 1;
            }
        }
    }
    if patched_mtlb > 0 {
        progress_cb("metallib", &format!("已修复 {patched_mtlb} 个 Metal 着色器库头信息"), 0.25);
    }

    let macos_dir = contents.join("MacOS");
    let orig_exe = macos_dir.join(&exe);
    let main_dylib = macos_dir.join(format!("{exe}.dylib"));
    if !orig_exe.is_file() {
        return Err(format!("找不到主程序二进制: {}", orig_exe.display()));
    }
    fs::rename(&orig_exe, &main_dylib).map_err(|e| format!("重命名主程序失败: {e}"))?;

    let all_machos: Vec<PathBuf> = WalkDir::new(&mac_root)
        .into_iter()
        .flatten()
        .filter(|e| macho::is_macho_binary(e.path()))
        .map(|e| e.path().to_path_buf())
        .collect();
    progress_cb("macho", &format!("正在处理 {} 个 Mach-O 二进制切片...", all_machos.len()), 0.35);

    let mut machos = Vec::new();
    for m in all_machos {
        let archs = macho::macho_archs(&m);
        if !archs.iter().any(|a| a == "arm64") {
            if m == main_dylib {
                return Err(format!("该游戏缺少 Apple Silicon arm64 原生切片 (archs={archs:?})"));
            }
            let _ = fs::remove_file(&m);
            continue;
        }
        macho::thin_to_arm64(&m)?;
        macho::set_build_version_ios(&m, (17, 0, 0), (18, 0, 0), macho::PLATFORM_IOS)?;
        macho::align_string_pool(&m)?;
        macho::fix_zerofill_offsets(&m)?;
        machos.push(m);
    }

    let entry_offset = macho::convert_execute_to_dylib(
        &main_dylib,
        &format!("@loader_path/{}", main_dylib.file_name().unwrap().to_string_lossy()),
    )?;
    progress_cb("macho", &format!("已将主程序转换为 iOS dylib (entry_offset=0x{entry_offset:x})"), 0.48);

    let mut reservation_sites: Vec<ReservationSite> = Vec::new();
    for m in &machos {
        let sz = fs::metadata(m).map(|md| md.len()).unwrap_or(0);
        if *m == main_dylib || sz >= (4 << 20) {
            if let Ok(sites) = scan_reservations::scan_macho_reservations(m, 8, 4) {
                reservation_sites.extend(sites);
            }
        }
    }

    progress_cb("shims", "正在分析 iOS 系统库符号差异并生成轻量垫片...", 0.58);
    let data_name_re = Regex::new(
        r"^_(k[A-Z_]|NS\w*(Notification|ColorSpace|PasteboardType\w*|PboardType|Key|RunLoopMode|VersionNumber|DeviceSize|ErrorDomain)$|NS\w*Hint\w*|NSFontWeight|NSApp$|AVCaptureSessionPreset\w*|MTL\w*(Key|ErrorDomain)|\$s.*Mn$)"
    ).unwrap();
    let str_const_re = Regex::new(
        r"Notification|Key|Property|Type|Name|ColorSpace|Pasteboard|RunLoopMode|Hint|kSecOID|kCFNetwork|kCGDisplay|kTIS|Preset|ErrorDomain"
    ).unwrap();

    let mut reexport_instead = HashMap::new();
    reexport_instead.insert("Cocoa", "@rpath/libShim_AppKit.dylib");
    reexport_instead.insert("libGL", "@rpath/libShim_OpenGL.dylib");
    let mut shim_aliases = HashMap::new();
    shim_aliases.insert("AudioToolbox", "AudioUnit");

    let ios_names = idx.names.clone();
    let target_of = |p: &str| -> Option<String> {
        let ln = lib_name(p);
        let t = reexport_instead
            .get(ln.as_str())
            .map(|s| s.to_string())
            .unwrap_or_else(|| ios_path(p, &ios_names));
        if ios_names.contains(&t) || t.starts_with("@rpath/") {
            Some(t)
        } else {
            None
        }
    };

    let mut deps_by_macho: HashMap<PathBuf, Vec<String>> = HashMap::new();
    let mut by_name: HashMap<String, String> = HashMap::new();
    let mut missing: HashMap<String, BTreeSet<String>> = HashMap::new();
    let mut foreign: HashMap<String, BTreeSet<String>> = HashMap::new();

    for m in &machos {
        let dlist: Vec<String> = macho::get_dependents(m)
            .unwrap_or_default()
            .into_iter()
            .filter(|p| p.starts_with("/System/") || p.starts_with("/usr/lib/") || p.starts_with('@'))
            .collect();
        for dep in &dlist {
            if dep.starts_with('/') {
                by_name.insert(lib_name(dep), dep.clone());
            }
        }
        deps_by_macho.insert(m.clone(), dlist);

        for imp in macho::get_imports(m).unwrap_or_default() {
            if imp.lib.starts_with('<') {
                continue;
            }
            let Some(p) = by_name.get(&imp.lib).cloned() else {
                continue;
            };
            let name = lib_name(&p);
            let alias = shim_aliases.get(name.as_str()).copied();
            if base_exports.get(&name).map(|s| s.contains(&imp.sym)).unwrap_or(false)
                || alias.and_then(|a| base_exports.get(a)).map(|s| s.contains(&imp.sym)).unwrap_or(false)
            {
                continue;
            }
            if let Some(t) = target_of(&p) {
                if !t.starts_with("@rpath/") && idx.provides(&t, &imp.sym) {
                    continue;
                }
            }
            if let Some(owner) = linkable_owner(idx, &imp.sym) {
                foreign.entry(p).or_default().insert(owner);
            } else {
                missing.entry(p).or_default().insert(imp.sym);
            }
        }
    }

    let system_libs: BTreeSet<String> = deps_by_macho
        .values()
        .flatten()
        .filter(|d| d.starts_with('/'))
        .cloned()
        .collect();
    let shims_dir = out.join("Shims");
    fs::create_dir_all(&shims_dir).map_err(|e| e.to_string())?;

    let needs_game_shim: BTreeSet<String> = system_libs
        .iter()
        .filter(|p| {
            let ln = lib_name(p);
            missing.get(*p).map(|s| !s.is_empty()).unwrap_or(false)
                || foreign.get(*p).map(|s| !s.is_empty()).unwrap_or(false)
                || (target_of(p).is_none() && !base_exports.contains_key(&ln))
                || (reexport_instead.contains_key(ln.as_str()) && !base_exports.contains_key(&ln))
        })
        .cloned()
        .collect();

    for p in &needs_game_shim {
        let name = lib_name(p);
        let out_shim = shims_dir.join(format!("libGameShim_{name}.dylib"));
        let mut reexports = Vec::new();
        if base_exports.contains_key(&name) {
            reexports.push(format!("@executable_path/Frameworks/libShim_{name}.dylib"));
        } else if let Some(al) = shim_aliases.get(name.as_str()) {
            if base_exports.contains_key(*al) {
                reexports.push(format!("@executable_path/Frameworks/libShim_{al}.dylib"));
            }
        } else if let Some(t) = target_of(p) {
            if let Some(bn) = t.strip_prefix("@rpath/") {
                reexports.push(format!("@executable_path/Frameworks/{bn}"));
            } else {
                reexports.push(t);
            }
        }
        if let Some(fset) = foreign.get(p) {
            for f in fset {
                if !reexports.contains(f) {
                    reexports.push(f.clone());
                }
            }
        }

        let mut funcs = Vec::new();
        let mut data_syms = Vec::new();
        let mut str_syms = Vec::new();
        let mut objc_cls = BTreeSet::new();
        if let Some(syms) = missing.get(p) {
            for sym in syms {
                if sym.starts_with("_OBJC_EHTYPE_$_") {
                    continue;
                }
                if let Some(cls) = sym.strip_prefix("_OBJC_CLASS_$_") {
                    objc_cls.insert(cls.to_string());
                } else if let Some(cls) = sym.strip_prefix("_OBJC_METACLASS_$_") {
                    objc_cls.insert(cls.to_string());
                } else if data_name_re.is_match(sym) {
                    if str_const_re.is_match(sym) {
                        str_syms.push(sym.clone());
                    } else {
                        data_syms.push(sym.clone());
                    }
                } else {
                    funcs.push(sym.clone());
                }
            }
        }
        let objc_list: Vec<String> = objc_cls.into_iter().collect();
        stub_emitter::emit_stub_dylib(
            &out_shim,
            &format!("@rpath/libGameShim_{name}.dylib"),
            &reexports,
            &funcs,
            &data_syms,
            &str_syms,
            &objc_list,
            &["@executable_path/Frameworks".to_string(), "@loader_path".to_string()],
            "ios",
            "@executable_path/Frameworks/libShim_AppKit.dylib",
            "MCStubObject",
        )?;
    }

    progress_cb("rewrite", "正在重写动态库依赖与 @loader_path / @rpath...", 0.72);
    let guest_fw_dir = contents.join("Frameworks");
    for m in &machos {
        let mut change_deps: HashMap<String, String> = HashMap::new();
        let l_to_contents = rel_loader(m, &contents);
        let l_to_macos = rel_loader(m, &macos_dir);
        let dlist = deps_by_macho.get(m).cloned().unwrap_or_default();

        for dep in &dlist {
            let dn = lib_name(dep);
            if needs_game_shim.contains(dep) {
                change_deps.insert(dep.clone(), format!("@rpath/libGameShim_{dn}.dylib"));
            } else if dep.starts_with('/') && base_exports.contains_key(&dn) {
                change_deps.insert(dep.clone(), format!("@executable_path/Frameworks/libShim_{dn}.dylib"));
            } else if dep.starts_with("/System/") {
                if let Some(al) = shim_aliases.get(dn.as_str()) {
                    if base_exports.contains_key(*al) {
                        change_deps.insert(dep.clone(), format!("@executable_path/Frameworks/libShim_{al}.dylib"));
                        continue;
                    }
                }
                let ip = ios_path(dep, &ios_names);
                if ip != *dep {
                    change_deps.insert(dep.clone(), ip);
                }
            } else if !dep.starts_with('/') {
                let ip = ios_path(dep, &ios_names);
                if ip != *dep {
                    change_deps.insert(dep.clone(), ip);
                } else if let Some(rest) = dep.strip_prefix("@executable_path/../") {
                    change_deps.insert(dep.clone(), format!("{l_to_contents}/{rest}"));
                } else if let Some(rest) = dep.strip_prefix("@executable_path/") {
                    change_deps.insert(dep.clone(), format!("{l_to_macos}/{rest}"));
                }
            }
        }

        let mut change_rpaths = HashMap::new();
        for rp in macho::get_rpaths(m).unwrap_or_default() {
            let new_rp = if rp == "@executable_path" {
                l_to_macos.clone()
            } else if let Some(rest) = rp.strip_prefix("@executable_path/../") {
                format!("{l_to_contents}/{rest}")
            } else if let Some(rest) = rp.strip_prefix("@executable_path/") {
                format!("{l_to_macos}/{rest}")
            } else {
                rp.clone()
            };
            if new_rp != rp {
                change_rpaths.insert(rp, new_rp);
            }
        }

        let own_id = macho::get_install_name(m).ok().flatten();
        let new_id_owned = own_id.and_then(|oid| {
            if !oid.starts_with('/') {
                let ip = ios_path(&oid, &ios_names);
                if ip != oid {
                    return Some(ip);
                }
            }
            None
        });
        let uses_rpath = dlist
            .iter()
            .any(|d| change_deps.get(d).unwrap_or(d).starts_with("@rpath/"));
        let mut wanted_rpaths = Vec::new();
        if uses_rpath || !needs_game_shim.is_empty() {
            wanted_rpaths.push("@executable_path/Frameworks".to_string());
        }
        if !needs_game_shim.is_empty() {
            wanted_rpaths.push(rel_loader(m, &shims_dir));
        }
        if uses_rpath && guest_fw_dir.is_dir() {
            wanted_rpaths.push(rel_loader(m, &guest_fw_dir));
        }
        if uses_rpath {
            wanted_rpaths.push("@loader_path".to_string());
        }

        macho::rewrite_load_commands(
            m,
            &change_deps,
            &change_rpaths,
            &wanted_rpaths,
            new_id_owned.as_deref(),
            true,
        )?;
    }

    if let Some(ref art) = opts.artwork {
        if art.is_file() {
            let ext = art.extension().and_then(|s| s.to_str()).unwrap_or("").to_lowercase();
            if ext == "jpg" || ext == "jpeg" || ext == "png" {
                let dst_ext = if ext == "png" { "png" } else { "jpg" };
                let _ = fs::copy(art, out.join(format!("cover.{dst_ext}")));
            }
        }
    }

    let app_base = mac_app.file_name().and_then(|s| s.to_str()).unwrap_or("");
    let mut redirects = BTreeMap::new();
    if !app_base.is_empty() && app_base != "Mac" {
        redirects.insert(
            format!("/{app_base}/Contents"),
            format!("Documents/Games/{game_id}/Mac/Contents"),
        );
    }

    let mut manifest = serde_json::json!({
        "id": game_id,
        "name": display_name,
        "bundle_id": bundle_id,
        "exe_name": exe,
        "dylib_rel": format!("Mac/Contents/MacOS/{exe}.dylib"),
        "mac_root_rel": "Mac",
        "entry_offset": entry_offset,
        "block_network": !opts.allow_network,
        "cold_boot": opts.cold_boot,
        "bounded_reservations": opts.bounded_reservations || !reservation_sites.is_empty(),
        "reservation_sites": reservation_sites,
        "redirects": redirects,
        "app_parent_redirect": "",
        "signed_team": "",
    });
    if !steam_app_id.is_empty() {
        manifest["steam_app_id"] = serde_json::Value::String(steam_app_id.clone());
        for d in [&mac_root, &macos_dir] {
            let _ = fs::create_dir_all(d);
            let p = d.join("steam_appid.txt");
            if !p.exists() {
                let _ = fs::write(p, format!("{steam_app_id}\n"));
            }
        }
    }
    if let Some(ref hp) = opts.hardware_profile {
        if !hp.is_null() {
            manifest["hardware_profile"] = hp.clone();
        }
    }
    if let Some((eng, ver, shims, _)) = repack_meta {
        manifest["repack"] = serde_json::json!({
            "engine": eng,
            "engine_version": ver,
            "injected_shims": shims,
        });
    }
    fs::write(
        out.join("game_manifest.json"),
        serde_json::to_string_pretty(&manifest).unwrap_or_default(),
    )
    .map_err(|e| e.to_string())?;
    progress_cb("manifest", "已生成 game_manifest.json", 0.84);

    let mut zip_str = String::new();
    if let Some(ref zp) = opts.zip_out {
        create_game_zip(out, zp, progress_cb)?;
        zip_str = zp.to_string_lossy().into_owned();
    }

    Ok(PackResult {
        out_dir: out.to_string_lossy().into_owned(),
        zip_path: zip_str,
        manifest,
        shims_count: needs_game_shim.len(),
        reservation_sites_count: reservation_sites.len(),
    })
}
