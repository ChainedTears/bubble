fn main() {
    let mut build = cc::Build::new();
    build.file("native/capture.c").file("native/media.c").flag("-std=gnu11").warnings(true).flag("-Wno-unused-parameter").flag("-Wno-missing-field-initializers");
    // Emits link flags after the static library, which is the order the linker needs.
    let mut libs = vec!["libpipewire-0.3", "libavcodec", "libavfilter", "libavutil", "libdrm", "opus"];
    if std::env::var_os("CARGO_FEATURE_APP").is_some() { build.file("native/view.c"); libs.push("libswscale"); }
    let mut found = Vec::new();
    for lib in libs {
        let l = pkg_config::Config::new().cargo_metadata(false).probe(lib).unwrap();
        build.includes(&l.include_paths);
        found.extend(l.libs);
    }
    build.compile("bubble_capture");
    for lib in found {
        println!("cargo:rustc-link-lib={lib}");
    }
    println!("cargo:rerun-if-changed=native");
}
