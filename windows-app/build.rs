use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=assets/Stage.manifest");
    println!("cargo:rerun-if-changed=assets/Stage.rc");
    println!("cargo:rerun-if-changed=assets/Stage.ico");

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if target_os != "windows" {
        return;
    }

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR not set"));
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR not set"));
    let rc_path = manifest_dir.join("assets").join("Stage.rc");
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();

    if target_env == "gnu" {
        let obj_path = out_dir.join("stage_res.o");
        let windres_candidates = ["x86_64-w64-mingw32-windres", "windres"];
        for tool in windres_candidates {
            if let Ok(status) = Command::new(tool)
                .arg("-I")
                .arg(manifest_dir.join("assets"))
                .arg(&rc_path)
                .arg("-O")
                .arg("coff")
                .arg("-o")
                .arg(&obj_path)
                .status()
            {
                if status.success() {
                    println!("cargo:rustc-link-arg={}", obj_path.display());
                    return;
                }
            }
        }
        println!("cargo:warning=windres not found; building Stage.exe without embedded Win32 resource manifest");
    } else if target_env == "msvc" {
        let res_path = out_dir.join("stage_res.res");
        if let Ok(status) = Command::new("rc.exe")
            .arg("/nologo")
            .arg("/fo")
            .arg(&res_path)
            .arg(&rc_path)
            .status()
        {
            if status.success() {
                println!("cargo:rustc-link-arg={}", res_path.display());
                return;
            }
        }
        println!("cargo:warning=rc.exe not found; building Stage.exe without embedded Win32 resource manifest");
    }
}
