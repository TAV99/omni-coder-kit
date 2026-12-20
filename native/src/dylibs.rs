//! Read rules for the dynamic libraries a sandboxed test runtime loads. A Homebrew Node loads
//! `@rpath/libnode.dylib` and other kegs. Under `(deny default)` dyld cannot read them unless
//! the profile names each one.
use anyhow::{Context, Result, ensure};
use std::{
    collections::HashSet,
    fs::File,
    os::unix::fs::FileExt,
    path::{Path, PathBuf},
};

const LC_LOAD_DYLIB: u32 = 0xc;
const LC_LAZY_LOAD_DYLIB: u32 = 0x20;
const LC_LOAD_WEAK_DYLIB: u32 = 0x8000_0018;
const LC_RPATH: u32 = 0x8000_001c;
const LC_REEXPORT_DYLIB: u32 = 0x8000_001f;
const LC_LOAD_UPWARD_DYLIB: u32 = 0x8000_0023;
const CPU: u32 = if cfg!(target_arch = "aarch64") {
    0x0100_000c
} else {
    0x0100_0007
};
const MAX_IMAGES: usize = 128;

fn word(bytes: &[u8], at: usize, big: bool) -> u32 {
    let b: [u8; 4] = bytes[at..at + 4].try_into().expect("four bytes");
    if big {
        u32::from_be_bytes(b)
    } else {
        u32::from_le_bytes(b)
    }
}

/// Dylib and rpath load commands of the slice this Mac runs. Only 64-bit images are supported.
fn commands(path: &Path) -> Result<Vec<(u32, String)>> {
    let file = File::open(path)?;
    let mut head = [0u8; 8];
    file.read_exact_at(&mut head, 0)?;
    let mut base = 0u64;
    let magic = word(&head, 0, true);
    if magic == 0xcafe_babe || magic == 0xcafe_babf {
        let wide = magic == 0xcafe_babf;
        let size = if wide { 32 } else { 20 };
        let mut slice = None;
        for i in 0..word(&head, 4, true).min(32) as u64 {
            let mut arch = vec![0u8; size];
            file.read_exact_at(&mut arch, 8 + i * size as u64)?;
            if word(&arch, 0, true) == CPU {
                slice = Some(if wide {
                    u64::from_be_bytes(arch[8..16].try_into()?)
                } else {
                    u64::from(word(&arch, 8, true))
                });
                break;
            }
        }
        base = slice.context("No Mach-O slice for this Mac")?;
    }
    let mut header = [0u8; 32];
    file.read_exact_at(&mut header, base)?;
    ensure!(
        word(&header, 0, false) == 0xfeed_facf,
        "Unsupported Mach-O image"
    );
    let count = word(&header, 16, false);
    let size = word(&header, 20, false) as usize;
    ensure!(
        count <= 4096 && size <= 1 << 20,
        "Mach-O load commands too large"
    );
    let mut table = vec![0u8; size];
    file.read_exact_at(&mut table, base + 32)?;
    let mut out = Vec::new();
    let mut at = 0;
    for _ in 0..count {
        ensure!(at + 8 <= size, "Truncated Mach-O load command");
        let (cmd, len) = (
            word(&table, at, false),
            word(&table, at + 4, false) as usize,
        );
        ensure!(len >= 8 && at + len <= size, "Invalid Mach-O load command");
        let body = &table[at..at + len];
        if matches!(
            cmd,
            LC_LOAD_DYLIB
                | LC_LAZY_LOAD_DYLIB
                | LC_LOAD_WEAK_DYLIB
                | LC_RPATH
                | LC_REEXPORT_DYLIB
                | LC_LOAD_UPWARD_DYLIB
        ) {
            ensure!(len >= 12, "Invalid Mach-O path command");
            let name = &body[(word(body, 8, false) as usize).min(len)..];
            let end = name.iter().position(|b| *b == 0).unwrap_or(name.len());
            out.push((cmd, String::from_utf8(name[..end].to_vec())?));
        }
        at += len;
    }
    Ok(out)
}

fn expand(name: &str, loader: &Path, main: &Path) -> Option<PathBuf> {
    let (dir, rest) = if let Some(rest) = name.strip_prefix("@loader_path") {
        (loader, rest)
    } else if let Some(rest) = name.strip_prefix("@executable_path") {
        (main, rest)
    } else {
        return Path::new(name).is_absolute().then(|| name.into());
    };
    Some(dir.join(rest.trim_start_matches('/')))
}

// dyld serves these from the shared cache, which the profiles already allow.
fn system(path: &Path) -> bool {
    path.starts_with("/System/") || path.starts_with("/usr/lib/")
}

/// Non-system libraries `exe` loads, as the paths dyld opens and their canonical targets.
pub(crate) fn libraries(exe: &Path) -> Result<Vec<PathBuf>> {
    let exe = exe.canonicalize()?;
    let main = exe
        .parent()
        .context("Runtime has no directory")?
        .to_path_buf();
    let mut out: Vec<PathBuf> = Vec::new();
    let mut visited = HashSet::from([exe.clone()]);
    let mut pending = vec![(exe, Vec::<PathBuf>::new())];
    while let Some((image, inherited)) = pending.pop() {
        let loader = image.parent().context("Library has no directory")?;
        let commands = commands(&image)?;
        // dyld searches an image's own rpaths, then those of the images that loaded it.
        let mut rpaths: Vec<PathBuf> = commands
            .iter()
            .filter(|(cmd, _)| *cmd == LC_RPATH)
            .filter_map(|(_, path)| expand(path, loader, &main))
            .collect();
        rpaths.extend(inherited);
        for (_, name) in commands.iter().filter(|(cmd, _)| *cmd != LC_RPATH) {
            let found = match name.strip_prefix("@rpath/") {
                Some(rest) => rpaths.iter().map(|r| r.join(rest)).find(|p| p.is_file()),
                None => expand(name, loader, &main).filter(|p| p.is_file()),
            };
            let Some(opened) = found.filter(|p| !system(p)) else {
                continue;
            };
            let real = opened.canonicalize()?;
            // A sandbox literal never matches a path with `..`, so keep only clean spellings.
            let clean = !opened
                .components()
                .any(|c| c == std::path::Component::ParentDir);
            for path in [clean.then_some(opened), Some(real.clone())]
                .into_iter()
                .flatten()
            {
                if !out.contains(&path) {
                    out.push(path);
                }
            }
            if visited.insert(real.clone()) {
                ensure!(
                    visited.len() <= MAX_IMAGES,
                    "Runtime loads too many libraries"
                );
                pending.push((real, rpaths.clone()));
            }
        }
    }
    Ok(out)
}

/// Node reads OpenSSL's default `openssl.cnf` at startup. A Homebrew build looks under
/// `/opt/homebrew/etc`, which the sandboxes deny, and an unreadable file is fatal. Both profiles
/// allow `/dev/null`, an empty configuration every Node version accepts.
pub(crate) const OPENSSL_CONF: (&str, &str) = ("OPENSSL_CONF", "/dev/null");

/// A profile suffix allowing reads of every library in [`libraries`], plus its `-D` parameters.
pub(crate) fn sandbox_reads(exe: &Path) -> Result<(String, Vec<(String, PathBuf)>)> {
    let mut rule = String::new();
    let mut params = Vec::new();
    for (i, path) in libraries(exe)?.into_iter().enumerate() {
        let key = format!("LIB{i}");
        rule.push_str(&format!(" (literal (param \"{key}\"))"));
        params.push((key, path));
    }
    if params.is_empty() {
        return Ok((String::new(), params));
    }
    Ok((format!("\n(allow file-read*{rule})\n"), params))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, process::Command};

    fn clang(args: &[&str], dir: &Path) {
        let out = Command::new("/usr/bin/xcrun")
            .arg("clang")
            .args(args)
            .current_dir(dir)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    /// prefix/bin/tool → @rpath/libdep.dylib (prefix/lib) → @loader_path/../inner/libinner.dylib,
    /// the layout of a Homebrew keg whose library pulls in a second keg.
    fn fixture() -> (tempfile::TempDir, PathBuf, PathBuf, PathBuf) {
        let dir = crate::private_scratch().unwrap();
        let root = dir.path().canonicalize().unwrap();
        for d in ["src", "bin", "lib", "inner"] {
            fs::create_dir(root.join(d)).unwrap();
        }
        let src = root.join("src");
        fs::write(src.join("inner.c"), "int inner(void){return 2;}").unwrap();
        fs::write(
            src.join("dep.c"),
            "int inner(void); int dep(void){return inner()+1;}",
        )
        .unwrap();
        fs::write(
            src.join("tool.c"),
            "#include <stdio.h>\nint dep(void); int main(void){printf(\"ok %d\\n\",dep());return 0;}",
        )
        .unwrap();
        let inner = root.join("inner/libinner.dylib");
        let dep = root.join("lib/libdep.dylib");
        let tool = root.join("bin/tool");
        clang(
            &[
                "-dynamiclib",
                "inner.c",
                "-o",
                inner.to_str().unwrap(),
                "-install_name",
                "@loader_path/../inner/libinner.dylib",
            ],
            &src,
        );
        clang(
            &[
                "-dynamiclib",
                "dep.c",
                "-o",
                dep.to_str().unwrap(),
                "-install_name",
                "@rpath/libdep.dylib",
                inner.to_str().unwrap(),
            ],
            &src,
        );
        clang(
            &[
                "tool.c",
                "-o",
                tool.to_str().unwrap(),
                dep.to_str().unwrap(),
                "-Wl,-rpath,@loader_path/../lib",
            ],
            &src,
        );
        (dir, tool, dep, inner)
    }

    #[test]
    fn node_starts_when_the_default_openssl_config_is_unreadable() {
        let node = crate::workspace::executable(false).unwrap();
        let dir = crate::private_scratch().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let (work, outside) = (root.join("work"), root.join("etc"));
        fs::create_dir(&work).unwrap();
        fs::create_dir(&outside).unwrap();
        let denied = outside.join("openssl.cnf");
        fs::write(&denied, "nodejs_conf = node_init\n[node_init]\n").unwrap();
        let (rule, params) = sandbox_reads(&node).unwrap();
        let run = |conf: &Path| {
            let mut cmd = Command::new("/usr/bin/sandbox-exec");
            cmd.env_clear()
                .env("OPENSSL_CONF", conf)
                .arg("-D")
                .arg(format!("WORK={}", work.display()))
                .arg("-D")
                .arg(format!("EXE={}", node.display()));
            for (key, path) in &params {
                cmd.arg("-D").arg(format!("{key}={}", path.display()));
            }
            cmd.args(["-p", &format!("{}{rule}", include_str!("test.sb"))])
                .arg(&node)
                .args(["-e", "process.stdout.write('ok')"])
                .current_dir(&work)
                .output()
                .unwrap()
        };
        let refused = run(&denied);
        assert!(!refused.status.success());
        assert!(String::from_utf8_lossy(&refused.stderr).contains("OpenSSL configuration error"));
        let out = run(Path::new(OPENSSL_CONF.1));
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(out.stdout, b"ok");
    }

    #[test]
    fn closure_follows_rpath_and_loader_path_and_skips_the_system() {
        let (_dir, tool, dep, inner) = fixture();
        let libs = libraries(&tool).unwrap();
        assert!(libs.contains(&dep) && libs.contains(&inner), "{libs:?}");
        assert!(
            libs.iter()
                .all(|p| !p.starts_with("/usr/lib") && !p.starts_with("/System"))
        );
    }

    #[test]
    fn a_runtime_with_private_libraries_starts_under_both_sandboxes() {
        let (_dir, tool, _, _) = fixture();
        let src = tool.parent().unwrap().parent().unwrap().join("src");
        let (rule, params) = sandbox_reads(&tool).unwrap();
        let profiles = [
            (include_str!("test.sb"), ["WORK", "EXE", "ROOT", "OUT"]),
            (
                include_str!("typescript.sb"),
                ["ROOT", "NODE", "TOOLS", "OUT"],
            ),
        ];
        for (profile, keys) in profiles {
            let mut cmd = Command::new("/usr/bin/sandbox-exec");
            cmd.env_clear();
            for key in keys {
                let value = if matches!(key, "EXE" | "NODE") {
                    &tool
                } else {
                    &src
                };
                cmd.arg("-D").arg(format!("{key}={}", value.display()));
            }
            for (key, path) in &params {
                cmd.arg("-D").arg(format!("{key}={}", path.display()));
            }
            let out = cmd
                .args(["-p", &format!("{profile}{rule}")])
                .arg(&tool)
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{}",
                String::from_utf8_lossy(&out.stderr)
            );
            assert_eq!(String::from_utf8_lossy(&out.stdout), "ok 3\n");
        }
    }
}
