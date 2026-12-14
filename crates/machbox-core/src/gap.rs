//! iOS SDK symbol index and base shim export lookup.

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::BufReader;
use std::path::Path;

#[derive(Debug, Default)]
pub struct IosSdkIndex {
    pub direct: HashMap<String, HashSet<String>>,
    pub reexports: HashMap<String, Vec<String>>,
    pub owners: HashMap<String, HashSet<String>>,
    pub names: HashSet<String>,
    tree_cache: HashMap<String, HashSet<String>>,
}

impl IosSdkIndex {
    pub fn load_xz(path: &Path) -> Result<Self, String> {
        let f = File::open(path)
            .map_err(|e| format!("Failed to open iOS SDK index {}: {e}", path.display()))?;
        let mut reader = BufReader::new(f);
        let mut out = Vec::new();
        lzma_rs::xz_decompress(&mut reader, &mut out)
            .map_err(|e| format!("Failed to decompress {}: {e}", path.display()))?;
        let text = String::from_utf8(out).map_err(|e| format!("Invalid UTF-8 in SDK index: {e}"))?;
        Ok(Self::from_text(&text))
    }

    pub fn from_text(text: &str) -> Self {
        let mut idx = Self::default();
        let mut cur_name: Option<String> = None;

        for raw_line in text.lines() {
            let line = raw_line.trim_end_matches('\r');
            if line.is_empty() {
                continue;
            }
            if let Some(rest) = line.strip_prefix("L\t") {
                let mut parts = rest.split('\t');
                if let Some(name) = parts.next() {
                    let lib = name.to_string();
                    idx.direct.entry(lib.clone()).or_default();
                    let rx_list = idx.reexports.entry(lib.clone()).or_default();
                    for r in parts {
                        if !r.is_empty() {
                            rx_list.push(r.to_string());
                        }
                    }
                    cur_name = Some(lib);
                }
            } else if let Some(ref cur) = cur_name {
                idx.direct
                    .entry(cur.clone())
                    .or_default()
                    .insert(line.to_string());
                idx.owners
                    .entry(line.to_string())
                    .or_default()
                    .insert(cur.clone());
            }
        }

        for k in idx.direct.keys() {
            idx.names.insert(k.clone());
        }
        for k in idx.reexports.keys() {
            idx.names.insert(k.clone());
        }
        idx
    }

    pub fn tree(&mut self, name: &str) -> HashSet<String> {
        if let Some(cached) = self.tree_cache.get(name) {
            return cached.clone();
        }
        let mut res = HashSet::new();
        let mut stack = vec![name.to_string()];
        while let Some(cur) = stack.pop() {
            if !res.insert(cur.clone()) {
                continue;
            }
            if let Some(reexps) = self.reexports.get(&cur) {
                for r in reexps {
                    stack.push(r.clone());
                }
            }
        }
        self.tree_cache.insert(name.to_string(), res.clone());
        res
    }

    pub fn provides(&mut self, install_name: &str, sym: &str) -> bool {
        let Some(owners) = self.owners.get(sym).cloned() else {
            return false;
        };
        let t = self.tree(install_name);
        !owners.is_disjoint(&t)
    }

    pub fn linkable_owner(&mut self, sym: &str) -> Option<String> {
        let owners = self.owners.get(sym).cloned()?;
        let cands: Vec<String> = self
            .names
            .iter()
            .filter(|n| is_public_sdk_install_name(n))
            .cloned()
            .collect();
        let mut best: Option<String> = None;
        for cand in cands {
            let t = self.tree(&cand);
            if !owners.is_disjoint(&t)
                && best.as_ref().map(|b| cand.len() < b.len()).unwrap_or(true)
            {
                best = Some(cand);
            }
        }
        best
    }
}

fn is_public_sdk_install_name(n: &str) -> bool {
    if n.contains(".framework/")
        && !n.contains("/PrivateFrameworks/")
        && !n.contains("/SubFrameworks/")
    {
        return true;
    }
    if let Some(rest) = n.strip_prefix("/usr/lib/") {
        let rest = rest.strip_prefix("swift/").unwrap_or(rest);
        return !rest.contains('/') && rest.ends_with(".dylib");
    }
    false
}

pub fn load_base_shims_json(path: &Path) -> Result<HashMap<String, HashSet<String>>, String> {
    let raw = std::fs::read_to_string(path)
        .map_err(|e| format!("Failed to read base_shims.json {}: {e}", path.display()))?;
    let val: serde_json::Value =
        serde_json::from_str(&raw).map_err(|e| format!("Invalid base_shims.json: {e}"))?;
    let mut out = HashMap::new();
    if let Some(shims) = val.get("shims").and_then(|v| v.as_object()) {
        for (k, arr) in shims {
            let mut syms = HashSet::new();
            if let Some(items) = arr.as_array() {
                for item in items {
                    if let Some(s) = item.as_str() {
                        syms.insert(s.to_string());
                    }
                }
            }
            out.insert(k.clone(), syms);
        }
    }
    Ok(out)
}
