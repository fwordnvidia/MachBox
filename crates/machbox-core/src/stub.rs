//! Minimal ARM64 Mach-O stub dylib emitter with new-inode safety guard.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::fs;
use std::path::Path;

use uuid::Uuid;

use crate::macho::{
    pack_dylib_cmd, pack_rpath_cmd, pack_version, MachoError, CPU_TYPE_ARM64, LC_BUILD_VERSION,
    LC_DYSYMTAB, LC_DYLD_INFO_ONLY, LC_ID_DYLIB, LC_LOAD_DYLIB, LC_REEXPORT_DYLIB, LC_SYMTAB,
    LC_UUID, MH_MAGIC_64,
};

const PAGE_SIZE: usize = 0x4000;
const MH_DYLIB: u32 = 0x6;
const MH_NOUNDEFS: u32 = 0x1;
const MH_DYLDLINK: u32 = 0x4;
const MH_TWOLEVEL: u32 = 0x80;
const MH_NO_REEXPORTED_DYLIBS: u32 = 0x100000;
const LC_SEGMENT_64: u32 = 0x19;

#[inline]
fn align(v: usize, a: usize) -> usize {
    (v + a - 1) / a * a
}

fn push_uleb128(out: &mut Vec<u8>, mut v: u64) {
    loop {
        let b = (v & 0x7F) as u8;
        v >>= 7;
        if v != 0 {
            out.push(b | 0x80);
        } else {
            out.push(b);
            break;
        }
    }
}

fn push_u32(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn push_u64(out: &mut Vec<u8>, v: u64) {
    out.extend_from_slice(&v.to_le_bytes());
}

#[derive(Clone, Debug)]
struct SectionSpec {
    sectname: String,
    addr: u64,
    size: u64,
    offset: u64,
    align: u32,
    flags: u32,
}

fn pack_segment_cmd(
    segname: &str,
    vmaddr: u64,
    vmsize: u64,
    fileoff: u64,
    filesize: u64,
    maxprot: u32,
    initprot: u32,
    flags: u32,
    sections: &[SectionSpec],
) -> Vec<u8> {
    let cmdsize = 72 + sections.len() * 80;
    let mut out = Vec::with_capacity(cmdsize);
    push_u32(&mut out, LC_SEGMENT_64);
    push_u32(&mut out, cmdsize as u32);
    let mut sb = [0u8; 16];
    let sb_src = segname.as_bytes();
    let sl = sb_src.len().min(16);
    sb[..sl].copy_from_slice(&sb_src[..sl]);
    out.extend_from_slice(&sb);
    push_u64(&mut out, vmaddr);
    push_u64(&mut out, vmsize);
    push_u64(&mut out, fileoff);
    push_u64(&mut out, filesize);
    push_u32(&mut out, maxprot);
    push_u32(&mut out, initprot);
    push_u32(&mut out, sections.len() as u32);
    push_u32(&mut out, flags);

    for s in sections {
        let mut sname = [0u8; 16];
        let ssrc = s.sectname.as_bytes();
        sname[..ssrc.len().min(16)].copy_from_slice(&ssrc[..ssrc.len().min(16)]);
        out.extend_from_slice(&sname);
        out.extend_from_slice(&sb);
        push_u64(&mut out, s.addr);
        push_u64(&mut out, s.size);
        push_u32(&mut out, s.offset as u32);
        push_u32(&mut out, s.align);
        push_u32(&mut out, 0);
        push_u32(&mut out, 0);
        push_u32(&mut out, s.flags);
        push_u32(&mut out, 0);
        push_u32(&mut out, 0);
        push_u32(&mut out, 0);
    }
    out
}

fn encode_rebase_opcodes(seg_idx: u8, vmaddrs: &[u64], seg_vmaddr: u64) -> Vec<u8> {
    if vmaddrs.is_empty() {
        return Vec::new();
    }
    let uniq: BTreeSet<u64> = vmaddrs.iter().copied().collect();
    let mut out = Vec::new();
    out.push(0x11);
    for addr in uniq {
        let off = addr - seg_vmaddr;
        out.push(0x20 | (seg_idx & 0x0F));
        push_uleb128(&mut out, off);
        out.push(0x51);
    }
    out.push(0x00);
    while out.len() % 8 != 0 {
        out.push(0x00);
    }
    out
}

fn encode_bind_opcodes(seg_idx: u8, bindings: &[(u64, usize, String)], seg_vmaddr: u64) -> Vec<u8> {
    if bindings.is_empty() {
        return Vec::new();
    }
    let mut sorted = bindings.to_vec();
    sorted.sort_by(|a, b| (a.1, &a.2, a.0).cmp(&(b.1, &b.2, b.0)));
    let mut out = Vec::new();
    out.push(0x51);
    let mut last_ord: Option<usize> = None;
    let mut last_sym: Option<String> = None;
    for (addr, lib_ord, sym_name) in sorted {
        if last_ord != Some(lib_ord) {
            if lib_ord <= 15 {
                out.push(0x10 | (lib_ord as u8));
            } else {
                out.push(0x20);
                push_uleb128(&mut out, lib_ord as u64);
            }
            last_ord = Some(lib_ord);
        }
        if last_sym.as_deref() != Some(sym_name.as_str()) {
            out.push(0x40);
            out.extend_from_slice(sym_name.as_bytes());
            out.push(0);
            last_sym = Some(sym_name);
        }
        out.push(0x70 | (seg_idx & 0x0F));
        push_uleb128(&mut out, addr - seg_vmaddr);
        out.push(0x90);
    }
    out.push(0x00);
    while out.len() % 8 != 0 {
        out.push(0x00);
    }
    out
}

#[derive(Default)]
struct TrieNode {
    value: Option<u64>,
    children: BTreeMap<String, usize>,
    offset: usize,
}

fn compact_trie(nodes: &mut Vec<TrieNode>, idx: usize) {
    let keys: Vec<String> = nodes[idx].children.keys().cloned().collect();
    let mut rebuilt = BTreeMap::new();
    for edge in keys {
        let mut cur_edge = edge.clone();
        let mut child = nodes[idx].children[&edge];
        while nodes[child].value.is_none() && nodes[child].children.len() == 1 {
            let (ne, gc) = nodes[child]
                .children
                .iter()
                .next()
                .map(|(k, v)| (k.clone(), *v))
                .unwrap();
            cur_edge.push_str(&ne);
            child = gc;
        }
        compact_trie(nodes, child);
        rebuilt.insert(cur_edge, child);
    }
    nodes[idx].children = rebuilt;
}

fn serialize_trie_node(nodes: &[TrieNode], idx: usize) -> Vec<u8> {
    let n = &nodes[idx];
    let mut term = Vec::new();
    if let Some(val) = n.value {
        let mut payload = Vec::new();
        push_uleb128(&mut payload, 0);
        push_uleb128(&mut payload, val);
        push_uleb128(&mut term, payload.len() as u64);
        term.extend_from_slice(&payload);
    } else {
        term.push(0);
    }
    term.push(n.children.len() as u8);
    for (edge_str, &child_idx) in &n.children {
        term.extend_from_slice(edge_str.as_bytes());
        term.push(0);
        push_uleb128(&mut term, nodes[child_idx].offset as u64);
    }
    term
}

fn encode_export_trie(exports: &BTreeMap<String, u64>) -> Vec<u8> {
    if exports.is_empty() {
        return vec![0u8; 8];
    }
    let mut nodes = vec![TrieNode::default()];
    for (sym, &addr) in exports {
        let mut cur = 0usize;
        for ch in sym.chars() {
            let key = ch.to_string();
            let next_idx = if let Some(&existing) = nodes[cur].children.get(&key) {
                existing
            } else {
                let ni = nodes.len();
                nodes.push(TrieNode::default());
                nodes[cur].children.insert(key, ni);
                ni
            };
            cur = next_idx;
        }
        nodes[cur].value = Some(addr);
    }
    compact_trie(&mut nodes, 0);

    let mut bfs_order = Vec::new();
    let mut q = VecDeque::new();
    q.push_back(0usize);
    while let Some(id) = q.pop_front() {
        bfs_order.push(id);
        for &child in nodes[id].children.values() {
            q.push_back(child);
        }
    }

    for _ in 0..16 {
        let mut cur_off = 0usize;
        let mut changed = false;
        for &id in &bfs_order {
            if nodes[id].offset != cur_off {
                nodes[id].offset = cur_off;
                changed = true;
            }
            cur_off += serialize_trie_node(&nodes, id).len();
        }
        if !changed {
            break;
        }
    }

    let mut blob = Vec::new();
    for &id in &bfs_order {
        blob.extend_from_slice(&serialize_trie_node(&nodes, id));
    }
    while blob.len() % 8 != 0 {
        blob.push(0);
    }
    blob
}

/// Emits a thin `arm64` stub `.dylib` at `out_path`.
/// Refuses to overwrite an existing file (`MachoError::InPlaceWriteForbidden`) to preserve
/// iOS XNU UBC vnode code-signature cache integrity.
pub fn emit_stub_dylib(
    out_path: &Path,
    install_name: &str,
    reexports: &[String],
    functions: &[String],
    data_symbols: &[String],
    string_constants: &[String],
    objc_classes: &[String],
    rpaths: &[String],
    platform: &str,
    objc_super_lib: &str,
    objc_super_class: &str,
) -> Result<(), MachoError> {
    if out_path.exists() {
        return Err(MachoError::InPlaceWriteForbidden {
            src: out_path.to_path_buf(),
            dst: out_path.to_path_buf(),
        });
    }
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| MachoError::Io(format!("create_dir_all {}: {e}", parent.display())))?;
        }
    }

    let funcs: Vec<String> = functions
        .iter()
        .filter(|s| !s.is_empty())
        .cloned()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    let data_syms: Vec<String> = data_symbols
        .iter()
        .filter(|s| !s.is_empty())
        .cloned()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    let str_syms: Vec<String> = string_constants
        .iter()
        .filter(|s| !s.is_empty())
        .cloned()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    let classes: Vec<String> = objc_classes
        .iter()
        .filter(|c| !c.is_empty() && !c.starts_with("_OBJC_METACLASS_$_") && !c.starts_with("_OBJC_EHTYPE_$_"))
        .map(|c| c.strip_prefix("_OBJC_CLASS_$_").unwrap_or(c).to_string())
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();

    let has_strings = !str_syms.is_empty();
    let has_objc = !classes.is_empty();
    let has_data = !data_syms.is_empty() || has_strings || has_objc;

    let mut dep_cmds: Vec<(u32, String)> = Vec::new();
    let mut seen_deps = HashSet::new();
    let mut add_dep = |cmd_type: u32, path_str: &str| -> usize {
        if let Some(idx) = dep_cmds.iter().position(|(_, p)| p == path_str) {
            return idx + 1;
        }
        seen_deps.insert(path_str.to_string());
        dep_cmds.push((cmd_type, path_str.to_string()));
        dep_cmds.len()
    };

    for rx in reexports {
        if !rx.is_empty() {
            add_dep(LC_REEXPORT_DYLIB, rx);
        }
    }
    add_dep(LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib");
    let mut cf_ord = 0usize;
    let mut libobjc_ord = 0usize;
    let mut super_ord = 0usize;
    if has_strings {
        cf_ord = add_dep(
            LC_LOAD_DYLIB,
            "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
        );
    }
    if has_objc {
        libobjc_ord = add_dep(LC_LOAD_DYLIB, "/usr/lib/libobjc.A.dylib");
        super_ord = add_dep(LC_LOAD_DYLIB, objc_super_lib);
    }

    let mut text_bytes = Vec::with_capacity(funcs.len() * 8);
    for _ in 0..funcs.len() {
        text_bytes.extend_from_slice(&[0x00, 0x00, 0x80, 0xD2, 0xC0, 0x03, 0x5F, 0xD6]);
    }

    let mut cstring_blob = Vec::new();
    let mut str_text_offs = Vec::new();
    for sym in &str_syms {
        let val = sym.strip_prefix('_').unwrap_or(sym);
        let off = cstring_blob.len();
        let raw = val.as_bytes();
        cstring_blob.extend_from_slice(raw);
        cstring_blob.push(0);
        str_text_offs.push((off, raw.len()));
    }

    let mut objc_names_blob = Vec::new();
    let mut objc_name_offs = Vec::new();
    for cls in &classes {
        let off = objc_names_blob.len();
        objc_names_blob.extend_from_slice(cls.as_bytes());
        objc_names_blob.push(0);
        objc_name_offs.push(off);
    }

    let n_text_sects = 1 + usize::from(!cstring_blob.is_empty()) + usize::from(!objc_names_blob.is_empty());
    let mut n_data_sects = 0usize;
    if has_data {
        if has_strings {
            n_data_sects += 1;
        }
        if has_objc {
            n_data_sects += 4;
        }
        if !data_syms.is_empty() || has_strings {
            n_data_sects += 1;
        }
    }

    let load_cmd_bytes_est = (72 + n_text_sects * 80)
        + if has_data { 72 + n_data_sects * 80 } else { 0 }
        + 72
        + pack_dylib_cmd(LC_ID_DYLIB, install_name, 2, 0x10000, 0x10000).len()
        + 48
        + 24
        + 80
        + 24
        + 24
        + dep_cmds
            .iter()
            .map(|(ct, dp)| pack_dylib_cmd(*ct, dp, 2, 0x10000, 0x10000).len())
            .sum::<usize>()
        + rpaths.iter().map(|rp| pack_rpath_cmd(rp).len()).sum::<usize>();

    let mut text_cursor = align(32 + load_cmd_bytes_est + 256, 16);
    let text_off = text_cursor;
    let mut text_sections = vec![SectionSpec {
        sectname: "__text".to_string(),
        addr: text_off as u64,
        size: text_bytes.len() as u64,
        offset: text_off as u64,
        align: 2,
        flags: 0x80000400,
    }];
    text_cursor += text_bytes.len();

    let cstring_off = text_cursor;
    if !cstring_blob.is_empty() {
        text_sections.push(SectionSpec {
            sectname: "__cstring".to_string(),
            addr: cstring_off as u64,
            size: cstring_blob.len() as u64,
            offset: cstring_off as u64,
            align: 0,
            flags: 0x00000002,
        });
        text_cursor += cstring_blob.len();
    }

    let objc_name_sec_off = text_cursor;
    if !objc_names_blob.is_empty() {
        text_sections.push(SectionSpec {
            sectname: "__objc_classname".to_string(),
            addr: objc_name_sec_off as u64,
            size: objc_names_blob.len() as u64,
            offset: objc_name_sec_off as u64,
            align: 0,
            flags: 0x00000002,
        });
        text_cursor += objc_names_blob.len();
    }

    let text_seg_size = align(text_cursor, PAGE_SIZE).max(PAGE_SIZE);
    let data_vmaddr = text_seg_size as u64;
    let data_fileoff = text_seg_size as u64;
    let mut data_sections = Vec::new();
    let mut data_buf: Vec<u8> = Vec::new();
    let mut rebase_addrs: Vec<u64> = Vec::new();
    let mut bind_entries: Vec<(u64, usize, String)> = Vec::new();
    let mut exports: BTreeMap<String, u64> = BTreeMap::new();
    let mut undef_syms: BTreeSet<String> = BTreeSet::new();

    for (idx, fn_name) in funcs.iter().enumerate() {
        exports.insert(fn_name.clone(), (text_off + idx * 8) as u64);
    }

    let data_seg_size = if has_data {
        fn append_sec(
            data_buf: &mut Vec<u8>,
            data_sections: &mut Vec<SectionSpec>,
            data_vmaddr: u64,
            data_fileoff: u64,
            sectname: &str,
            raw: &[u8],
            align_pow: u32,
            flags: u32,
        ) -> u64 {
            let off_in_seg = align(data_buf.len(), 1usize << align_pow);
            if off_in_seg > data_buf.len() {
                data_buf.resize(off_in_seg, 0);
            }
            let vm = data_vmaddr + off_in_seg as u64;
            let foff = data_fileoff + off_in_seg as u64;
            data_buf.extend_from_slice(raw);
            data_sections.push(SectionSpec {
                sectname: sectname.to_string(),
                addr: vm,
                size: raw.len() as u64,
                offset: foff,
                align: align_pow,
                flags,
            });
            vm
        }

        let mut cfstring_vms = Vec::new();
        if has_strings {
            let mut cf_raw = Vec::new();
            let mut rel_offs = Vec::new();
            for &(t_off, slen) in &str_text_offs {
                rel_offs.push(cf_raw.len() as u64);
                push_u64(&mut cf_raw, 0);
                push_u64(&mut cf_raw, 0x07C8);
                push_u64(&mut cf_raw, (cstring_off + t_off) as u64);
                push_u64(&mut cf_raw, slen as u64);
            }
            let cf_base = append_sec(&mut data_buf, &mut data_sections, data_vmaddr, data_fileoff, "__cfstring", &cf_raw, 3, 0x0);
            undef_syms.insert("___CFConstantStringClassReference".to_string());
            for eoff in rel_offs {
                let vm = cf_base + eoff;
                cfstring_vms.push(vm);
                bind_entries.push((vm, cf_ord, "___CFConstantStringClassReference".to_string()));
                rebase_addrs.push(vm + 16);
            }
        }

        if !data_syms.is_empty() || has_strings {
            let mut d_raw = Vec::new();
            let mut rels = Vec::new();
            for sym in &str_syms {
                let rel = d_raw.len();
                d_raw.resize(rel + 8, 0);
                rels.push((sym.clone(), rel, true));
            }
            for sym in &data_syms {
                let rel = d_raw.len();
                d_raw.resize(rel + 64, 0);
                rels.push((sym.clone(), rel, false));
            }
            let d_base = append_sec(&mut data_buf, &mut data_sections, data_vmaddr, data_fileoff, "__data", &d_raw, 3, 0x0);
            let mut str_idx = 0usize;
            for (sym, rel, is_str) in rels {
                let vm = d_base + rel as u64;
                exports.insert(sym, vm);
                if is_str {
                    let cf_vm = cfstring_vms[str_idx];
                    str_idx += 1;
                    let off = ((d_base - data_vmaddr) as usize) + rel;
                    data_buf[off..off + 8].copy_from_slice(&cf_vm.to_le_bytes());
                    rebase_addrs.push(vm);
                }
            }
        }

        if has_objc {
            let mut meta_ro_vms = Vec::new();
            let mut cls_ro_vms = Vec::new();
            let mut ro_raw = Vec::new();
            for i in 0..classes.len() {
                let name_vm = (objc_name_sec_off + objc_name_offs[i]) as u64;
                let mro_rel = ro_raw.len() as u64;
                push_u32(&mut ro_raw, 0x01);
                push_u32(&mut ro_raw, 40);
                push_u32(&mut ro_raw, 40);
                push_u32(&mut ro_raw, 0);
                push_u64(&mut ro_raw, 0);
                push_u64(&mut ro_raw, name_vm);
                for _ in 0..5 {
                    push_u64(&mut ro_raw, 0);
                }
                meta_ro_vms.push(mro_rel);

                let cro_rel = ro_raw.len() as u64;
                push_u32(&mut ro_raw, 0x00);
                push_u32(&mut ro_raw, 8);
                push_u32(&mut ro_raw, 8);
                push_u32(&mut ro_raw, 0);
                push_u64(&mut ro_raw, 0);
                push_u64(&mut ro_raw, name_vm);
                for _ in 0..5 {
                    push_u64(&mut ro_raw, 0);
                }
                cls_ro_vms.push(cro_rel);
            }
            let ro_base = append_sec(&mut data_buf, &mut data_sections, data_vmaddr, data_fileoff, "__objc_const", &ro_raw, 3, 0x0);
            for i in 0..classes.len() {
                meta_ro_vms[i] += ro_base;
                cls_ro_vms[i] += ro_base;
                rebase_addrs.push(meta_ro_vms[i] + 24);
                rebase_addrs.push(cls_ro_vms[i] + 24);
            }

            let mut objc_raw = Vec::new();
            let mut meta_rel_list = Vec::new();
            let mut cls_rel_list = Vec::new();
            for i in 0..classes.len() {
                let m_rel = objc_raw.len() as u64;
                for _ in 0..4 {
                    push_u64(&mut objc_raw, 0);
                }
                push_u64(&mut objc_raw, meta_ro_vms[i]);
                meta_rel_list.push(m_rel);

                let c_rel = objc_raw.len() as u64;
                for _ in 0..4 {
                    push_u64(&mut objc_raw, 0);
                }
                push_u64(&mut objc_raw, cls_ro_vms[i]);
                cls_rel_list.push(c_rel);
            }
            let od_base = append_sec(&mut data_buf, &mut data_sections, data_vmaddr, data_fileoff, "__objc_data", &objc_raw, 3, 0x0);
            let sup_cls_sym = format!("_OBJC_CLASS_$_{objc_super_class}");
            let sup_meta_sym = format!("_OBJC_METACLASS_$_{objc_super_class}");
            undef_syms.insert("_OBJC_METACLASS_$_NSObject".to_string());
            undef_syms.insert("__objc_empty_cache".to_string());
            undef_syms.insert(sup_cls_sym.clone());
            undef_syms.insert(sup_meta_sym.clone());

            let mut cls_vms = Vec::new();
            for (i, cls) in classes.iter().enumerate() {
                let m_vm = od_base + meta_rel_list[i];
                let c_vm = od_base + cls_rel_list[i];
                cls_vms.push(c_vm);
                let off = (c_vm - data_vmaddr) as usize;
                data_buf[off..off + 8].copy_from_slice(&m_vm.to_le_bytes());

                bind_entries.push((m_vm, libobjc_ord, "_OBJC_METACLASS_$_NSObject".to_string()));
                bind_entries.push((m_vm + 8, super_ord, sup_meta_sym.clone()));
                bind_entries.push((m_vm + 16, libobjc_ord, "__objc_empty_cache".to_string()));
                rebase_addrs.push(m_vm + 32);

                rebase_addrs.push(c_vm);
                bind_entries.push((c_vm + 8, super_ord, sup_cls_sym.clone()));
                bind_entries.push((c_vm + 16, libobjc_ord, "__objc_empty_cache".to_string()));
                rebase_addrs.push(c_vm + 32);

                exports.insert(format!("_OBJC_CLASS_$_{cls}"), c_vm);
                exports.insert(format!("_OBJC_METACLASS_$_{cls}"), m_vm);
            }

            let mut clist_raw = Vec::with_capacity(cls_vms.len() * 8);
            for &vm in &cls_vms {
                push_u64(&mut clist_raw, vm);
            }
            let clist_base = append_sec(&mut data_buf, &mut data_sections, data_vmaddr, data_fileoff, "__objc_classlist", &clist_raw, 3, 0x10000000);
            for i in 0..cls_vms.len() {
                rebase_addrs.push(clist_base + (i as u64) * 8);
            }

            let mut img_info = Vec::with_capacity(8);
            push_u32(&mut img_info, 0);
            push_u32(&mut img_info, 0x40);
            append_sec(&mut data_buf, &mut data_sections, data_vmaddr, data_fileoff, "__objc_imageinfo", &img_info, 2, 0x0);
        }

        align(data_buf.len(), PAGE_SIZE)
    } else {
        0
    };

    let linkedit_vmaddr = (text_seg_size + data_seg_size) as u64;
    let linkedit_fileoff = linkedit_vmaddr;
    let data_seg_idx = if has_data { 1u8 } else { 0u8 };
    let rebase_blob = encode_rebase_opcodes(data_seg_idx, &rebase_addrs, data_vmaddr);
    let bind_blob = encode_bind_opcodes(data_seg_idx, &bind_entries, data_vmaddr);
    let export_blob = encode_export_trie(&exports);

    let mut sec_num_by_name: HashMap<(&str, String), u8> = HashMap::new();
    let mut s_idx = 1u8;
    for s in &text_sections {
        sec_num_by_name.insert(("__TEXT", s.sectname.clone()), s_idx);
        s_idx += 1;
    }
    for s in &data_sections {
        sec_num_by_name.insert(("__DATA", s.sectname.clone()), s_idx);
        s_idx += 1;
    }
    let sym_sect_for_addr = |addr: u64| -> u8 {
        for s in &text_sections {
            if addr >= s.addr && addr < s.addr + s.size {
                return *sec_num_by_name.get(&("__TEXT", s.sectname.clone())).unwrap_or(&1);
            }
        }
        for s in &data_sections {
            if addr >= s.addr && addr < s.addr + s.size {
                return *sec_num_by_name.get(&("__DATA", s.sectname.clone())).unwrap_or(&1);
            }
        }
        1
    };

    let mut undef_ord: HashMap<String, usize> = HashMap::new();
    if has_strings {
        undef_ord.insert("___CFConstantStringClassReference".to_string(), cf_ord);
    }
    if has_objc {
        undef_ord.insert("_OBJC_METACLASS_$_NSObject".to_string(), libobjc_ord);
        undef_ord.insert("__objc_empty_cache".to_string(), libobjc_ord);
        undef_ord.insert(format!("_OBJC_CLASS_$_{objc_super_class}"), super_ord);
        undef_ord.insert(format!("_OBJC_METACLASS_$_{objc_super_class}"), super_ord);
    }

    let mut str_pool = vec![0u8];
    let mut symtab_entries = Vec::new();
    let ext_names: Vec<String> = exports.keys().cloned().collect();
    let undef_names: Vec<String> = undef_syms.iter().cloned().collect();

    for sym in &ext_names {
        let noff = str_pool.len() as u32;
        str_pool.extend_from_slice(sym.as_bytes());
        str_pool.push(0);
        let addr = exports[sym];
        let n_sect = sym_sect_for_addr(addr);
        push_u32(&mut symtab_entries, noff);
        symtab_entries.push(0x0F);
        symtab_entries.push(n_sect);
        symtab_entries.extend_from_slice(&0u16.to_le_bytes());
        push_u64(&mut symtab_entries, addr);
    }

    for sym in &undef_names {
        let noff = str_pool.len() as u32;
        str_pool.extend_from_slice(sym.as_bytes());
        str_pool.push(0);
        let ord_val = (*undef_ord.get(sym).unwrap_or(&0) & 0xFF) as u16;
        push_u32(&mut symtab_entries, noff);
        symtab_entries.push(0x01);
        symtab_entries.push(0);
        symtab_entries.extend_from_slice(&(ord_val << 8).to_le_bytes());
        push_u64(&mut symtab_entries, 0);
    }
    while str_pool.len() % 8 != 0 {
        str_pool.push(0);
    }

    let mut le_buf = Vec::new();
    let rebase_off = if rebase_blob.is_empty() { 0 } else { linkedit_fileoff as usize + le_buf.len() };
    le_buf.extend_from_slice(&rebase_blob);
    let bind_off = if bind_blob.is_empty() { 0 } else { linkedit_fileoff as usize + le_buf.len() };
    le_buf.extend_from_slice(&bind_blob);
    let export_off = if export_blob.is_empty() { 0 } else { linkedit_fileoff as usize + le_buf.len() };
    le_buf.extend_from_slice(&export_blob);
    while le_buf.len() % 8 != 0 {
        le_buf.push(0);
    }
    let symoff = linkedit_fileoff as usize + le_buf.len();
    le_buf.extend_from_slice(&symtab_entries);
    let stroff = linkedit_fileoff as usize + le_buf.len();
    le_buf.extend_from_slice(&str_pool);

    let linkedit_filesize = le_buf.len();
    let linkedit_vmsize = align(linkedit_filesize, PAGE_SIZE).max(PAGE_SIZE);

    let (plat_id, minos_v, sdk_v) = match platform {
        "iossimulator" => (7u32, pack_version(17, 0, 0), pack_version(18, 0, 0)),
        "ios" => (2u32, pack_version(17, 0, 0), pack_version(18, 0, 0)),
        _ => (1u32, pack_version(13, 0, 0), pack_version(15, 0, 0)),
    };

    let mut lc_list = Vec::new();
    lc_list.push(pack_segment_cmd(
        "__TEXT",
        0,
        text_seg_size as u64,
        0,
        text_seg_size as u64,
        5,
        5,
        0,
        &text_sections,
    ));
    if has_data {
        lc_list.push(pack_segment_cmd(
            "__DATA",
            data_vmaddr,
            data_seg_size as u64,
            data_fileoff,
            data_seg_size as u64,
            3,
            3,
            0,
            &data_sections,
        ));
    }
    lc_list.push(pack_segment_cmd(
        "__LINKEDIT",
        linkedit_vmaddr,
        linkedit_vmsize as u64,
        linkedit_fileoff,
        linkedit_filesize as u64,
        1,
        1,
        0,
        &[],
    ));
    lc_list.push(pack_dylib_cmd(LC_ID_DYLIB, install_name, 2, 0x10000, 0x10000));

    let mut dyld_info = Vec::with_capacity(48);
    for v in [
        LC_DYLD_INFO_ONLY,
        48,
        rebase_off as u32,
        rebase_blob.len() as u32,
        bind_off as u32,
        bind_blob.len() as u32,
        0,
        0,
        0,
        0,
        export_off as u32,
        export_blob.len() as u32,
    ] {
        push_u32(&mut dyld_info, v);
    }
    lc_list.push(dyld_info);

    let total_syms = (ext_names.len() + undef_names.len()) as u32;
    let mut symtab_c = Vec::with_capacity(24);
    for v in [LC_SYMTAB, 24, symoff as u32, total_syms, stroff as u32, str_pool.len() as u32] {
        push_u32(&mut symtab_c, v);
    }
    lc_list.push(symtab_c);

    let mut dysym_c = Vec::with_capacity(80);
    let mut dysym_vals = [0u32; 20];
    dysym_vals[0] = LC_DYSYMTAB;
    dysym_vals[1] = 80;
    dysym_vals[5] = ext_names.len() as u32;
    dysym_vals[6] = ext_names.len() as u32;
    dysym_vals[7] = undef_names.len() as u32;
    for v in dysym_vals {
        push_u32(&mut dysym_c, v);
    }
    lc_list.push(dysym_c);

    let mut uuid_c = Vec::with_capacity(24);
    push_u32(&mut uuid_c, LC_UUID);
    push_u32(&mut uuid_c, 24);
    uuid_c.extend_from_slice(Uuid::new_v4().as_bytes());
    lc_list.push(uuid_c);

    let mut bv_c = Vec::with_capacity(24);
    for v in [LC_BUILD_VERSION, 24, plat_id, minos_v, sdk_v, 0] {
        push_u32(&mut bv_c, v);
    }
    lc_list.push(bv_c);

    for (ct, dp) in &dep_cmds {
        lc_list.push(pack_dylib_cmd(*ct, dp, 2, 0x10000, 0x10000));
    }
    for rp in rpaths {
        lc_list.push(pack_rpath_cmd(rp));
    }

    let lc_blob: Vec<u8> = lc_list.iter().flat_map(|v| v.iter().copied()).collect();
    if 32 + lc_blob.len() > text_off {
        return Err(MachoError::InvalidFormat(format!(
            "load commands overflowed header padding: {} > {}",
            32 + lc_blob.len(),
            text_off
        )));
    }

    let mut flags = MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL;
    if reexports.is_empty() {
        flags |= MH_NO_REEXPORTED_DYLIBS;
    }

    let mut out_buf = vec![0u8; text_seg_size + data_seg_size + linkedit_filesize];
    let mut mh = Vec::with_capacity(32);
    for v in [
        MH_MAGIC_64,
        CPU_TYPE_ARM64,
        0,
        MH_DYLIB,
        lc_list.len() as u32,
        lc_blob.len() as u32,
        flags,
        0,
    ] {
        push_u32(&mut mh, v);
    }
    out_buf[0..32].copy_from_slice(&mh);
    out_buf[32..32 + lc_blob.len()].copy_from_slice(&lc_blob);
    if !text_bytes.is_empty() {
        out_buf[text_off..text_off + text_bytes.len()].copy_from_slice(&text_bytes);
    }
    if !cstring_blob.is_empty() {
        out_buf[cstring_off..cstring_off + cstring_blob.len()].copy_from_slice(&cstring_blob);
    }
    if !objc_names_blob.is_empty() {
        out_buf[objc_name_sec_off..objc_name_sec_off + objc_names_blob.len()]
            .copy_from_slice(&objc_names_blob);
    }
    if has_data && !data_buf.is_empty() {
        let df = data_fileoff as usize;
        out_buf[df..df + data_buf.len()].copy_from_slice(&data_buf);
    }
    let lf = linkedit_fileoff as usize;
    out_buf[lf..lf + linkedit_filesize].copy_from_slice(&le_buf);

    fs::write(out_path, &out_buf)
        .map_err(|e| MachoError::Io(format!("write {}: {e}", out_path.display())))
}
