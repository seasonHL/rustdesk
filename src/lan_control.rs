//! Desktop-only grants. The pairing channel provisions one opaque per-device key.
//! Only its random identifier travels in window arguments and local options.
use base::message_proto::{message, Message};
use hbb_common::{
    anyhow::anyhow,
    bail,
    config::Config,
    protobuf::Message as _,
    sodiumoxide::{
        crypto::{auth::hmacsha256, secretbox},
        randombytes::randombytes_into,
    },
    tcp::KxTranscript,
    ResultType, Stream,
};

pub(crate) fn nonce() -> [u8; 32] {
    let mut n = [0; 32];
    randombytes_into(&mut n);
    n
}

fn device_key(id: &[u8; 32]) -> ResultType<secretbox::Key> {
    let (secret, _) = Config::get_key_pair();
    let seed = secret
        .get(..32)
        .and_then(hmacsha256::Key::from_slice)
        .ok_or_else(|| anyhow!("Device identity unavailable"))?;
    let input = [b"rustdesk-lan-control-v1".as_slice(), id].concat();
    Ok(secretbox::Key(hmacsha256::authenticate(&input, &seed).0))
}

pub(crate) fn enrollment() -> ResultType<String> {
    let id = nonce();
    let key = device_key(&id)?;
    Ok(crate::encode64([id, key.0].concat()))
}

#[cfg(any(feature = "flutter", target_os = "android", target_os = "ios", test))]
pub(crate) fn account_credentials(request: &str) -> ResultType<String> {
    let bytes = crate::decode64(request)?;
    if !matches!(bytes.len(), 32 | 96) {
        bail!("Invalid LAN account request");
    }
    let (pin, challenge) = bytes.split_at(32);
    let (secret, _) = Config::get_key_pair();
    let seed = secret
        .get(..32)
        .and_then(hmacsha256::Key::from_slice)
        .ok_or_else(|| anyhow!("Device identity unavailable"))?;
    // Scope the account to this installation and server, independent of IP and grant rotation.
    let input = [b"rustdesk-lan-account-v1".as_slice(), pin].concat();
    let mut credentials = hmacsha256::authenticate(&input, &seed).0.to_vec();
    if !challenge.is_empty() {
        let (id, nonce) = challenge.split_at(32);
        let key = hmacsha256::Key(device_key(id.try_into()?)?.0);
        let input = [b"rustdesk-lan-login-v1".as_slice(), nonce, &credentials].concat();
        credentials.extend_from_slice(&hmacsha256::authenticate(&input, &key).0);
    }
    Ok(crate::encode64(credentials))
}

pub(crate) fn revoke_proof(request: &str) -> ResultType<String> {
    let bytes = crate::decode64(request)?;
    if bytes.len() != 64 {
        bail!("Invalid revocation challenge");
    }
    let id = bytes[..32].try_into()?;
    let key = hmacsha256::Key(device_key(&id)?.0);
    let input = [b"rustdesk-revoke-v1".as_slice(), &bytes[32..]].concat();
    Ok(crate::encode64(hmacsha256::authenticate(&input, &key).0))
}

fn secure(
    stream: &mut Stream,
    key: secretbox::Key,
    client: &[u8],
    host: &[u8],
    initiator: bool,
) -> ResultType<()> {
    // Both nonces must be fresh on every connection, including a reconnect.
    stream.set_negotiated_key(
        key,
        initiator,
        &KxTranscript {
            initiator_pk: client,
            responder_pk: host,
            advertised: 1,
            picked: 1,
        },
    )
}

pub(crate) async fn connect(stream: &mut Stream, id: &[u8; 32]) -> ResultType<()> {
    stream.set_max_packet_length(64 * 1024);
    hbb_common::tokio::time::timeout(std::time::Duration::from_secs(4), async {
        let frame = stream
            .next()
            .await
            .ok_or_else(|| anyhow!("No desktop greeting"))??;
        let welcome = Message::parse_from_bytes(&frame)?;
        let host = &welcome.hash().lan_control_nonce;
        if host.len() != 32 {
            bail!("Desktop does not support device authorization");
        }
        let client = nonce();
        let mut hello = Message::new();
        hello.set_lan_control([*id, client].concat().into());
        stream.send(&hello).await?;
        // The direct server may already have queued permission hints and pings.
        loop {
            let frame = stream
                .next()
                .await
                .ok_or_else(|| anyhow!("Device authorization unavailable"))??;
            match Message::parse_from_bytes(&frame)?.union {
                Some(message::Union::LanControl(ack)) if ack.is_empty() => break,
                Some(message::Union::Misc(_) | message::Union::TestDelay(_)) => continue,
                _ => bail!("Device authorization refused"),
            }
        }
        secure(stream, device_key(id)?, &client, host, true)
    })
    .await??;
    stream.set_max_packet_length(usize::MAX);
    Ok(())
}

#[cfg(any(target_os = "macos", test))]
pub(crate) mod host {
    use super::*;
    #[cfg(target_os = "macos")]
    use std::os::unix::fs::MetadataExt;
    use std::path::{Path, PathBuf};

    #[cfg(target_os = "macos")]
    pub(crate) async fn directory() -> Option<PathBuf> {
        hbb_common::tokio::task::spawn_blocking(|| {
            let (name, uid) = crate::platform::console_session_user()?;
            let dir = PathBuf::from("/Users")
                .join(name)
                .join("rustdesk-server/data/control");
            let meta = std::fs::symlink_metadata(&dir).ok()?;
            (meta.is_dir() && meta.mode() & 0o077 == 0 && meta.uid() == uid).then_some(dir)
        })
        .await
        .ok()
        .flatten()
    }

    pub(crate) struct Grant {
        path: PathBuf,
        #[cfg(target_os = "macos")]
        inode: u64,
    }

    impl Grant {
        pub(crate) async fn valid(&self) -> bool {
            let Ok(meta) = hbb_common::tokio::fs::symlink_metadata(&self.path).await else {
                return false;
            };
            #[cfg(target_os = "macos")]
            if meta.ino() != self.inode
                || meta.mode() & 0o077 != 0
                || !hbb_common::tokio::task::spawn_blocking(crate::platform::console_session_user)
                    .await
                    .ok()
                    .flatten()
                    .is_some_and(|(_, uid)| uid == meta.uid())
            {
                return false;
            }
            meta.is_file() && meta.len() == 32
        }
    }

    pub(crate) async fn accept(
        stream: &mut Stream,
        dir: &Path,
        host: &[u8],
        hello: &[u8],
    ) -> ResultType<Grant> {
        if host.len() != 32 || hello.len() != 64 || stream.is_secured() {
            bail!("Invalid device authorization request");
        }
        let (id, client) = hello.split_at(32);
        let filename: String = id.iter().map(|b| format!("{b:02x}")).collect();
        let path = dir.join(filename);
        let mut options = hbb_common::tokio::fs::OpenOptions::new();
        options.read(true);
        #[cfg(target_os = "macos")]
        options.custom_flags(hbb_common::libc::O_NOFOLLOW | hbb_common::libc::O_NONBLOCK);
        let mut file = options.open(&path).await?;
        let grant = Grant {
            path,
            #[cfg(target_os = "macos")]
            inode: file.metadata().await?.ino(),
        };
        if !grant.valid().await {
            bail!("Device authorization unavailable");
        }
        use hbb_common::tokio::io::AsyncReadExt;
        let mut key = secretbox::Key([0; 32]);
        file.read_exact(&mut key.0).await?;
        let mut ready = Message::new();
        ready.set_lan_control(Default::default());
        stream.send(&ready).await?;
        secure(stream, key, client, host, false)?;
        Ok(grant)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base::message_proto::Hash;
    use hbb_common::{
        tcp::FramedStream,
        tokio::{
            self,
            net::{TcpListener, TcpStream},
        },
    };

    async fn streams() -> (Stream, Stream) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let tcp = TcpStream::connect(addr).await.unwrap();
        let (accepted, _) = listener.accept().await.unwrap();
        (
            Stream::Tcp(FramedStream::from(tcp, addr)),
            Stream::Tcp(FramedStream::from(accepted, addr)),
        )
    }

    #[test]
    fn lan_account_survives_repair_and_is_specific_to_one_server() {
        let pin = nonce();
        let credential =
            crate::decode64(account_credentials(&crate::encode64(pin)).unwrap()).unwrap();
        assert_ne!(
            crate::encode64(&credential),
            account_credentials(&crate::encode64(nonce())).unwrap()
        );
        for _ in 0..2 {
            let material = crate::decode64(enrollment().unwrap()).unwrap();
            let challenge = nonce();
            let request = crate::encode64([pin.as_slice(), &material[..32], &challenge].concat());
            let response = crate::decode64(account_credentials(&request).unwrap()).unwrap();
            assert_eq!(&response[..32], credential);
            let key = hmacsha256::Key::from_slice(&material[32..]).unwrap();
            let input = [b"rustdesk-lan-login-v1".as_slice(), &challenge, &credential].concat();
            assert_eq!(response[32..], hmacsha256::authenticate(&input, &key).0);
        }
    }

    #[tokio::test]
    async fn device_grant_encrypts_login_and_revocation_blocks_reuse() {
        let material = crate::decode64(enrollment().unwrap()).unwrap();
        let id: [u8; 32] = material[..32].try_into().unwrap();
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir(&dir).unwrap();
        let file = dir.join(id.iter().map(|b| format!("{b:02x}")).collect::<String>());
        std::fs::write(&file, &material[32..]).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let (mut client, mut server) = streams().await;
        let n = nonce();
        let mut greeting = Message::new();
        greeting.set_hash(Hash {
            lan_control_nonce: n.to_vec().into(),
            ..Default::default()
        });
        server.send(&greeting).await.unwrap();
        let (result, (grant, hello)) = tokio::join!(connect(&mut client, &id), async {
            let bytes = server.next_timeout(3000).await.unwrap().unwrap();
            let hello = Message::parse_from_bytes(&bytes)
                .unwrap()
                .take_lan_control();
            let grant = host::accept(&mut server, &dir, &n, &hello).await.unwrap();
            (grant, hello)
        });
        result.unwrap();
        server.send(&greeting).await.unwrap();
        let bytes = client.next_timeout(3000).await.unwrap().unwrap();
        assert!(Message::parse_from_bytes(&bytes).unwrap().has_hash());
        #[cfg(feature = "flutter")]
        {
            use crate::{
                client::handle_hash, flutter::FlutterHandler, ui_session_interface::Session,
            };
            let session = Session::<FlutterHandler>::default();
            session.lc.write().unwrap().initialize(
                "192.168.0.10:21118".into(),
                hbb_common::rendezvous_proto::ConnType::DEFAULT_CONN,
                None,
                false,
                None,
                None,
                None,
                &format!("lan-control:{}", crate::encode64(id)),
            );
            assert!(
                handle_hash(
                    session.lc.clone(),
                    "unused",
                    Hash::new(),
                    &session,
                    &mut Default::default(),
                    &mut client,
                )
                .await
            );
            let bytes = server.next_timeout(3000).await.unwrap().unwrap();
            let request = Message::parse_from_bytes(&bytes).unwrap();
            assert!(request.has_login_request() && request.login_request().password.is_empty());
        }
        std::fs::remove_file(&file).unwrap();
        assert!(!grant.valid().await);
        let (_new_client, mut new_server) = streams().await;
        assert!(host::accept(&mut new_server, &dir, &nonce(), &hello)
            .await
            .is_err());
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn revocation_proof_is_bound_to_the_grant_and_challenge() {
        let pair = crate::decode64(enrollment().unwrap()).unwrap();
        let id = &pair[..32];
        let challenge = nonce();
        let request = crate::encode64([id, &challenge].concat());
        let proof = crate::decode64(revoke_proof(&request).unwrap()).unwrap();
        let tag = hmacsha256::Tag::from_slice(&proof).unwrap();
        let key = hmacsha256::Key::from_slice(&pair[32..]).unwrap();
        let input = [b"rustdesk-revoke-v1".as_slice(), &challenge].concat();
        assert!(hmacsha256::verify(&tag, &input, &key));
        assert!(!hmacsha256::verify(&tag, &[0; 50], &key));
    }

    #[tokio::test]
    async fn old_desktop_does_not_receive_a_grant_or_password() {
        let (mut client, mut server) = streams().await;
        let mut greeting = Message::new();
        greeting.set_hash(Hash::new());
        server.send(&greeting).await.unwrap();
        assert!(connect(&mut client, &nonce()).await.is_err());
        drop(client);
        assert!(server.next().await.is_none());
    }
}
