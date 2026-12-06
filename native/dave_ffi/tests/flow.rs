//! End-to-end check of the C ABI against a simulated voice-gateway external
//! sender (same setup as davey/libdave's own session tests).

use std::num::NonZeroU16;

use dave_ffi::*;
use davey::{DaveSession, MediaType, ProposalsOperationType};
use openmls::prelude::{tls_codec::Deserialize as _, tls_codec::Serialize as _, *};
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;

const GROUP: u64 = 1234567890;
const BOT: u64 = 1111111111111111;
const PEER: u64 = 2222222222222222;
const V1: NonZeroU16 = NonZeroU16::new(1).unwrap();

struct ExtSender {
    provider: OpenMlsRustCrypto,
    signer: SignatureKeyPair,
    sender: ExternalSender,
}

impl ExtSender {
    fn new() -> Self {
        let cs = Ciphersuite::MLS_128_DHKEMP256_AES128GCM_SHA256_P256;
        let signer = SignatureKeyPair::new(cs.signature_algorithm()).unwrap();
        let sender = ExternalSender::new(
            signer.public().into(),
            BasicCredential::new(vec![0x00, 0x01, 0x01, 0x00]).into(),
        );
        Self { provider: OpenMlsRustCrypto::default(), signer, sender }
    }

    fn package(&self) -> Vec<u8> {
        self.sender.tls_serialize_detached().unwrap()
    }

    /// Opcode 27 payload (without the op-type byte) adding `key_package`.
    fn propose_add(&self, key_package: &[u8]) -> Vec<u8> {
        let kp = KeyPackageIn::tls_deserialize_exact_bytes(key_package)
            .unwrap()
            .validate(self.provider.crypto(), ProtocolVersion::Mls10)
            .unwrap();
        let msg = ExternalProposal::new_add::<OpenMlsRustCrypto>(
            kp,
            GroupId::from_slice(&GROUP.to_be_bytes()),
            GroupEpoch::from(0),
            &self.signer,
            SenderExtensionIndex::new(0),
        )
        .unwrap();
        VLBytes::new(msg.tls_serialize_detached().unwrap())
            .tls_serialize_detached()
            .unwrap()
    }
}

fn take(ptr: *mut u8, len: usize) -> Vec<u8> {
    let v = unsafe { std::slice::from_raw_parts(ptr, len) }.to_vec();
    unsafe { dave_buf_free(ptr, len) };
    v
}

fn key_package(s: *mut DaveSession) -> Vec<u8> {
    let (mut p, mut l) = (std::ptr::null_mut(), 0usize);
    assert_eq!(unsafe { dave_create_key_package(s, &mut p, &mut l) }, 0);
    take(p, l)
}

#[test]
fn bot_joins_via_welcome_and_peer_decrypts() {
    let ext = ExtSender::new();
    let bot = dave_session_new(1, BOT, GROUP);
    assert!(!bot.is_null());
    let mut peer = DaveSession::new(V1, PEER, GROUP, None).unwrap();

    let pkg = ext.package();
    assert_eq!(unsafe { dave_set_external_sender(bot, pkg.as_ptr(), pkg.len()) }, 0);
    peer.set_external_sender(&pkg).unwrap();

    // Peer already in the call commits the bot's add; bot gets the welcome.
    let proposal = ext.propose_add(&key_package(bot));
    let cw = peer
        .process_proposals(ProposalsOperationType::APPEND, &proposal, Some(&[PEER, BOT]))
        .unwrap()
        .unwrap();
    assert!(peer.process_commit(&cw.commit).unwrap());
    let welcome = cw.welcome.unwrap();
    let ids = [PEER, BOT];
    assert_eq!(
        unsafe { dave_process_welcome(bot, welcome.as_ptr(), welcome.len(), ids.as_ptr(), ids.len()) },
        0
    );

    // Opcodes 21/22: prepared keys only switch once executed.
    assert_eq!(unsafe { dave_prepare_transition(bot, 7, 1) }, 0);
    peer.prepare_transition(7, 1).unwrap();
    assert_eq!(unsafe { dave_can_encrypt(bot) }, 0);
    assert_eq!(unsafe { dave_execute_transition(bot, 7) }, 1);
    peer.execute_transition(7).unwrap();
    assert_eq!(unsafe { dave_can_encrypt(bot) }, 1);

    let opus = [0x78u8, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07];
    let (mut p, mut l) = (std::ptr::null_mut(), 0usize);
    assert_eq!(unsafe { dave_encrypt_opus(bot, opus.as_ptr(), opus.len(), &mut p, &mut l) }, 0);
    let enc = take(p, l);
    assert_ne!(enc, opus);
    assert_eq!(peer.decrypt(BOT, MediaType::AUDIO, &enc).unwrap(), opus);

    unsafe { dave_session_free(bot) };
}

#[test]
fn bot_commit_payload_is_commit_then_welcome() {
    let ext = ExtSender::new();
    let bot = dave_session_new(1, BOT, GROUP);
    let mut peer = DaveSession::new(V1, PEER, GROUP, None).unwrap();
    let pkg = ext.package();
    assert_eq!(unsafe { dave_set_external_sender(bot, pkg.as_ptr(), pkg.len()) }, 0);
    peer.set_external_sender(&pkg).unwrap();

    // Bot is the first member: it commits the peer's add (opcode 28 payload).
    let proposal = ext.propose_add(&peer.create_key_package().unwrap());
    let ids = [BOT, PEER];
    let (mut p, mut l) = (std::ptr::null_mut(), 0usize);
    let rc = unsafe {
        dave_process_proposals(bot, 0, proposal.as_ptr(), proposal.len(), ids.as_ptr(), ids.len(), &mut p, &mut l)
    };
    assert_eq!(rc, 1);
    let payload = take(p, l);

    let mut rest = payload.as_slice();
    let _commit = MlsMessageIn::tls_deserialize(&mut rest).unwrap();
    let commit_len = payload.len() - rest.len();
    // Opcode 28 = MLSMessage(commit) followed by a bare (unframed) Welcome.
    let _welcome = Welcome::tls_deserialize(&mut rest).unwrap();
    assert!(rest.is_empty());

    // Gateway echoes the commit back (opcode 29); the peer joins via welcome.
    assert_eq!(unsafe { dave_process_commit(bot, payload.as_ptr(), commit_len) }, 1);
    peer.process_welcome(&payload[commit_len..], Some(&[BOT, PEER])).unwrap();

    // Transition 0 applies at once.
    assert_eq!(unsafe { dave_prepare_transition(bot, 0, 1) }, 0);
    assert_eq!(unsafe { dave_can_encrypt(bot) }, 1);
    unsafe { dave_session_free(bot) };
}

#[test]
fn rejects_bad_input_without_panicking() {
    assert!(dave_session_new(0, BOT, GROUP).is_null());
    let bot = dave_session_new(1, BOT, GROUP);
    let junk = [1u8, 2, 3];
    assert!(unsafe { dave_set_external_sender(bot, junk.as_ptr(), junk.len()) } < 0);
    assert!(unsafe { dave_process_commit(bot, junk.as_ptr(), junk.len()) } <= 0);
    let (mut p, mut l) = (std::ptr::null_mut(), 0usize);
    assert!(unsafe { dave_encrypt_opus(bot, junk.as_ptr(), junk.len(), &mut p, &mut l) } < 0);
    assert!(unsafe { dave_execute_transition(std::ptr::null_mut(), 1) } < 0);
    unsafe { dave_session_free(bot) };
}
