use super::{password, ApproveMode, ConnAuditPrimaryAuth, Connection, Message, Permission};
use crate::lan_control::{host, nonce};

impl Connection<'_> {
    pub(super) async fn offer_lan_control(&mut self) {
        if password::approve_mode() != ApproveMode::Click && host::directory().await.is_some() {
            self.hash.lan_control_nonce = nonce().to_vec().into();
        }
    }

    pub(super) async fn start_lan_control(&mut self, hello: &[u8]) -> bool {
        if self.authorized || self.login_scope.is_some() || self.hash.lan_control_nonce.is_empty() {
            return false;
        }
        let Some(dir) = host::directory().await else {
            return false;
        };
        let challenge = std::mem::take(&mut self.hash.lan_control_nonce);
        let grant = match host::accept(self.stream, &dir, &challenge, hello).await {
            Ok(grant) => grant,
            Err(err) => {
                hbb_common::log::trace!("LAN control negotiation failed: {err}");
                return false;
            }
        };
        self.lan_grant = Some(grant);
        // The controller skips plaintext TestDelay probes while waiting for the LAN ack.
        // Let the next tick send an encrypted probe instead of waiting for a reply.
        self.last_test_delay = None;
        let mut greeting = Message::new();
        greeting.set_hash(self.hash.clone());
        self.send(greeting).await;
        // The controller discards all plaintext permission hints before the switch.
        for (permission, enabled) in [
            (Permission::Keyboard, self.keyboard),
            (Permission::Clipboard, self.clipboard),
            (Permission::Audio, self.audio),
            (Permission::File, self.file),
            (Permission::Restart, self.restart),
            (Permission::Recording, self.recording),
            (Permission::BlockInput, self.block_input),
            (Permission::PrivacyMode, self.privacy_mode),
        ] {
            if !enabled {
                self.send_permission(permission, false).await;
            }
        }
        true
    }

    pub(super) async fn check_lan_control(&mut self) -> bool {
        let Some(grant) = &self.lan_grant else {
            return true;
        };
        if password::approve_mode() != ApproveMode::Click && grant.valid().await {
            return true;
        }
        self.send_close_reason_no_retry("Device authorization revoked")
            .await;
        self.on_close("Device authorization revoked", true).await;
        false
    }

    pub(super) async fn authorize_lan_control(&mut self) -> bool {
        // Only a login decoded on this connection's keyed stream proves possession.
        if !self.stream.is_secured() || !self.check_lan_control().await {
            return false;
        }
        self.set_conn_audit_primary_auth(ConnAuditPrimaryAuth::LanControl);
        if !self.send_logon_response_and_keep_alive().await {
            return false;
        }
        self.try_start_cm(
            self.lr.my_id.clone(),
            self.lr.my_name.clone(),
            self.authorized,
        );
        true
    }
}
