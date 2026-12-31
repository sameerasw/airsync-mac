//! The persistent messaging channel to each connected phone that supports it.
//!
//! It is an `InternalMessaging` platform channel to a phone whose `/SessionValidation` recorded
//! `PERSISTENT_MESSAGE_CHANNEL`, validated with `/ChannelValidation` and then only held, without
//! offload, while the phone stays connected.
//!
//! [`InternalChannels`] opens the channel; [`NanoShareChannels`] does it over the phone's Nano device
//! connection, which the held channel keeps open. The tests hand in channels of their own.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use async_trait::async_trait;
use prost::Message;
use tokio::sync::broadcast::error::RecvError;
use tokio::sync::{broadcast, watch};
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

use phonelink_core::seams::{PartnerSessionControl, SessionEvent};
use phonelink_core::sync::MutexExt;
use phonelink_core::types::{DcgClient, TraceContext, trace_key};
use phonelink_nano::device::{DeviceUse, Listener, PlatformChannel, PlatformChannelType};
use phonelink_proto::platform_sdk::v1::{ProtoPlatformCapabilities, ProtoPlatformChannelValidation};
use phonelink_transport::platform::ContextHandle;
use phonelink_transport::platform::context_message::proto_trace;
use phonelink_transport::platform::session::PartnerSessions;
use phonelink_transport::platform::session_validation::{SessionValidator, ValidationOutcome};

use super::nano_channels::{ChannelOpenError, NanoShareChannels};

/// The channel's scenario.
pub const SCENARIO: &str = "internalMessaging_F52ED1B1-E828-4C13-A61F-75E48526424F";

/// The channel's message scope; every message on the channel is under it.
pub const SCOPE: &str = "/InternalMessaging";

/// The validation message's target, and the reply's.
pub const VALIDATION_TARGET: &str = "/InternalMessaging/ChannelValidation";

/// How long the PC waits for the phone's reply after sending `/ChannelValidation`.
pub const VALIDATION_TIMEOUT: Duration = Duration::from_secs(5);

/// An open `InternalMessaging` channel.
pub trait MessagingChannel: Send + Sync {
    /// Sends `body` to `target`, a full target under [`SCOPE`].
    fn send(&self, target: &str, body: &[u8]) -> Result<(), String>;
    /// Turns `true` once the channel is closed.
    fn closed(&self) -> watch::Receiver<bool>;
}

/// An opened channel and every message it delivers under [`SCOPE`], from its opening on.
pub struct OpenedInternal {
    pub channel: Arc<dyn MessagingChannel>,
    pub inbound: Listener,
}

/// Creates and opens the `InternalMessaging` channel [`SCENARIO`] against a phone's context handle.
#[async_trait]
pub trait InternalChannels: Send + Sync {
    /// `trace` is the creation's: the create request carries its own ids.
    async fn open(&self, handle: &ContextHandle, trace: &TraceContext) -> Result<OpenedInternal, ChannelOpenError>;
}

/// The channel over the Nano device connection, holding a use of it so that it stays open.
struct NanoInternalChannel {
    channel: PlatformChannel,
    device: DeviceUse,
}

impl MessagingChannel for NanoInternalChannel {
    fn send(&self, target: &str, body: &[u8]) -> Result<(), String> {
        self.channel.message.send(target, body).map_err(|e| e.to_string())
    }

    fn closed(&self) -> watch::Receiver<bool> {
        let (tx, rx) = watch::channel(false);
        let mut channel = self.channel.message.closed();
        let mut device = self.device.closed();
        tokio::spawn(async move {
            tokio::select! {
                _ = channel.wait_for(|c| *c) => {}
                _ = device.wait_for(|c| *c) => {}
                () = tx.closed() => return,
            }
            let _ = tx.send(true);
        });
        rx
    }
}

#[async_trait]
impl InternalChannels for NanoShareChannels {
    async fn open(&self, handle: &ContextHandle, trace: &TraceContext) -> Result<OpenedInternal, ChannelOpenError> {
        let device = self.connections(handle.partner.env).get_or_open(handle).await?;
        let (channel, mut listeners) = device
            .create_platform_channel_listening_in(
                PlatformChannelType::InternalMessaging,
                SCENARIO,
                HashMap::new(),
                &[""],
                trace,
            )
            .await?;

        let inbound = listeners.remove("").expect("listened to");
        Ok(OpenedInternal { channel: Arc::new(NanoInternalChannel { channel, device }), inbound })
    }
}

/// How one creation ended (logged only; nothing acts on it).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChannelOutcome {
    /// Validated and kept, without offload.
    SuccessOffloadNotSupported,
    /// The partner already had a kept channel.
    ChannelAlreadyCreated,
    /// The connection was not connected.
    SessionEnded,
    /// The connection stopped being connected, or the creation was closed, while it validated.
    Cancelled,
    /// The partner's validation failed.
    SessionValidationFailed(ValidationOutcome),
    /// The partner's validation did not record `PERSISTENT_MESSAGE_CHANNEL`.
    PersistentMessagingChannelNotSupported,
    /// The channel could not be created or opened.
    CreateChannelFailed(ChannelOpenError),
    /// `/ChannelValidation` could not be sent.
    ChannelMessageError(String),
    /// The reply was for another target, empty, or did not parse.
    ChannelValidationError,
    /// No reply within [`VALIDATION_TIMEOUT`], or the creation was cancelled while waiting.
    ChannelValidationTimeOut,
    /// A newer creation for the partner replaced this one before it kept its channel.
    Superseded,
}

/// One partner's creation in flight, or its kept channel.
struct Holder {
    id: u64,
    cancel: CancellationToken,
    task: Option<JoinHandle<()>>,
    channel: Option<Arc<dyn MessagingChannel>>,
}

#[derive(Default)]
struct State {
    /// The partners whose connection was connected at its last observation.
    connected: HashSet<DcgClient>,
    holders: HashMap<DcgClient, Holder>,
    next_id: u64,
}

/// The persistent channels of one identity's connection, one per connected phone.
pub struct PersistentChannels {
    opener: Arc<dyn InternalChannels>,
    validator: Arc<SessionValidator>,
    sessions: Arc<PartnerSessions>,
    state: Mutex<State>,
    outcomes: broadcast::Sender<(DcgClient, ChannelOutcome)>,
    me: Weak<PersistentChannels>,
}

impl PersistentChannels {
    /// Watches the partner connections, as `validator` does and after it: a connection that becomes
    /// connected gets a creation, sharing the connection's validation, and one that stops being
    /// connected loses its channel. Connections already connected count as becoming connected.
    pub fn install(
        opener: Arc<dyn InternalChannels>,
        validator: Arc<SessionValidator>,
        sessions: Arc<PartnerSessions>,
    ) -> Arc<Self> {
        let channels = Arc::new_cyclic(|me| Self {
            opener,
            validator,
            sessions,
            state: Mutex::default(),
            outcomes: broadcast::channel(16).0,
            me: me.clone(),
        });

        let mut events = channels.validator.followed_events();
        for partner in channels.sessions.connected_partners() {
            channels.observe(&partner, true);
        }

        let weak = Arc::downgrade(&channels);
        tokio::spawn(async move {
            loop {
                let event = events.recv().await;
                let Some(channels) = weak.upgrade() else { return };
                match event {
                    Ok(SessionEvent::Connected(partner)) => channels.observe(&partner, true),
                    Ok(SessionEvent::Disconnected { partner, .. }) => channels.observe(&partner, false),
                    Err(RecvError::Lagged(missed)) => {
                        warn!(missed, "session events lagged; the persistent channels observe the connections anew");
                        channels.resync();
                    }
                    Err(RecvError::Closed) => return,
                }
            }
        });
        channels
    }

    /// How each creation ends, as it ends.
    pub fn outcomes(&self) -> broadcast::Receiver<(DcgClient, ChannelOutcome)> {
        self.outcomes.subscribe()
    }

    /// Whether `partner` has a kept channel.
    pub fn is_kept(&self, partner: &DcgClient) -> bool {
        self.state.lock_or_panic().holders.get(partner).is_some_and(|h| h.channel.is_some())
    }

    /// The engine stops: every creation in flight is cancelled and awaited, then every kept channel
    /// closed.
    pub async fn stop(&self) {
        let holders: Vec<(DcgClient, Holder)> = {
            let mut state = self.state.lock_or_panic();
            state.connected.clear();
            state.holders.drain().collect()
        };

        let mut kept = Vec::new();
        for (partner, mut holder) in holders {
            holder.cancel.cancel();
            if let Some(task) = holder.task.take() {
                let _ = task.await;
            }
            if holder.channel.is_some() {
                kept.push(partner);
            }
        }
        for partner in kept {
            info!(%partner, "persistent channel closed with the engine");
        }
    }

    /// One observation of `partner`'s connection: a change to connected starts a creation, a change
    /// away from it closes the channel.
    fn observe(&self, partner: &DcgClient, connected: bool) {
        let was = {
            let mut state = self.state.lock_or_panic();
            if connected { !state.connected.insert(partner.clone()) } else { state.connected.remove(partner) }
        };

        match (was, connected) {
            (false, true) => self.create(partner, Trigger::PartnerConnected),
            (true, false) => self.close(partner),
            _ => {}
        }
    }

    /// Starts a creation of `partner`'s channel unless one is kept; one still running is cancelled
    /// and replaced.
    fn create(&self, partner: &DcgClient, trigger: Trigger) {
        let Some(me) = self.me.upgrade() else { return };
        let mut state = self.state.lock_or_panic();
        if let Some(holder) = state.holders.get(partner) {
            if holder.channel.is_some() {
                drop(state);
                self.report(partner, ChannelOutcome::ChannelAlreadyCreated);
                return;
            }
            debug!(%partner, "persistent channel creation superseded");
            holder.cancel.cancel();
        }

        state.next_id += 1;
        let id = state.next_id;
        let cancel = CancellationToken::new();
        let task_partner = partner.clone();
        let task_cancel = cancel.clone();
        let task = tokio::spawn(async move {
            let outcome = me.run(&task_partner, id, trigger.trace(), &task_cancel).await;
            me.finish(&task_partner, id, outcome);
        });
        state.holders.insert(partner.clone(), Holder { id, cancel, task: Some(task), channel: None });
    }

    /// Validates the session, then creates, opens and validates the channel.
    async fn run(
        &self,
        partner: &DcgClient,
        id: u64,
        trace: TraceContext,
        cancel: &CancellationToken,
    ) -> ChannelOutcome {
        if !self.sessions.is_connected(partner) {
            return ChannelOutcome::SessionEnded;
        }

        let validated = tokio::select! {
            outcome = self.validator.validate(partner) => outcome,
            () = cancel.cancelled() => return ChannelOutcome::Cancelled,
        };
        match validated {
            ValidationOutcome::Validated(accepted)
                if accepted.has(ProtoPlatformCapabilities::PersistentMessageChannel) => {}
            ValidationOutcome::Validated(_) => return ChannelOutcome::PersistentMessagingChannelNotSupported,
            _ if !self.sessions.is_connected(partner) => return ChannelOutcome::Cancelled,
            other => return ChannelOutcome::SessionValidationFailed(other),
        }
        let Some(handle) = self.validator.current_handle(partner) else {
            return ChannelOutcome::Cancelled;
        };

        let opened = tokio::select! {
            opened = self.opener.open(&handle, &trace) => opened,
            () = cancel.cancelled() => return ChannelOutcome::Cancelled,
        };
        let OpenedInternal { channel, inbound } = match opened {
            Ok(opened) => opened,
            Err(e) => return ChannelOutcome::CreateChannelFailed(e),
        };

        let outcome = validate_channel(channel.as_ref(), inbound, &trace, cancel).await;
        if outcome != ChannelOutcome::SuccessOffloadNotSupported {
            return outcome;
        }
        if self.keep(partner, id, channel) { outcome } else { ChannelOutcome::Superseded }
    }

    /// Keeps `channel` as `partner`'s when creation `id` is still the current one, and watches it
    /// close; a channel already closed is handled at once.
    fn keep(&self, partner: &DcgClient, id: u64, channel: Arc<dyn MessagingChannel>) -> bool {
        let mut closed = channel.closed();
        {
            let mut state = self.state.lock_or_panic();
            let Some(holder) = state.holders.get_mut(partner).filter(|h| h.id == id) else {
                return false;
            };
            holder.channel = Some(channel);
            holder.task = None;
        }

        let weak = self.me.clone();
        let partner = partner.clone();
        tokio::spawn(async move {
            let _ = closed.wait_for(|c| *c).await;
            if let Some(channels) = weak.upgrade() {
                channels.on_channel_closed(&partner, id);
            }
        });
        true
    }

    /// A kept channel closed by itself: it is forgotten, and created again at once while the phone's
    /// connection is connected.
    fn on_channel_closed(&self, partner: &DcgClient, id: u64) {
        let connected = {
            let mut state = self.state.lock_or_panic();
            if !state.holders.get(partner).is_some_and(|h| h.id == id && h.channel.is_some()) {
                return;
            }
            state.holders.remove(partner);
            state.connected.contains(partner)
        };

        info!(%partner, "persistent channel closed by itself");
        if connected && self.sessions.is_connected(partner) {
            self.create(partner, Trigger::MessageChannelClosed);
        }
    }

    /// Forgets creation `id` unless it kept its channel, and reports how it ended.
    fn finish(&self, partner: &DcgClient, id: u64, outcome: ChannelOutcome) {
        if outcome != ChannelOutcome::SuccessOffloadNotSupported {
            let mut state = self.state.lock_or_panic();
            if state.holders.get(partner).is_some_and(|h| h.id == id) {
                state.holders.remove(partner);
            }
        }
        self.report(partner, outcome);
    }

    fn report(&self, partner: &DcgClient, outcome: ChannelOutcome) {
        match &outcome {
            ChannelOutcome::SuccessOffloadNotSupported => info!(%partner, "persistent channel kept without offload"),
            ChannelOutcome::ChannelAlreadyCreated
            | ChannelOutcome::SessionEnded
            | ChannelOutcome::Cancelled
            | ChannelOutcome::Superseded
            | ChannelOutcome::PersistentMessagingChannelNotSupported => {
                debug!(%partner, ?outcome, "persistent channel not created")
            }
            _ => warn!(%partner, ?outcome, "persistent channel not created"),
        }
        let _ = self.outcomes.send((partner.clone(), outcome));
    }

    /// Closes `partner`'s channel: its creation in flight is cancelled, its kept channel closed.
    fn close(&self, partner: &DcgClient) {
        let removed = self.state.lock_or_panic().holders.remove(partner);
        match removed {
            Some(holder) => {
                holder.cancel.cancel();
                if holder.channel.is_some() {
                    info!(%partner, "persistent channel closed with the phone's connection");
                }
            }
            None => debug!(%partner, "no persistent channel to close"),
        }
    }

    /// After missed session events: observes every known partner's connection again.
    fn resync(&self) {
        let known: Vec<DcgClient> = {
            let state = self.state.lock_or_panic();
            state.connected.iter().chain(state.holders.keys()).cloned().collect()
        };
        let mut seen = HashSet::new();
        for partner in known.into_iter().chain(self.sessions.connected_partners()) {
            if seen.insert(partner.clone()) {
                self.observe(&partner, self.sessions.is_connected(&partner));
            }
        }
    }
}

/// Sends `/ChannelValidation`, then takes the first message the channel delivers within
/// [`VALIDATION_TIMEOUT`] as the reply.
async fn validate_channel(
    channel: &dyn MessagingChannel,
    mut inbound: Listener,
    trace: &TraceContext,
    cancel: &CancellationToken,
) -> ChannelOutcome {
    // What arrived before the validation was sent is not its reply.
    while let Ok(early) = inbound.try_recv() {
        debug!(target = early.target, "message before /ChannelValidation dropped");
    }

    let message = ProtoPlatformChannelValidation {
        trace_context: Some(proto_trace(trace)),
        is_offload_enabled: false,
        support_multiple_partners: true,
        support_device_proxy: true,
        ..Default::default()
    };
    if let Err(e) = channel.send(VALIDATION_TARGET, &message.encode_to_vec()) {
        return ChannelOutcome::ChannelMessageError(e);
    }

    let reply = tokio::select! {
        reply = tokio::time::timeout(VALIDATION_TIMEOUT, inbound.recv()) => reply,
        () = cancel.cancelled() => return ChannelOutcome::ChannelValidationTimeOut,
    };
    match reply {
        Ok(Some(reply)) if reply.target != VALIDATION_TARGET || reply.body.is_empty() => {
            ChannelOutcome::ChannelValidationError
        }
        Ok(Some(reply)) => match ProtoPlatformChannelValidation::decode(reply.body.as_slice()) {
            Ok(_) => ChannelOutcome::SuccessOffloadNotSupported,
            Err(_) => ChannelOutcome::ChannelValidationError,
        },
        Ok(None) | Err(_) => ChannelOutcome::ChannelValidationTimeOut,
    }
}

/// What started a creation; its trace context names it.
#[derive(Debug, Clone, Copy)]
enum Trigger {
    PartnerConnected,
    MessageChannelClosed,
}

impl Trigger {
    /// A new root context whose trace state names the scenario and this trigger.
    fn trace(self) -> TraceContext {
        let trigger = match self {
            Self::PartnerConnected => "PartnerConnected",
            Self::MessageChannelClosed => "MessageChannelClosed",
        };
        TraceContext::new_root(vec![
            (trace_key::SCENARIO.to_string(), "persistentMessagingChannel".to_string()),
            (trace_key::TRIGGER.to_string(), trigger.to_string()),
        ])
    }
}
