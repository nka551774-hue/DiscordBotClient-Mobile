//! Minimal C ABI over `davey` (Discord DAVE end-to-end encryption) for Dart FFI.
//!
//! Conventions: functions return >= 0 on success and < 0 on error. Output
//! byte buffers are heap-allocated by Rust and must be released with
//! [`dave_buf_free`]. No panic ever crosses the FFI boundary.

use std::num::NonZeroU16;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::slice;

use davey::{DaveSession, ProposalsOperationType};

const ERR_NULL: i32 = -1;
const ERR_FAILED: i32 = -2;
const ERR_PANIC: i32 = -99;

fn guard(f: impl FnOnce() -> i32) -> i32 {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(ERR_PANIC)
}

unsafe fn bytes<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if ptr.is_null() || len == 0 {
        &[]
    } else {
        slice::from_raw_parts(ptr, len)
    }
}

unsafe fn ids<'a>(ptr: *const u64, len: usize) -> Option<&'a [u64]> {
    if ptr.is_null() {
        None
    } else {
        Some(slice::from_raw_parts(ptr, len))
    }
}

/// Hands `v` to the caller through `out_ptr`/`out_len`.
unsafe fn give(v: Vec<u8>, out_ptr: *mut *mut u8, out_len: *mut usize) {
    let boxed = v.into_boxed_slice();
    *out_len = boxed.len();
    *out_ptr = Box::into_raw(boxed) as *mut u8;
}

/// Frees a buffer returned by any `dave_*` function.
#[no_mangle]
pub unsafe extern "C" fn dave_buf_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)));
    }
}

/// Highest DAVE protocol version this library speaks.
#[no_mangle]
pub extern "C" fn dave_max_protocol_version() -> u16 {
    davey::DAVE_PROTOCOL_VERSION
}

/// New session, or null on failure (e.g. protocol version 0).
#[no_mangle]
pub extern "C" fn dave_session_new(version: u16, user_id: u64, channel_id: u64) -> *mut DaveSession {
    catch_unwind(|| {
        NonZeroU16::new(version)
            .and_then(|v| DaveSession::new(v, user_id, channel_id, None).ok())
            .map(|s| Box::into_raw(Box::new(s)))
            .unwrap_or(std::ptr::null_mut())
    })
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn dave_session_free(s: *mut DaveSession) {
    if !s.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| drop(Box::from_raw(s))));
    }
}

#[no_mangle]
pub unsafe extern "C" fn dave_session_reinit(
    s: *mut DaveSession,
    version: u16,
    user_id: u64,
    channel_id: u64,
) -> i32 {
    guard(|| {
        let (Some(s), Some(v)) = (s.as_mut(), NonZeroU16::new(version)) else {
            return ERR_NULL;
        };
        match s.reinit(v, user_id, channel_id, None) {
            Ok(()) => 0,
            Err(_) => ERR_FAILED,
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn dave_session_reset(s: *mut DaveSession) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        match s.reset() {
            Ok(()) => 0,
            Err(_) => ERR_FAILED,
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn dave_protocol_version(s: *const DaveSession) -> u16 {
    s.as_ref().map(|s| s.protocol_version().get()).unwrap_or(0)
}

/// 1 when outgoing frames can be encrypted, else 0.
#[no_mangle]
pub unsafe extern "C" fn dave_can_encrypt(s: *const DaveSession) -> i32 {
    s.as_ref().map(|s| s.can_encrypt() as i32).unwrap_or(0)
}

/// Opcode 25 payload.
#[no_mangle]
pub unsafe extern "C" fn dave_set_external_sender(s: *mut DaveSession, ptr: *const u8, len: usize) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        match s.set_external_sender(bytes(ptr, len)) {
            Ok(()) => 0,
            Err(_) => ERR_FAILED,
        }
    })
}

/// Fresh key package for opcode 26.
#[no_mangle]
pub unsafe extern "C" fn dave_create_key_package(
    s: *mut DaveSession,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        match s.create_key_package() {
            Ok(kp) => {
                give(kp, out_ptr, out_len);
                0
            }
            Err(_) => ERR_FAILED,
        }
    })
}

/// Opcode 27. Returns 1 and writes the opcode 28 payload (commit followed by
/// the optional welcome) when a commit must be sent, 0 when there is none.
#[no_mangle]
pub unsafe extern "C" fn dave_process_proposals(
    s: *mut DaveSession,
    op_type: u8,
    ptr: *const u8,
    len: usize,
    ids_ptr: *const u64,
    ids_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        let op = if op_type == 0 {
            ProposalsOperationType::APPEND
        } else {
            ProposalsOperationType::REVOKE
        };
        match s.process_proposals(op, bytes(ptr, len), ids(ids_ptr, ids_len)) {
            Ok(Some(cw)) => {
                let mut payload = cw.commit;
                if let Some(w) = cw.welcome {
                    payload.extend_from_slice(&w);
                }
                give(payload, out_ptr, out_len);
                1
            }
            Ok(None) => 0,
            Err(_) => ERR_FAILED,
        }
    })
}

/// Opcode 29 commit. 1 = prepare the transition, 0 = ignored, < 0 = invalid.
#[no_mangle]
pub unsafe extern "C" fn dave_process_commit(s: *mut DaveSession, ptr: *const u8, len: usize) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        match s.process_commit(bytes(ptr, len)) {
            Ok(prepare) => prepare as i32,
            Err(_) => ERR_FAILED,
        }
    })
}

/// Opcode 30 welcome. 0 = joined, < 0 = invalid.
#[no_mangle]
pub unsafe extern "C" fn dave_process_welcome(
    s: *mut DaveSession,
    ptr: *const u8,
    len: usize,
    ids_ptr: *const u64,
    ids_len: usize,
) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        match s.process_welcome(bytes(ptr, len), ids(ids_ptr, ids_len)) {
            Ok(()) => 0,
            Err(_) => ERR_FAILED,
        }
    })
}

/// Opcode 21 (and after a commit/welcome). Transition 0 applies immediately.
#[no_mangle]
pub unsafe extern "C" fn dave_prepare_transition(s: *mut DaveSession, transition_id: u16, version: u16) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        match s.prepare_transition(transition_id, version) {
            Ok(()) => 0,
            Err(_) => ERR_FAILED,
        }
    })
}

/// Opcode 22. 1 = executed, 0 = nothing prepared for this id.
#[no_mangle]
pub unsafe extern "C" fn dave_execute_transition(s: *mut DaveSession, transition_id: u16) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        match s.execute_transition(transition_id) {
            Ok(done) => done as i32,
            Err(_) => ERR_FAILED,
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn dave_set_passthrough_mode(s: *mut DaveSession, enabled: i32, expiry_secs: u32) {
    if let Some(s) = s.as_mut() {
        let _ = catch_unwind(AssertUnwindSafe(|| {
            s.set_passthrough_mode(enabled != 0, Some(expiry_secs))
        }));
    }
}

/// E2EE-encrypts one Opus frame (silence frames pass through unchanged).
#[no_mangle]
pub unsafe extern "C" fn dave_encrypt_opus(
    s: *mut DaveSession,
    ptr: *const u8,
    len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    guard(|| {
        let Some(s) = s.as_mut() else { return ERR_NULL };
        match s.encrypt_opus(bytes(ptr, len)) {
            Ok(frame) => {
                give(frame.into_owned(), out_ptr, out_len);
                0
            }
            Err(_) => ERR_FAILED,
        }
    })
}
