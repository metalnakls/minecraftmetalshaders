extern crate horizon_mod_host as _;
use mod_api::__private::native::{BuiltMod, NativeMod};
use mod_api::{Hooks, Registrar, RegistrationContext};

#[derive(Default)]
struct MetalShaders;

#[mod_api::horizon_mod]
impl Hooks for MetalShaders {
    fn register(&self, _registrar: &mut dyn Registrar, _cx: &RegistrationContext) {
        assert!(crate::api::register(&crate::PROVIDER), "duplicate Metal provider");
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_native_build() -> *const std::ffi::c_char {
    concat!(env!("NATIVE_ID"), "\0").as_ptr().cast()
}

#[unsafe(no_mangle)]
pub fn horizon_native_mod_v1() -> &'static NativeMod {
    static MOD: std::sync::OnceLock<NativeMod> = std::sync::OnceLock::new();
    MOD.get_or_init(|| NativeMod::new(
        || vec![mod_api::ModEntry::new("metal_shaders", hooks())],
        Vec::new,
        &[BuiltMod {
            id: "metal_shaders",
            version: env!("CARGO_PKG_VERSION"),
            side: mod_api::Side::Client,
        }],
        Vec::new,
    ))
}
