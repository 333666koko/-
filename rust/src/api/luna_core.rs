#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

/// Returns the active Luna Rust core runtime banner.
#[flutter_rust_bridge::frb(sync)]
pub fn engine_status() -> String {
    "luna-rust-core 0.1.0 (ready);cap=pocket-role-atomic-v1".to_string()
}

#[cfg(test)]
#[test]
fn engine_status_is_non_empty() {
    let status = engine_status();
    let mut parts = status.split(';');
    assert_eq!(parts.next(), Some("luna-rust-core 0.1.0 (ready)"));
    assert_eq!(parts.next(), Some("cap=pocket-role-atomic-v1"));
}

/// Registers a cancellable request before crossing the Flutter/Rust async bridge.
#[flutter_rust_bridge::frb(sync)]
pub fn start_luna_request() -> u32 {
    crate::request_tasks::start()
}

/// Identifies the current request registry across Android process restarts.
#[flutter_rust_bridge::frb(sync)]
pub fn luna_request_process_id() -> String {
    crate::request_tasks::process_id().to_owned()
}

/// Interrupts the request or releases its slot after completion.
#[flutter_rust_bridge::frb(sync)]
pub fn cancel_luna_request(id: u32) {
    crate::request_tasks::cancel(id);
}
