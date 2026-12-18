//! Native bridge shared by the Swift and C# TLS transports. SPAKE2 authenticates
//! the PIN, and role-specific HMACs bind that authentication to the TLS certificate.

use curve25519_dalek::{edwards::CompressedEdwardsY, traits::IsIdentity};
use hmac::{Hmac, Mac};
use sha2::Sha256;
use spake2::{Ed25519Group, Identity, Password, Spake2};
use std::{ptr, slice};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

type Session = Spake2<Ed25519Group>;
const MESSAGE_LENGTH: usize = 33;
const PROOF_LENGTH: usize = 32;
const FINGERPRINT_LENGTH: usize = 64;

#[no_mangle]
pub unsafe extern "C" fn archive_pair_start(
    server: u8,
    pin: *const u8,
    message: *mut u8,
) -> *mut Session {
    let pin = slice::from_raw_parts(pin, 6);
    if !pin.iter().all(u8::is_ascii_digit) {
        return ptr::null_mut();
    }
    let password = Password::new(pin);
    let client_id = Identity::new(b"MediaArchive/remote-pairing/v2/client");
    let server_id = Identity::new(b"MediaArchive/remote-pairing/v2/server");
    let (session, outbound) = if server == 1 {
        Session::start_b(&password, &client_id, &server_id)
    } else {
        Session::start_a(&password, &client_id, &server_id)
    };
    if outbound.len() != MESSAGE_LENGTH {
        return ptr::null_mut();
    }
    slice::from_raw_parts_mut(message, MESSAGE_LENGTH).copy_from_slice(&outbound);
    Box::into_raw(Box::new(session))
}

// Consumes session, regardless of success. The output holds the client proof
// followed by the server proof. The fingerprint is the TLS certificate SHA-256
// in lower-case ASCII hex as observed at this endpoint.
#[no_mangle]
pub unsafe extern "C" fn archive_pair_finish(
    session: *mut Session,
    message: *const u8,
    fingerprint: *const u8,
    proofs: *mut u8,
) -> u8 {
    let session = *Box::from_raw(session);
    let message = slice::from_raw_parts(message, MESSAGE_LENGTH);
    let point = CompressedEdwardsY(message[1..].try_into().expect("Fixed-length message"));
    if !point
        .decompress()
        .is_some_and(|point| point.is_torsion_free() && !point.is_identity())
    {
        return 0;
    }
    let Ok(secret) = session.finish(message) else {
        return 0;
    };
    let secret = Zeroizing::new(secret);
    let fingerprint = slice::from_raw_parts(fingerprint, FINGERPRINT_LENGTH);
    let proofs = slice::from_raw_parts_mut(proofs, 2 * PROOF_LENGTH);
    for (output, role) in proofs
        .chunks_exact_mut(PROOF_LENGTH)
        .zip([b"client", b"server"])
    {
        let mut mac = Hmac::<Sha256>::new_from_slice(&secret).expect("HMAC accepts any key length");
        mac.update(b"MediaArchive/remote-pairing/v2/tls-certificate/");
        mac.update(role);
        mac.update(fingerprint);
        output.copy_from_slice(&mac.finalize().into_bytes());
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn archive_pair_verify(expected: *const u8, received: *const u8) -> u8 {
    let expected = slice::from_raw_parts(expected, PROOF_LENGTH);
    let received = slice::from_raw_parts(received, PROOF_LENGTH);
    expected.ct_eq(received).unwrap_u8()
}

#[no_mangle]
pub unsafe extern "C" fn archive_pair_drop(session: *mut Session) {
    drop(Box::from_raw(session));
}
