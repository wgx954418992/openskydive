fn main() {
    #[cfg(target_os = "macos")]
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=macos");
        let mut build = cc::Build::new();
        build
            .file("macos/Driver.m")
            .file("macos/Pointer.m")
            .flag("-fobjc-arc")
            .flag("-fblocks")
            .flag("-mmacosx-version-min=14.0");
        if std::env::var_os("CARGO_FEATURE_LAB").is_some() {
            build.define("MYB_LAB", None).file("macos/Lab.m");
        }
        build.compile("myb_desktop");
        for framework in [
            "AppKit",
            "QuartzCore",
            "CoreGraphics",
            "ApplicationServices",
            "ScreenCaptureKit",
            "ImageIO",
            "Carbon",
        ] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
}
