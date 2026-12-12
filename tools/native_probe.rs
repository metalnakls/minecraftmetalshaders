//! Load only a locally built test library. Run once per process, as the real host does.
extern crate horizon_mod_host as _;
use horizon_native_metal_bloom as api;
use mod_api::__private::{RuleSchema, install_parts, native::NativeMod};
use std::ffi::{CStr, CString, c_char, c_void};

unsafe extern "C" {
    fn dlopen(name: *const c_char, flags: i32) -> *mut c_void;
    fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
    fn dlerror() -> *const c_char;
}

fn main() {
    let path = CString::new(std::env::args().nth(1).unwrap()).unwrap();
    assert!(api::provider().is_none());
    // Same process lifetime as the native host. No unloading registered callbacks.
    let native = unsafe {
        let handle = dlopen(path.as_ptr(), 2 | 4);
        assert!(!handle.is_null(), "{:?}", CStr::from_ptr(dlerror()));
        let get = |name: &CStr| {
            let ptr = dlsym(handle, name.as_ptr());
            assert!(!ptr.is_null(), "missing {name:?}");
            ptr
        };
        let build: unsafe extern "C" fn() -> *const c_char =
            std::mem::transmute(get(c"horizon_native_build"));
        assert_eq!(CStr::from_ptr(build()).to_str().unwrap(), std::env::args().nth(2).unwrap());
        let entry: unsafe fn() -> &'static NativeMod =
            std::mem::transmute(get(c"horizon_native_mod_v1"));
        entry()
    };
    assert_eq!(native.built.len(), 1);
    assert_eq!(native.built[0].id, "metal_shaders");
    assert!((native.slots)().is_empty() && (native.installs)().is_empty());
    let mods = (native.entries)();
    install_parts(&mods, &RuleSchema {
        category: &|_| false, position: &|_| None, rule_count: 0,
    }, |_| false).unwrap();
    let provider = api::provider().expect("native registration missing");
    let files = provider.pack.iter().map(|(name, text)| (name.to_string(), text.as_bytes().to_vec())).collect();
    let pack = horizon_shader_api::Pack::from_files(files).unwrap();
    horizon_shader_api::check(&pack).unwrap();
    let p = api::Properties::load_file(&b"mcopt.shade.water.color=clear\n"[..]).unwrap();
    let (options, pages) = (provider.options)(&p);
    assert!((provider.profile)(&p).clear_water);
    assert!(options.iter().any(|o| o.id == "mcopt.shade.water.color"));
    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter = pollster::block_on(instance.request_adapter(&Default::default())).unwrap();
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let bloom = (provider.bloom)(&device, 0.0).unwrap();
    let _clouds = (provider.clouds)(&device).unwrap();
    let mut encoder = device.create_command_encoder(&Default::default());
    let (lut, buffer) = bloom.render_sky_lut(
        &device, &mut encoder, &api::SceneSky::new(0.0, 0.0, 0.0),
        api::ToneLook::epic(0.0, 0.0, 1.0, 0.0, 100, 1.0, 1.0)
    ).unwrap();
    queue.submit([encoder.finish(), buffer]);
    device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
    assert_eq!((lut.width(), lut.height()), (128, 80));
    println!("{} settings, {} pages, registered {}", options.len(), pages.len(), pack.manifest.id);
}
