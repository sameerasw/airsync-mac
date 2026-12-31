//! Mirroring's OS edge: what mirroring reads from the computer and how it presents the phone.
//!
//! It reads the display values the phone is told, the audio output, the Caps Lock state and how long
//! until the computer counts as idle, and presents each window's video and each app's audio.
//!
//! The CLI uses [`NoPresenter`]; the tests use [`testing`].

use phonelink_core::edge::EdgeError;

/// The computer's primary display (the one with the menu bar), in pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Record)]
pub struct DisplayGeometry {
    /// The visible frame's width (without the menu bar and the Dock).
    pub usable_width: u32,
    /// The visible frame's height less a window's title bar.
    pub usable_height: u32,
    /// 96 × the backing scale factor.
    pub dpi: u32,
    pub width: u32,
    pub height: u32,
}

/// The audio a phone app streams.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct AudioStreamFormat {
    pub channels: u32,
    pub sample_rate: u32,
    /// 0 Opus, 1 PCM, 2 AAC.
    pub codec: u32,
    /// PCM only: bytes (not bits) per sample, 2–4.
    pub bytes_per_sample: u32,
    pub is_float: bool,
    /// The length of one frame.
    pub frame_length_ms: u32,
}

/// What mirroring needs from the computer. Every method but [`caps_lock`](Self::caps_lock) is called on
/// an engine thread, never the main thread, and each may be called from several sessions at once.
#[uniffi::export(with_foreign)]
pub trait MirrorPresenter: Send + Sync {
    /// The primary display's values, read each time the phone is configured.
    fn display_geometry(&self) -> DisplayGeometry;
    /// An audio output device exists.
    fn has_audio_output(&self) -> bool;
    /// The computer's Caps Lock state now.
    ///
    /// Read when a window takes the input focus without a key or a focus change saying the state:
    /// as its input channel opens, and on a press, scroll, touch, pen contact, drag or navigation
    /// button. It is called on an engine thread or on the thread that passed that input in, the main
    /// thread included, with the window's input held, so it must not wait for the main thread.
    fn caps_lock(&self) -> bool;
    /// How long until the computer counts as idle, in milliseconds: the display-off timeout of its
    /// current power source (300 s when that is "never") less the time since the user's last input to
    /// the computer, 0 or less once idle. `None` when it is not idle and the time left is unknown; an
    /// error when it cannot be read. Read by the idle check, at most every 10 s while a phone that runs
    /// the nearby check mirrors.
    fn idle_time_left(&self) -> Result<Option<i64>, EdgeError>;
    /// Decodes one H.264 access unit (Annex-B) of session `session_id`'s video and presents it in the
    /// session's window, scaled and rotated as the session's display state says. `true` when it
    /// decoded to a presented picture. Called in stream order, on a thread that may block.
    fn video_frame(&self, session_id: String, data: Vec<u8>, keyframe: bool) -> bool;
    /// Session `session_id`'s video ended: the next frames start a fresh decoder.
    fn reset_video(&self, session_id: String);
    /// App `package_name`'s audio starts with `format`.
    fn audio_started(&self, package_name: String, format: AudioStreamFormat);
    /// One encoded audio frame of `package_name`, in the order it arrived; `timestamp` is the phone's.
    fn audio_frame(&self, package_name: String, data: Vec<u8>, timestamp: u64);
    /// `package_name`'s audio ended.
    fn audio_ended(&self, package_name: String);
}

/// The CLI's presenter: a display of 1920 × 1080 at 96 dpi with nothing to present on, Caps Lock
/// off, and never idle.
#[derive(Debug, Default)]
pub struct NoPresenter;

impl MirrorPresenter for NoPresenter {
    fn display_geometry(&self) -> DisplayGeometry {
        DisplayGeometry { usable_width: 1920, usable_height: 1020, dpi: 96, width: 1920, height: 1080 }
    }
    fn has_audio_output(&self) -> bool {
        false
    }
    fn caps_lock(&self) -> bool {
        false
    }
    fn idle_time_left(&self) -> Result<Option<i64>, EdgeError> {
        Ok(None)
    }
    fn video_frame(&self, _session_id: String, _data: Vec<u8>, _keyframe: bool) -> bool {
        false
    }
    fn reset_video(&self, _session_id: String) {}
    fn audio_started(&self, _package_name: String, _format: AudioStreamFormat) {}
    fn audio_frame(&self, _package_name: String, _data: Vec<u8>, _timestamp: u64) {}
    fn audio_ended(&self, _package_name: String) {}
}

/// In-memory stand-ins for tests.
#[cfg(any(test, feature = "test-support"))]
pub mod testing {
    use phonelink_core::edge::EdgeError;
    use phonelink_core::sync::MutexExt;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};

    use super::{AudioStreamFormat, DisplayGeometry, MirrorPresenter};

    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum PresenterCall {
        Frame(String, Vec<u8>),
        Reset(String),
        AudioStarted(String, AudioStreamFormat),
        AudioFrame(String, Vec<u8>),
        AudioEnded(String),
    }

    /// A presenter that records every call; a frame decodes unless its bytes are empty.
    pub struct RecordingPresenter {
        pub geometry: Mutex<DisplayGeometry>,
        pub audio_output: AtomicBool,
        pub caps_lock: AtomicBool,
        /// The idle time left it answers (not idle, unknown, until set).
        pub idle: Mutex<Result<Option<i64>, EdgeError>>,
        /// How many times the idle time left was read.
        pub idle_reads: AtomicUsize,
        pub calls: Mutex<Vec<PresenterCall>>,
    }

    impl RecordingPresenter {
        pub fn new() -> Arc<Self> {
            Arc::new(Self {
                geometry: Mutex::new(DisplayGeometry {
                    usable_width: 2880,
                    usable_height: 1700,
                    dpi: 192,
                    width: 2880,
                    height: 1800,
                }),
                audio_output: AtomicBool::new(true),
                caps_lock: AtomicBool::new(false),
                idle: Mutex::new(Ok(None)),
                idle_reads: AtomicUsize::new(0),
                calls: Mutex::new(Vec::new()),
            })
        }

        pub fn calls(&self) -> Vec<PresenterCall> {
            self.calls.lock_or_panic().clone()
        }

        fn record(&self, c: PresenterCall) {
            self.calls.lock_or_panic().push(c);
        }
    }

    impl MirrorPresenter for RecordingPresenter {
        fn display_geometry(&self) -> DisplayGeometry {
            *self.geometry.lock_or_panic()
        }
        fn has_audio_output(&self) -> bool {
            self.audio_output.load(Ordering::SeqCst)
        }
        fn caps_lock(&self) -> bool {
            self.caps_lock.load(Ordering::SeqCst)
        }
        fn idle_time_left(&self) -> Result<Option<i64>, EdgeError> {
            self.idle_reads.fetch_add(1, Ordering::SeqCst);
            self.idle.lock_or_panic().clone()
        }
        fn video_frame(&self, session_id: String, data: Vec<u8>, _keyframe: bool) -> bool {
            let decoded = !data.is_empty();
            self.record(PresenterCall::Frame(session_id, data));
            decoded
        }
        fn reset_video(&self, session_id: String) {
            self.record(PresenterCall::Reset(session_id));
        }
        fn audio_started(&self, package_name: String, format: AudioStreamFormat) {
            self.record(PresenterCall::AudioStarted(package_name, format));
        }
        fn audio_frame(&self, package_name: String, data: Vec<u8>, _timestamp: u64) {
            self.record(PresenterCall::AudioFrame(package_name, data));
        }
        fn audio_ended(&self, package_name: String) {
            self.record(PresenterCall::AudioEnded(package_name));
        }
    }
}
